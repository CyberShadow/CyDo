module cydo.web.session_delivery_test;

version (unittest) import cydo.workflow.history.pipeline : taskDetailsFrameForTest;
version (unittest) import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner;

version (unittest) import cydo.foundation.testing.websocket : TestWebSocket;

import cydo.domain.tasks.model : TaskTable, TurnLedger;

version (unittest) import cydo.agent.resolver : testTaskAgent;

version (unittest):

import cydo.workflow.tools.backend : advanceSubtaskResultToDelivery, makeTestWorkflowToolsBackend;
import cydo.domain.tasks.model : receiveForTest, withTestProcessQueue;
import cydo.foundation.testing : testGitEnvironment, TestDir;
import std.conv : to;
import std.algorithm : canFind;
import std.file : mkdirRecurse, tempDir;
import std.path : buildPath;
import std.typecons : Nullable;
import ae.net.asockets : onNextTick, socketManager;
import cydo.foundation.json : JSONPartial, jsonParse, toJson;
import ae.utils.promise : Promise, reject, resolve;
import cydo.agent.contract : Agent;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.contract : ResourceLiveState, SessionConfig;
import cydo.agent.drivers.codex : CodexAgent;
import cydo.agent.resolver : testTaskAgent;
import cydo.agent.process : ExecFailure;
import cydo.agent.session : AgentSession, EndingCause, EndMode, SessionSubmissionCancelled, SubmissionOutcome, TaskWakeFailed;
import cydo.protocol : CydoMeta, TaskStateMessage;
import cydo.protocol : TaskCapabilities, TaskReloadReason, TaskResourceKind, TaskStatus;
import cydo.protocol : ContentBlock, ProcessExitEvent, TranslatedEvent, markdownLiteral, translatedEventAs;
import cydo.runtime.config : AgentDriver, CydoConfig;
import cydo.agent.contract : TaskHistoryResolution;
import cydo.domain.tasks.model : PendingContinuation, ProcessState, TaskProcessQueue, TaskWakeWrite, TurnClaim, TurnPurpose, TaskData;
import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.protocol : HistoryOperations;
import cydo.workflow.sessions.yield_gates : YieldGateFinding, YieldProbeInput, YieldGitProbes;
import cydo.workflow.workspace.worktree : WorktreeHeadStatus;
import cydo.workflow.sessions.disk_usage : DiskEvaluation;
import cydo.domain.tasks.yield_gate : YieldGate;
import cydo.domain.task_types.definition : TaskTypeDef;
import cydo.foundation.testing : drainNextTicks;
import std.process : execute;
import std.string : strip;
import cydo.workflow.sessions.task_runner : DeferredExitTestAgent, DeferredExitTestSession,
	FollowUpExitRunner, GitMetadataLaunchFixture, TaskSessionRunner, TaskSessionRunnerHost,
	UnattachedExitTestCodexAgent, YieldGateTestAgent, configureControllableSessionHost,
	gitMetadataTaskCatalog, gitMetadataTestRunner, unrestrictedLaunchTestSandbox, withGitMetadataLaunchFixture;

version (unittest) private enum RecordedYieldEnd
{
	success, failedTurn, crash, diskError, crashAfterResult, userStop,
}

version (unittest) private enum RecordedSwitch
{
	none, successorReport, rejectedPrompt, restartBeforeSuccessorResult,
}

version (unittest) private struct RecordedYieldProbe
{
	bool restartAfterResult;
	bool interruptBeforeSlot;
	bool observeFirstDiskYield;
	bool restartDuringDiskScan;
	bool restartBeforeExit, restartBeforeYield;
	RecordedSwitch modeSwitch;
	bool missingSwitchTemplate;
	bool blankSwitchFailure;
	bool failedFirstTurn, failedAside;
	bool deferredFirstFailure, deferredGateFailure, refusedCleanupDelivery;
	bool queuedAsk;
	bool presentedAsk;
	bool askBeforeYield, askAfterYield;
	bool nestedBatch;
	bool settledWithOnYield;
	string diskError = "simulated disk scan failure";
	string stderr;
}

version (unittest) private void assertRecordedYield(YieldGate[] gates, string[] notes,
	string expected, bool restart = false, RecordedYieldEnd ending = RecordedYieldEnd.success,
	RecordedYieldProbe probe = RecordedYieldProbe.init, string expectedFailure = null)
{
	import ae.utils.statequeue : StateQueue;
	import std.algorithm : canFind;
	import std.string : strip;
	static import std.file;
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.foundation.testing : drainNextTicks;
	import ae.net.asockets : DisconnectType;
	import cydo.foundation.client : Client;
	import cydo.domain.tasks.model : loadedTask, Watermark;
	import cydo.protocol : TaskHistoryStartMessage;
	import cydo.web.client_hub : ClientHub, addTestClient;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.mcp.payloads : TaskResult;
	import cydo.mcp : McpResult, ToolCallCancellation;
	import cydo.mcp.tools : LaunchedTask, ToolCallEnricher;
	import cydo.protocol : AnswerResult, BatchResultEnvelope, CydoItemEnrichedEvent, FailedQuestionResult, TaskReloadMessage, TaskReloadReason;
	import cydo.workflow.tasks.subtask_delivery : parseRecoveredBatchResults;
	import cydo.workflow.tools.backend : RecordingEnricher, WorkflowToolsBackend, WorkflowToolsHost, awaitTestMailboxEvent, parseMailboxIncomingEvent;

	auto gitEnv = testGitEnvironment();
	withGitMetadataLaunchFixture(gitEnv, "cydo-recorded-yield", (GitMetadataLaunchFixture fixture) {
		enum mainReport = "main report";
		enum nestedReport = "nested child report";
		enum continuedReport = "continuing";
		enum switchReport = "new mode report";
		enum switchQuestion = "question before mode switch";
		enum blankError = `"subtype":" ","is_error":true,"errors":[" ", "\t"]`;
		enum interrupted = "Interrupted before recording the batch slot";
		enum switchPrompt = "Source report: {{ result_text }}";
		enum rejectedPrompt = "Successor prompt rejected";
		auto dbPath = buildPath(fixture.root, "recorded-yield.db");
		auto persistence = Persistence(dbPath, Durability.fast);
		TaskTable tasks;
		foreach (tid; 1 .. (probe.queuedAsk || probe.presentedAsk
			|| probe.askBeforeYield || probe.askAfterYield || probe.nestedBatch
			|| probe.modeSwitch == RecordedSwitch.successorReport ? 4 : 3))
		{
			assert(persistence.createTask("local", fixture.linkedCheckout) == tid);
			tasks[tid] = TaskData(tid, "local", fixture.linkedCheckout);
			tasks[tid].status = TaskStatus.active;
			tasks[tid].firstSubmissionAccepted = true;
		}
		persistence.setStatus(2, "active");
		auto child = 2 in tasks;
		child.taskType = "runner";
		persistence.setTaskType(2, child.taskType);
		child.parentTid = 1;
		child.relationType = "subtask";
		auto outputPath = buildPath(fixture.root, "output.md");
		auto config = new CydoConfig;
		auto parentSend = new Promise!SubmissionOutcome;
		string[] restoredDeliveries;
		WorkflowToolsBackend backend;
		FollowUpExitRunner runner;
		void delegate() wakeFailedChild;
		auto catalog = gitMetadataTaskCatalog(fixture,
			"task_types:\n  runner:\n    model_class: large\n"
			~ (probe.settledWithOnYield
				? "    on_yield: {task_type: successor, prompt_template: prompts/blank.md}\n" : "")
			~ "    continuations:\n      next:\n        task_type: successor\n"
			~ "        keep_context: true\n        prompt_template: prompts/switch.md\n"
			~ "  successor:\n    model_class: large\n");
		auto defs = buildPath(fixture.root, "defs");
		auto prompts = buildPath(defs, "prompts");
		std.file.write(buildPath(prompts, "switch.md"), switchPrompt);
		string[] childSubmissions;
		auto successorSubmission = new Promise!SubmissionOutcome;
		auto lifecycle = TaskLifecycle(
			getTask: (int tid) => tid in tasks,
			persistStatus: &persistence.setLifecycleStatus,
			publishSnapshot: (int tid) {},
			onTaskTerminal: (int tid) => backend.onTaskTerminal(tid),
		);
		void transition(int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange change)
		{
			lifecycle.transitionTask(tid, from, to, change);
		}
		bool holdBackfillDelivery;
		WorkflowToolsBackend makeBackend()
		{
			return makeTestWorkflowToolsBackend(WorkflowToolsHost(
				canReceiveAsk: (int tid) => true,
				getTask: (int tid) => withTestProcessQueue(tid in tasks),
				afterWorkspacesSettled: lookup => resolve().then(lookup),
				placementsShareWorkspace: (aWorkspace, aProjectPath, bWorkspace, bProjectPath) => true,
				persistInsertQuestion: &persistence.insertQuestion,
				persistRemindQuestion: &persistence.remindQuestion,
				persistDeleteQuestion: &persistence.deleteQuestion,
				persistAnswerQuestion: &persistence.answerQuestion,
				broadcastTaskUpdate: (int tid) {},
				settleClaim: probe.refusedCleanupDelivery
					? (int tid, TurnClaim claim, SubmissionOutcome outcome) { runner.settleClaim(tid, claim, outcome); }
					: null,
				appendTaskDiagnostic: (int tid, string subject, string body) {},
				settleFailedOutcome: (int tid, string reason, string fallback) =>
					runner.settleFailedOutcome(tid, reason, fallback),
				emitTaskReload: (int tid, TaskReloadReason reason) {},
				persistTaskType: &persistence.setAssignmentTaskType,
				taskTypesForProject: &catalog.getTaskTypesForProject,
				entryPointsForProject: &catalog.getEntryPointsForProject,
				promptSearchPath: (string path) => [defs],
				taskDir: (int tid, string workspace, string projectPath) => fixture.root,
				taskSystemPromptForMessage: (const TaskData* task, const(TaskTypeDef)* def, Nullable!string sourceOverride) {
					if (probe.blankSwitchFailure)
						throw new Exception(" \t");
					return "";
				},
				readPromptFile: (string file, string path, string[string] vars) =>
					vars[file == "prompts/sub_task_waiting_for_answer.md" ? "question" : "message"],
				onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
				sendTaskMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks, const(ContentBlock)[] broadcast,
					const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
					assert(tid == 2 && blocks.length == 1);
					childSubmissions ~= blocks[0].text;
					if (probe.modeSwitch == RecordedSwitch.rejectedPrompt)
						return successorSubmission;
					return resolve().then(() {
						if (commit !is null) commit(&tasks[tid]);
						tasks[tid].acceptTurn(claim);
						return SubmissionOutcome();
					});
				},
				outputPath: (const TaskData* td) => outputPath,
				taskProducesCommitOutput: (string path, string type) => false,
				transitionTask: (int tid, TaskStatus from, TaskStatus to,
					TaskNotificationChange change) { transition(tid, [from], to, change); },
				transitionTaskFrom: &transition,
				shuttingDown: () => holdBackfillDelivery,
				persistResultText: &persistence.setResultText,
				persistAddTaskDep: &persistence.addTaskDep,
				persistTaskDepResult: &persistence.setTaskDepResult,
				persistRemoveTaskBatch: &persistence.removeTaskBatch,
				loadTaskDeps: &persistence.loadTaskDeps,
				loadQuestions: &persistence.loadQuestions,
				broadcastFocusHint: (int from, int to) {},
				systemKeyword: () => "SYSTEM",
				wakeSession: (int tid, TaskWakeWrite write) {
					if (tid == 2 && child.status == TaskStatus.failed && !probe.nestedBatch)
						wakeFailedChild();
					return resolve().then(() => write(runner.sessionForTask(tid)));
				},
				buildKnownSystemMessageMeta: (KnownSystemMessageKind kind,
					string subject, string[string] vars, string bodyVar, int tid) => CydoMeta.init,
				sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
					const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
					assert(blocks.length == 1);
					if (tid == 2)
					{
						childSubmissions ~= blocks[0].text;
						if (probe.refusedCleanupDelivery && child.status == TaskStatus.failed)
							return resolve(SubmissionOutcome(new Exception("cleanup delivery refused")));
						if (commit !is null) commit(child);
						child.acceptTurn(claim);
						if (child.status == TaskStatus.failed)
							transition(tid, [TaskStatus.failed], TaskStatus.active, TaskNotificationChange.preserve);
						return resolve(SubmissionOutcome());
					}
					assert(tid == 1);
					restoredDeliveries ~= blocks[0].text;
					return parentSend.then((SubmissionOutcome outcome) =>
						receiveForTest(&tasks[tid], claim, outcome,
							runner.sessionForTask(tid) is target && !runner.sessionEnding(tid), commit));
				},
			));
		}
		backend = makeBackend();
		McpResult[] delivered;
		if (probe.nestedBatch)
		{
			tasks[3].parentTid = 2;
			tasks[3].relationType = "subtask";
			persistence.addTaskDep(1, 2, 1, 0);
			persistence.addTaskDep(2, 3, 2, 0);
			backend.rebuildWaits();
		}
		else
			backend.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], new ToolCallCancellation)
				.then((McpResult result) { delivered ~= result; }).ignoreResult();

		void queueNestedResult()
		{
			child.observeTurn();
			tasks[3].resultText = nestedReport;
			assert(backend.finalizeCompletedSubTask(3));
			if (ending == RecordedYieldEnd.failedTurn)
			{
				advanceSubtaskResultToDelivery();
				child.closeTurnForTest();
				assert(child.turns.quiescent && backend.describeWait(2).queued_events == 1);
			}
			assert(childSubmissions.length == 0);
		}

		auto agent = new YieldGateTestAgent;
		auto scan = new Promise!DiskEvaluation;
		bool highDisk = gates.canFind(YieldGate.diskCleanup);
		bool deferScan = probe.observeFirstDiskYield || probe.restartDuringDiskScan;
		int scanCount;
		bool outputMissing = gates.canFind(YieldGate.outputs);
		bool branchOff = gates.canFind(YieldGate.worktreeBranch);
		bool answerOwed = gates.length == 0 && ending == RecordedYieldEnd.success
			&& !probe.restartBeforeExit && !probe.restartBeforeYield
			&& !probe.askBeforeYield && !probe.nestedBatch && !deferScan;
		int reminders;
		bool pumpedFirstFailure;
		int gateChecks;
		bool interruptBeforeSlot;
		YieldGate[] refused;
		TurnClaim gateClaim;
		string expectedAtRefusal = mainReport;
		TaskSessionRunnerHost host = TaskSessionRunnerHost(
			getTask: (int tid) => tid in tasks,
			taskTypeCatalog: catalog,
			taskDir: (const TaskData* td) => fixture.root,
			resolveSharedTmpPath: (int tid) => buildPath(fixture.root, "shared-tmp"),
			currentConfig: () => config,
			hasLiveBatchOwner: (int tid) => backend.hasLiveBatchOwner(tid),
			pump: (int tid) {
				if (probe.failedFirstTurn && !pumpedFirstFailure)
				{
					assert(child.status == TaskStatus.active && backend.hasLiveBatchOwner(2));
					pumpedFirstFailure = true;
					auto claimed = backend.pump(tid);
					// Model a nested result arriving after the initial mailbox check.
					if (probe.nestedBatch)
						queueNestedResult();
					return claimed;
				}
				return backend.pump(tid);
			},
			hasPendingChildQuestion: (int tid) => answerOwed || backend.hasPendingChildQuestion(tid),
			failPresentedChildQuestions: (int tid, string reason) =>
				backend.failPresentedChildQuestions(tid, reason),
			spawnContinuation: (int tid) => backend.spawnContinuation(tid),
			spawnOnYieldContinuation: (int tid) { assert(false, "Failed task dispatched on_yield"); },
			sendPendingChildAnswerReminder: (int tid, AgentSession target) {
				if (!answerOwed && !backend.hasPendingChildQuestion(tid))
					return false;
				reminders++;
				child.acceptTurn(runner.claimTurn(tid, TurnPurpose.aside));
				return true;
			},
			transitionTaskFrom: &transition,
			persistFailureText: &persistence.setFailureText,
			persistResultText: (int tid, string text) { persistence.setResultText(tid, text); },
			persistYieldedOutcome: (int tid, string text) { persistence.setYieldedOutcome(tid, text); },
			runYieldProbe: (YieldProbeInput input, YieldGitProbes delegate() job) {
				if (!input.nagged.contains(YieldGate.outputs))
					gateChecks++;
				return resolve(YieldGitProbes(
					branch: WorktreeHeadStatus(branchOff ? "abc" : null, "", "abc"),
					missingOutputs: outputMissing ? "missing report" : null));
			},
			evaluateDiskUsage: (tid, baseline) {
				scanCount++;
				return highDisk || deferScan || ending == RecordedYieldEnd.diskError
					? scan : resolve(DiskEvaluation.init);
			},
			appendTaskDiagnostic: (int tid, string subject, string body) {},

			markYieldGateNagged: (int tid, YieldGate gate) {
				assert(Persistence(dbPath, Durability.fast).loadTasks()[1].resultText == expectedAtRefusal);
				child.naggedYieldGates.mark(gate);
				persistence.setYieldGatesNagged(tid, child.naggedYieldGates);
			},
			requestYieldGateRetry: (int tid, YieldGateFinding finding) {
				refused ~= finding.gate;
				gateClaim = runner.claimTurn(tid, TurnPurpose.gate);
				assert(Persistence(dbPath, Durability.fast).loadTasks()[1].naggedYieldGates.contains(finding.gate));
			},
			unparkMailbox: (int) {},
			sendSystemRestartNudge: (int tid, AgentSession target, TurnClaim claim, bool retryToolCall) {
				assert(tid == 2 && target is agent.session && !retryToolCall);
				child.acceptTurn(claim);
				return resolve(SubmissionOutcome());
			},
			finalizeCompletedSubTask: (int tid) => backend.finalizeCompletedSubTask(tid),
			recordChildTerminal: (int tid) {
				if (interruptBeforeSlot)
					throw new Exception(interrupted);
				return backend.recordChildTerminal(tid);
			},
		);
		configureControllableSessionHost(host, agent);
		bool shuttingDown;
		host.shuttingDown = () => shuttingDown;
		auto ws = probe.observeFirstDiskYield ? new TestWebSocket : null;
		scope (exit)
			if (ws !is null)
				ws.disconnectIfConnected("test complete", DisconnectType.requested);
		HistoryEventPipeline pipeline;
		if (ws !is null)
		{
			auto hub = new ClientHub;
			pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
				sendTo: &hub.sendTo,
				clientConnected: &hub.isConnected,
				getTask: host.getTask,
				resolveTaskHistory: (int tid) => TaskHistoryResolution.noSession(),
				normalizeKnownSystemMessageMeta: (string event, int tid) => event,
				sendToSubscribed: &hub.sendToSubscribed,
				subscribe: &hub.subscribe,
				sendTaskDetails: (Client socket, int tid) => hub.sendTo(socket, taskDetailsFrameForTest(tid)),
				taskState: (int tid) => TaskStateMessage(tid: tid),
			));
			addTestClient(hub, ws);
			hub.subscribe(ws.client, 2, Nullable!HistoryOperations.init, child.history.generation);
			host.resetHistoryWatermarkAfterExit = (int tid) {
				child.history.reset(Watermark.none());
				hub.unsubscribeAll(tid);
				hub.broadcast(toJson(TaskReloadMessage(tid: tid, reason: TaskReloadReason.exit)));
			};
		}
		runner = new FollowUpExitRunner(fixture.root, host);
		void spawn()
		{
			child.installProcessQueue(new TaskProcessQueue(
				runner.makeProcessQueueSF(2), ProcessState.Alive));
			runner.spawnTaskSession(2);
		}
		void resumeWithNudge()
		{
			spawn();
			runner.resumeActiveTask(2, false);
			drainNextTicks();
			assert(child.turns.turnOpen);
		}
		wakeFailedChild = &spawn;
		void reload()
		{
			persistence = Persistence(dbPath, Durability.fast);
			auto row = persistence.loadTasks()[1];
			assert(row.tid == 2);
			tasks[2] = loadedTask(row, null);
			child = 2 in tasks;
			child.parentTid = 1;
			child.relationType = "subtask";
			backend = makeBackend();
			backend.rebuildWaits();
			runner = new FollowUpExitRunner(fixture.root, host);
		}

		void assertFailedSlot(string summary)
		{
			if (probe.nestedBatch)
			{
				assert(child.turns.busy && !child.turns.turnOpen);
				assert(backend.describeWait(2).queued_events == 1);
				assert(runner.sessionForTask(2) is agent.session && !agent.session.stdinClosed);
				assert(!child.processQueue.deadPending);
			}
			else
			{
				drainNextTicks();
				assert(child.status == TaskStatus.failed && agent.session.stdinClosed);
			}
			auto db = Persistence(dbPath, Durability.fast);
			assert(db.loadTasks()[1].status == "failed");
			drainNextTicks();
			auto json = db.loadTaskDeps()[0].results[0];
			auto outcome = json.jsonParse!TaskResult;
			assert(outcome.tid == 2 && outcome.status == "error" && outcome.summary == summary
				&& outcome.error == expectedFailure, json);
		}

		void assertNestedSubmission()
		{
			drainNextTicks();
			assert(childSubmissions.length == 1);
			auto results = parseRecoveredBatchResults(childSubmissions[0]);
			assert(results.length == 1 && results[0].tid == 3
				&& results[0].status == "success" && results[0].summary == nestedReport);
			assert(child.status == TaskStatus.active && child.turns.busy);
			assert(runner.sessionForTask(2) is agent.session && !agent.session.stdinClosed);
		}

		void assertCleanupRefusal()
		{
			drainNextTicks();
			assert(child.status == TaskStatus.failed && child.turns.quiescent);
			assert(childSubmissions.length == 1 && agent.session.endModes.length == 1);
			assert(Persistence(dbPath, Durability.fast).loadTaskDeps()[0].results[0]
				.jsonParse!TaskResult.summary == expected);
		}

		McpResult[] probeAnswers;
		void queueAskDuringTurn()
		{
			assert(child.turns.turnOpen);
			backend.handleAsk("3", new RecordingEnricher, "question for child", 2, new ToolCallCancellation)
				.then((McpResult answer) { probeAnswers ~= answer; }).ignoreResult();
			drainNextTicks();
			assert(childSubmissions.length == 0 && !backend.hasPendingChildQuestion(2));
		}

		void assertQuestionPresented()
		{
			drainNextTicks();
			assert(childSubmissions.length == 1 && childSubmissions[0].canFind("question for child"));
			assert(child.turns.turnOpen && backend.hasPendingChildQuestion(2));
		}

		void answerQuestion()
		{
			auto qid = persistence.loadQuestions()[0].qid;
			backend.handleAnswer("2", new RecordingEnricher, qid, "answer").ignoreResult();
			drainNextTicks();
			assert(probeAnswers.length == 1 && !probeAnswers[0].isError);
			backend.onToolCallDelivered("3", probeAnswers[0]);
		}

		spawn();
		if (probe.restartBeforeYield)
		{
			child.observeTurn();
			shuttingDown = true;
			agent.session.exit(0);
			drainNextTicks();
			shuttingDown = false;
			reload();
			assert(!child.turns.yielded && child.resultText.length == 0);
			resumeWithNudge();
			agent.session.result(false, "restarted report");
			assert(child.resultText == expected);
		}
		else if (probe.askBeforeYield)
		{
			child.observeTurn();
			queueAskDuringTurn();
			agent.session.result(false, mainReport);
			assertQuestionPresented();
			answerQuestion();
			agent.session.result(false, "reply turn");
			assert(child.resultText == mainReport);
		}
		else if (probe.nestedBatch && ending == RecordedYieldEnd.success)
		{
			queueNestedResult();
			agent.session.result(false, mainReport);
			assertNestedSubmission();
			assert(child.turns.turnOpen);
			agent.session.result(false, "report after nested batch");
			assert(child.resultText == expected);
		}
		else if (probe.deferredFirstFailure)
		{
			McpResult answer;
			backend.handleAsk("3", new RecordingEnricher, "question for child", 2, new ToolCallCancellation)
				.then((McpResult result) { answer = result; }).ignoreResult();
			drainNextTicks();
			assert(backend.hasPendingChildQuestion(2));
			auto claim = runner.claimTurn(2, TurnPurpose.mainWork);
			agent.session.result(true, "", `"subtype":"error","is_error":true,"errors":["boom"]`);
			assert(child.status == TaskStatus.active && child.turns.busy && !child.turns.turnOpen);
			runner.settleClaim(2, claim, SubmissionOutcome(new Exception("refused")));
			drainNextTicks();
			assert(answer.isError && answer.text.canFind("boom") && !answer.text.canFind("Agent turn failed"));
			backend.onToolCallDelivered("3", answer);
			assert(agent.session.endModes.length == 1 && child.turns.quiescent);
		}
		else if (probe.settledWithOnYield)
			runner.settleFailedOutcome(2, expectedFailure, expectedFailure);
		else
			agent.session.result(probe.failedFirstTurn, mainReport);
		if (probe.failedFirstTurn)
		{
			assert(pumpedFirstFailure);
			assertFailedSlot(expected);
			if (probe.refusedCleanupDelivery)
				assertCleanupRefusal();
			else if (probe.nestedBatch)
				assertNestedSubmission();
		}
		if (answerOwed)
		{
			assert(reminders == 1 && !agent.session.stdinClosed && refused.length == 0);
			assert(!Persistence(dbPath, Durability.fast).loadTasks()[1].yielded);
			answerOwed = false;
			agent.session.result(probe.failedAside, "second turn");
		}
		if (probe.restartBeforeExit)
		{
			drainNextTicks();
			assert(agent.session.stdinClosed);
			reload();
			assert(child.turns.yielded && child.resultText == mainReport);
			resumeWithNudge();
			agent.session.result(false, continuedReport);
		}
		if (!probe.nestedBatch || !probe.failedFirstTurn)
			agent.session.exit(probe.failedFirstTurn ? -9 : 0);
		if (probe.settledWithOnYield)
			assert(gateChecks == 0 && scanCount == 0);
		if (highDisk || deferScan || ending == RecordedYieldEnd.diskError)
		{
			drainNextTicks();
			assert(refused.length == 0 && delivered.length == 0);
			if (deferScan)
			{
				assert(scanCount == 1);
				auto db = Persistence(dbPath, Durability.fast);
				auto row = db.loadTasks()[1];
				assert(row.yielded && row.resultText == mainReport);
				assert(row.naggedYieldGates.bits == 0 && db.loadTaskDeps()[0].results == [""]);
			}
			if (probe.observeFirstDiskYield)
			{
				assert(ws.sent.length == 1);
				@JSONPartial struct ReloadProbe { string type; int tid; string reason; }
				auto announcement = jsonParse!ReloadProbe(ws.sent[0]);
				assert(announcement.type == "task_reload" && announcement.tid == 2 && announcement.reason == TaskReloadReason.exit);
				pipeline.handleRequestHistory(ws.client, 2);
				assert(ws.sent.length == 5);
				assert(jsonParse!TaskHistoryStartMessage(ws.sent[2]).tid == 2);
			}
			if (probe.restartDuringDiskScan)
			{
				reload();
				scan = new Promise!DiskEvaluation;
				resumeWithNudge();
				agent.session.result(false, continuedReport);
				agent.session.exit(0);
				drainNextTicks();
				assert(scanCount == 2 && restoredDeliveries.length == 0);
				assert(persistence.loadTaskDeps()[0].results == [""]);
			}
			if (ending == RecordedYieldEnd.diskError)
				scan.reject(new Exception(probe.diskError));
			else
			{
				DiskEvaluation evaluation;
				if (highDisk)
					evaluation.usage.totalBytes = config.disk_cleanup_threshold_bytes;
				scan.fulfill(evaluation);
			}
		}
		if (ws !is null)
			ws.disconnectIfConnected("test complete", DisconnectType.requested);
		socketManager.loop();

		foreach (i, gate; gates)
		{
			assert(refused == gates[0 .. i + 1] && delivered.length == 0);
			assert(persistence.loadTaskDeps()[0].results == [""]);
			if (restart)
				reload();
			if (gate == YieldGate.outputs)
				outputMissing = false;
			if (gate == YieldGate.worktreeBranch)
				branchOff = false;
			highDisk = false;
			spawn();
			if (restart)
			{
				gateClaim = null;
				runner.resumeActiveTask(2, false);
				drainNextTicks();
			}
			else
			{
				// Present the Ask before the gate submission in these probes.
				if (probe.presentedAsk)
					assert(child.releaseTurn(gateClaim));
				else
					child.acceptTurn(gateClaim);
				gateClaim = null;
			}
			bool switching = probe.modeSwitch != RecordedSwitch.none;
			bool switchFails = probe.missingSwitchTemplate || probe.blankSwitchFailure;
			if (switching || switchFails)
				child.pendingContinuation = new PendingContinuation(PendingContinuation.Kind.switchMode, "next");
			if (switching)
			{
				// Reject any intermediate row during the assignment change.
				persistence.db.db.exec("CREATE TRIGGER require_atomic_switch AFTER UPDATE ON tasks "
					~ "WHEN OLD.tid = 2 AND OLD.task_type = 'runner' AND OLD.yielded = 1 "
					~ "AND ((NEW.task_type = 'successor') IS NOT (NEW.yielded = 0) "
					~ "OR (NEW.task_type = 'successor') IS NOT (NEW.result_text = '')) "
					~ "BEGIN SELECT RAISE(ABORT, 'partial mode switch'); END;");
			}
			if (probe.missingSwitchTemplate)
				std.file.remove(buildPath(prompts, "switch.md"));
			if (probe.interruptBeforeSlot)
			{
				// Guard both possible intermediate rows, including inside a transaction.
				persistence.db.db.exec("CREATE TRIGGER require_atomic_failure AFTER UPDATE ON tasks "
					~ "WHEN OLD.tid = 2 AND OLD.status = 'active' "
					~ "AND (NEW.status = 'failed') IS NOT (NEW.failure_text IS NOT OLD.failure_text) "
					~ "BEGIN SELECT RAISE(ABORT, 'partial failure'); END;");
				interruptBeforeSlot = true;
				string caught;
				try agent.session.result(true, notes[i]);
				catch (Exception e) caught = e.msg;
				assert(caught == interrupted, caught);
				interruptBeforeSlot = false;

				auto db = Persistence(dbPath, Durability.fast);
				auto row = db.loadTasks()[1];
				assert(row.yielded && row.status == "failed" && row.resultText == expected && row.failureText == expectedFailure);
				assert(db.loadTaskDeps()[0].results == [""]);
				holdBackfillDelivery = true;
				reload();
				drainNextTicks();
				auto backfilled = persistence.loadTaskDeps()[0].results[0].jsonParse!TaskResult;
				assert(backfilled.tid == 2 && backfilled.status == "error" && backfilled.summary == expected);
				assert(tasks[1].turns.quiescent && backend.describeWait(1).queued_events == 1);
				assert(restoredDeliveries.length == 0);
				holdBackfillDelivery = false;
				backend.pumpRestoredMailboxes();
				assert(tasks[1].turns.busy);
				socketManager.loop();
				break;
			}
			McpResult[] answers;
			int qid;
			if (probe.queuedAsk || probe.presentedAsk)
			{
				if (probe.queuedAsk)
					child.observeTurn();
				backend.handleAsk("3", new RecordingEnricher, "question for child", 2, new ToolCallCancellation)
					.then((McpResult answer) { answers ~= answer; }).ignoreResult();
				drainNextTicks();
				qid = persistence.loadQuestions()[0].qid;
				assert(answers.length == 0);
				assert(backend.hasPendingChildQuestion(2) == probe.presentedAsk);
				if (probe.presentedAsk)
					child.acceptTurn(runner.claimTurn(2, TurnPurpose.gate));
			}
			if (probe.nestedBatch)
				queueNestedResult();
			if (probe.modeSwitch == RecordedSwitch.successorReport)
			{
				McpResult question;
				awaitTestMailboxEvent(backend, 2).then((McpResult result) { question = result; }).ignoreResult();
				backend.handleAsk("3", new RecordingEnricher, switchQuestion, 2, new ToolCallCancellation)
					.then((McpResult answer) { probeAnswers ~= answer; }).ignoreResult();
				drainNextTicks();
				assert(!question.isError && question.text.canFind(switchQuestion));
				backend.onToolCallDelivered("2", question);
				assert(backend.hasPendingChildQuestion(2));
			}
			if (probe.askAfterYield)
				queueAskDuringTurn();
			if (ending != RecordedYieldEnd.crash)
			{
				bool failedTurn = (ending == RecordedYieldEnd.failedTurn && !switchFails) || switching;
				auto deferred = probe.deferredGateFailure ? runner.claimTurn(2, TurnPurpose.gate) : null;
				if (probe.presentedAsk)
					agent.session.result(true, notes[i], blankError);
				else
					agent.session.result(failedTurn, notes[i]);
				if (deferred !is null)
				{
					assert(child.turns.busy && !child.turns.turnOpen && !child.processQueue.deadPending);
					runner.settleClaim(2, deferred, SubmissionOutcome(new Exception("refused")));
					drainNextTicks();
					assert(child.turns.quiescent && agent.session.endModes.length == 1);
				}
				if (ending == RecordedYieldEnd.failedTurn && !switchFails && !switching)
				{
					assertFailedSlot(expected);
					if (probe.nestedBatch)
					{
						if (probe.refusedCleanupDelivery)
							assertCleanupRefusal();
						else
							assertNestedSubmission();
						break;
					}
				}
				else
				{
					if (notes[i].strip.length)
						expectedAtRefusal ~= recordedYieldNote ~ notes[i];
					auto expectedBeforeExit = expectedAtRefusal;
					assert(child.status == TaskStatus.active && child.resultText == expectedBeforeExit);
					auto beforeExit = Persistence(dbPath, Durability.fast);
					assert(beforeExit.loadTaskDeps()[0].results == [""]);
					assert(beforeExit.loadTasks()[1].resultText == expectedBeforeExit);
				}
			}
			if (probe.queuedAsk || probe.presentedAsk)
			{
				import std.format : format;
				drainNextTicks();
				auto reason = probe.presentedAsk ? "Agent turn failed" : "Session ended while waiting for Ask response";
				assert(answers.length == 1 && answers[0].isError);
				assert(parseMailboxIncomingEvent!FailedQuestionResult(answers[0])
					== FailedQuestionResult("failed", 2, qid, format!"Question %d: %s"(qid, reason)));
				backend.onToolCallDelivered("3", answers[0]);
				assert(childSubmissions.length == (probe.presentedAsk ? 1 : 0));
			}
			if (probe.askAfterYield)
			{
				assertQuestionPresented();
				agent.session.result(false, "reply turn");
				drainNextTicks();
				assert(reminders == 1 && child.turns.turnOpen);
				assert(child.resultText == expectedAtRefusal);
				answerQuestion();
				agent.session.result(false, "reminder turn");
				assert(child.resultText == expectedAtRefusal);
			}
			if (probe.restartAfterResult)
			{
				drainNextTicks();
				reload();
				if (ending == RecordedYieldEnd.failedTurn)
				{
					assert(child.status == TaskStatus.failed && child.resultText == expected);
					backend.pumpRestoredMailboxes();
					socketManager.loop();
					break;
				}
				assert(child.turns.yielded && child.resultText == expectedAtRefusal);
				resumeWithNudge();
				agent.session.result(false, "");
			}
			if (probe.stderr.length)
				agent.session.stderr(probe.stderr);
			int exitCode;
			drainNextTicks();
			switch (ending)
			{
				case RecordedYieldEnd.crash:
					exitCode = 1;
					break;
				case RecordedYieldEnd.userStop:
					child.wasKilledByUser = true;
					child.sessionKilled = true;
					goto case;
				case RecordedYieldEnd.crashAfterResult:
					assert(child.processQueue.deadPending && agent.session.stdinClosed);
					exitCode = -9;
					break;
				default:
					break;
			}
			auto preSwitchReport = child.resultText;
			agent.session.exit(switching ? -9 : exitCode);
			socketManager.loop();
			if (switchFails)
			{
				auto row = Persistence(dbPath, Durability.fast).loadTasks()[1];
				assert(row.taskType == "runner" && row.yielded);
				assert(childSubmissions.length == 0);
			}
			if (switching)
			{
				assert(child.status == TaskStatus.active && backend.hasLiveBatchOwner(2));
				assert(delivered.length == 0 && persistence.loadTaskDeps()[0].results == [""]);
				bool expectsReminder = probe.modeSwitch == RecordedSwitch.successorReport;
				assert(childSubmissions.length == (expectsReminder ? 2 : 1));
				assert(childSubmissions[0].canFind("Source report: " ~ preSwitchReport));
				if (expectsReminder)
					assert(childSubmissions[1].canFind(switchQuestion));
				auto row = Persistence(dbPath, Durability.fast).loadTasks()[1];
				assert(child.taskType == "successor" && !child.turns.yielded && child.resultText == "");
				assert(row.taskType == "successor" && !row.yielded && row.resultText == "");
				assert(row.naggedYieldGates.contains(YieldGate.outputs));
				if (probe.modeSwitch == RecordedSwitch.rejectedPrompt)
				{
					persistence.db.db.exec("CREATE TRIGGER require_atomic_successor_failure AFTER UPDATE ON tasks "
						~ "WHEN OLD.tid = 2 AND OLD.task_type = 'successor' AND OLD.status = 'active' "
						~ "AND (NEW.status = 'failed') IS NOT (NEW.failure_text IS NOT OLD.failure_text) "
						~ "BEGIN SELECT RAISE(ABORT, 'partial successor failure'); END;");
					successorSubmission.fulfill(SubmissionOutcome(new Exception(rejectedPrompt)));
					socketManager.loop();
					break;
				}
				bool restartSuccessor = probe.modeSwitch == RecordedSwitch.restartBeforeSuccessorResult;
				if (restartSuccessor)
					reload();
				spawn();
				if (restartSuccessor)
					runner.requestDead(2).ignoreResult();
				else
				{
					assert(child.turns.turnOpen && child.turns.turnPurpose == TurnPurpose.mainWork);
					answerQuestion();
					agent.session.result(false, switchReport);
					assert(child.resultText == switchReport);
					assert(Persistence(dbPath, Durability.fast).loadTasks()[1].resultText == switchReport);
				}
				agent.session.exit(0);
				socketManager.loop();
			}
		}

		bool failed = ending != RecordedYieldEnd.success;
		assert(child.status == (probe.nestedBatch && failed && !probe.refusedCleanupDelivery ? TaskStatus.active
			: failed ? TaskStatus.failed : TaskStatus.completed));
		auto stored = persistence.loadTaskDeps()[0].results[0];
		auto outcome = stored.jsonParse!TaskResult;
		assert(outcome.tid == 2 && outcome.status == (failed ? "error" : "success"));
		assert(outcome.summary == expected && outcome.error == expectedFailure, stored);
		auto completedRow = persistence.loadTasks()[1];
		auto finalFailure = child.status == TaskStatus.failed ? expectedFailure : null;
		assert(completedRow.resultText == expected && completedRow.failureText == finalFailure);
		assert(child.failureText == finalFailure);
		if (probe.nestedBatch || restart || probe.interruptBeforeSlot || probe.restartAfterResult
			|| probe.restartBeforeExit || probe.restartBeforeYield || probe.restartDuringDiskScan
			|| probe.modeSwitch == RecordedSwitch.restartBeforeSuccessorResult)
		{
			assert(restoredDeliveries.length == 1);
			auto results = parseRecoveredBatchResults(restoredDeliveries[0]);
			assert(results.length == 1);
			assert(results[0].tid == 2 && results[0].status == (failed ? "error" : "success")
				&& results[0].summary == expected);
			parentSend.fulfill(SubmissionOutcome());
			socketManager.loop();
		}
		else
		{
			assert(delivered.length == 1 && delivered[0].isError == failed);
			auto envelope = parseMailboxIncomingEvent!BatchResultEnvelope(delivered[0]);
			assert(envelope.tasks.length == 1 && envelope.tasks[0].json == stored);
			auto result = envelope.tasks[0].json.jsonParse!TaskResult;
			assert(result.tid == 2 && result.status == (failed ? "error" : "success")
				&& result.summary == expected);
			backend.onToolCallDelivered("1", delivered[0]);
		}
		auto remaining = persistence.loadTaskDeps();
		if (probe.refusedCleanupDelivery)
			assert(remaining.length == 1 && remaining[0].parentTid == 2);
		else
			assert(remaining.length == 0);
		if (probe.queuedAsk)
		{
			final class TestEnricher : ToolCallEnricher
			{
				void enrich(CydoItemEnrichedEvent event) {}
			}

			assert(child.status == TaskStatus.failed && persistence.loadQuestions().length == 0);
			enum question = "follow-up after failure";
			enum reply = "follow-up answer";
			auto failedSession = agent.session;
			McpResult[] answers;
			backend.handleAsk("3", new RecordingEnricher, question, 2, new ToolCallCancellation)
				.then((McpResult answer) { answers ~= answer; }).ignoreResult();
			drainNextTicks();
			assert(child.status == TaskStatus.active && agent.session !is failedSession);
			assert(runner.sessionForTask(2) is agent.session);
			assert(childSubmissions.length == 1 && childSubmissions[0].canFind(question));
			assert(answers.length == 0 && backend.hasPendingChildQuestion(2));
			auto qid = persistence.loadQuestions()[0].qid;
			backend.handleAnswer("2", new TestEnricher, qid, reply).ignoreResult();
			drainNextTicks();
			assert(answers.length == 1 && !answers[0].isError);
			auto answer = parseMailboxIncomingEvent!AnswerResult(answers[0]);
			assert(answer.status == "answered" && answer.tid == 2 && answer.qid == qid
				&& answer.message == reply);
			backend.onToolCallDelivered("3", answers[0]);
			assert(persistence.loadQuestions().length == 0);
		}
	});
}

version (unittest) private enum recordedYieldNote = "\n\nNote added after a pre-yield check: ";

@("answering a queued Ask before yield preserves the main report")
unittest
{
	assertRecordedYield([], [], "main report", false, RecordedYieldEnd.success,
		RecordedYieldProbe(askBeforeYield: true));
}

@("an Ask and answer reminder after yield preserve the gate note")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["wrote output.md"],
		"main report" ~ recordedYieldNote ~ "wrote output.md", false, RecordedYieldEnd.success,
		RecordedYieldProbe(askAfterYield: true));
}

@("a restart nudge before the first yield sets the report")
unittest
{
	assertRecordedYield([], [], "restarted report", false, RecordedYieldEnd.success,
		RecordedYieldProbe(restartBeforeYield: true));
}

@("a turn responding to a nested batch sets the report")
unittest
{
	assertRecordedYield([], [], "report after nested batch", false, RecordedYieldEnd.success,
		RecordedYieldProbe(nestedBatch: true));
}

@("restart backfills an unwritten batch slot from the atomic failure transition")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["gate failed"],
		"main report" ~ recordedYieldNote ~ "gate failed",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(interruptBeforeSlot: true), "first detail\nπ second detail");
}

@("missing keep-context SwitchMode template preserves the original yielded report")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["switching"],
		"main report" ~ recordedYieldNote ~ "switching", false, RecordedYieldEnd.failedTurn,
		RecordedYieldProbe(missingSwitchTemplate: true), "Continuation prompt template not found: prompts/switch.md");
}

@("blank keep-context SwitchMode preparation failure records the fallback")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["switching"],
		"main report" ~ recordedYieldNote ~ "switching", false, RecordedYieldEnd.failedTurn,
		RecordedYieldProbe(blankSwitchFailure: true), "Mode switch failed");
}

@("outputs gate preserves the original report and appends the gate turn")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["wrote output.md"],
		"main report" ~ recordedYieldNote ~ "wrote output.md");
}

@("worktree branch gate preserves the original report and appends the gate turn")
unittest
{
	assertRecordedYield([YieldGate.worktreeBranch], ["restored branch"],
		"main report" ~ recordedYieldNote ~ "restored branch");
}

@("deferred disk gate preserves the original report and appends the gate turn")
unittest
{
	assertRecordedYield([YieldGate.diskCleanup], ["removed temporary files"],
		"main report" ~ recordedYieldNote ~ "removed temporary files");
}

@("an empty gate turn leaves the original report intact")
unittest { assertRecordedYield([YieldGate.outputs], [" \t"], "main report"); }

@("successive yield gates append notes in turn order")
unittest
{
	assertRecordedYield([YieldGate.outputs, YieldGate.worktreeBranch],
		["wrote output.md", "restored branch"],
		"main report" ~ recordedYieldNote ~ "wrote output.md" ~ recordedYieldNote ~ "restored branch");
}

@("a restarted child appends its gate note to the persisted report")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["wrote output.md"],
		"main report" ~ recordedYieldNote ~ "wrote output.md", true);
}

@("a turn after an answer reminder preserves the report before any yield refusal")
unittest { assertRecordedYield([], [], "main report"); }

@("a failing aside without a delivered question preserves the awaiting consumer's report")
unittest
{
	assertRecordedYield([], [], "main report", false, RecordedYieldEnd.success,
		RecordedYieldProbe(failedAside: true));
}

@("a failing gate turn records an error outcome with the original report")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["writing output failed"],
		"main report" ~ recordedYieldNote ~ "writing output failed",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe.init, "first detail\nπ second detail");
}

@("a crashed gate turn records an error outcome with the original report")
unittest
{
	assertRecordedYield([YieldGate.outputs], [],
		"main report", false, RecordedYieldEnd.crash, RecordedYieldProbe.init, "Process exited unexpectedly");
}

@("a disk evaluation failure on the first yield preserves the report")
unittest
{
	assertRecordedYield([], [],
		"main report", false, RecordedYieldEnd.diskError, RecordedYieldProbe.init, "simulated disk scan failure");
}

@("nonzero exit after a successful gate turn preserves the gate report")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["wrote output.md"],
		"main report" ~ recordedYieldNote ~ "wrote output.md", false, RecordedYieldEnd.crashAfterResult,
		RecordedYieldProbe.init, "Process exited unexpectedly");
}

@("explicit user stop keeps the saved gate outcome")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["wrote output.md"],
		"main report" ~ recordedYieldNote ~ "wrote output.md", false, RecordedYieldEnd.userStop, RecordedYieldProbe.init, "Killed by the user");
}


@("a failed gate turn remains failed when its recorded outcome is restored")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["writing output failed"],
		"main report" ~ recordedYieldNote ~ "writing output failed",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(restartAfterResult: true), "first detail\nπ second detail");
}

@("a failed gate turn ends a queued Ask and a second Ask revives the child")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["writing output failed"],
		"main report" ~ recordedYieldNote ~ "writing output failed",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(queuedAsk: true), "first detail\nπ second detail");
}

@("terminal cleanup delivers a nested batch without closing the failed gate session")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["writing output failed"],
		"writing output failed",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(nestedBatch: true), "first detail\nπ second detail");
}

@("a nested batch arriving after the first mailbox check keeps the failed first-yield session open")
unittest
{
	assertRecordedYield([], [], "main report", false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(failedFirstTurn: true, nestedBatch: true), "first detail\nπ second detail");
}

@("clean exit preserves an independently settled failure with on_yield")
unittest
{
	assertRecordedYield([], [], "", false, RecordedYieldEnd.failedTurn,
		RecordedYieldProbe(settledWithOnYield: true), "independently settled failure");
}

@("a failed first turn settles before process exit")
unittest
{
	assertRecordedYield([], [], "main report", false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(failedFirstTurn: true), "first detail\nπ second detail");
}

@("keep-context SwitchMode receives the saved report and yields the successor report")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["switching"], "new mode report",
		false, RecordedYieldEnd.success, RecordedYieldProbe(modeSwitch: RecordedSwitch.successorReport));
}

@("rejection of a committed SwitchMode prompt records failure and summary atomically")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["switching"], "", false, RecordedYieldEnd.failedTurn,
		RecordedYieldProbe(modeSwitch: RecordedSwitch.rejectedPrompt), "Successor prompt rejected");
}

@("a restarted SwitchMode successor that exits before reporting records an empty summary")
unittest
{
	assertRecordedYield([YieldGate.outputs], ["switching"], "",
		false, RecordedYieldEnd.success, RecordedYieldProbe(modeSwitch: RecordedSwitch.restartBeforeSuccessorResult));
}

@("restarting after each successful gate result preserves both notes")
unittest
{
	assertRecordedYield([YieldGate.outputs, YieldGate.worktreeBranch], ["π output", "branch"],
		"main report" ~ recordedYieldNote ~ "π output" ~ recordedYieldNote ~ "branch",
		true, RecordedYieldEnd.success, RecordedYieldProbe(restartAfterResult: true));
}

@("the first yield is durable while disk evaluation is pending")
unittest
{
	assertRecordedYield([], [], "main report",
		false, RecordedYieldEnd.success, RecordedYieldProbe(observeFirstDiskYield: true));
}

@("restarting during the first disk check preserves the yielded report")
unittest
{
	assertRecordedYield([], [], "main report" ~ recordedYieldNote ~ "continuing",
		false, RecordedYieldEnd.success, RecordedYieldProbe(restartDuringDiskScan: true));
}

@("restarting before the first process exit preserves the yielded report")
unittest
{
	assertRecordedYield([], [], "main report" ~ recordedYieldNote ~ "continuing",
		false, RecordedYieldEnd.success, RecordedYieldProbe(restartBeforeExit: true));
}

@("a blank disk error records the diagnostic subject")
unittest
{
	assertRecordedYield([], [], "main report", false, RecordedYieldEnd.diskError,
		RecordedYieldProbe(diskError: "   "), "Disk usage evaluation failed");
}

@("a nonzero exit with blank stderr adds the unexpected exit diagnostic")
unittest
{
	assertRecordedYield([YieldGate.outputs], [],
		"main report", false, RecordedYieldEnd.crash,
		RecordedYieldProbe(stderr: " \t"), "Process exited unexpectedly");
}

@("a blank failed turn reports the same fallback to the batch and a presented Ask")
unittest
{
	assertRecordedYield([YieldGate.outputs], [" \t"], "main report", false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(presentedAsk: true), "Agent turn failed");
}

@("a deferred failed turn preserves its reason for the presented Ask and batch")
unittest
{
	assertRecordedYield([], [], "", false, RecordedYieldEnd.failedTurn,
		RecordedYieldProbe(failedFirstTurn: true, presentedAsk: true, deferredFirstFailure: true), "boom");
}

@("a deferred failed gate result settles its batch and presented Ask once")
unittest
{
	assertRecordedYield([YieldGate.outputs], [" \t"], "main report", false, RecordedYieldEnd.failedTurn,
		RecordedYieldProbe(presentedAsk: true, deferredGateFailure: true), "Agent turn failed");
}

@("a refused delivery from terminal cleanup settles the owed gate result once")
unittest
{
	// Terminal cleanup fails unpresented Asks before it pumps.
	// A completed nested batch can still be claimed during that cleanup.
	assertRecordedYield([YieldGate.outputs], [""], "",
		false, RecordedYieldEnd.failedTurn, RecordedYieldProbe(nestedBatch: true, refusedCleanupDelivery: true), "first detail\nπ second detail");
}

@("a delivery claimed by the idle policy cannot settle the same failed turn twice")
unittest
{
	assertRecordedYield([], [], "main report", false, RecordedYieldEnd.failedTurn,
		RecordedYieldProbe(failedFirstTurn: true, nestedBatch: true, refusedCleanupDelivery: true), "first detail\nπ second detail");
}

version (unittest) private void testStartupFailureAtExit(string resumeId, TaskStatus initialStatus,
	bool failDuringCreate = false, bool exitBeforeGrant = false, string deadOrder = null,
	bool transportRecovery = false, bool missingCredential = false,
	Nullable!ExecFailure execFailureAtExit = Nullable!ExecFailure.init,
	string startupFailure = "The CyDo MCP server failed to connect.",
	bool stoppedByUser = false, string expectedExecMessage = null,
	TranslatedEvent startupReport = TranslatedEvent.init, bool deferredReset = false)
{
	import core.stdc.errno : ENOENT;
	import core.stdc.string : strerror;
	import std.algorithm : canFind, startsWith;
	import std.file : rmdirRecurse, write;
	import std.format : format;
	import std.string : fromStringz;
	import std.uuid : randomUUID;


	import ae.sys.data : Data;
	import ae.net.asockets : DisconnectType;
	import cydo.foundation.client : Client;
	import cydo.web.client_hub : ClientHub, addTestClient;
	import cydo.protocol : HistoryOperations;
	import cydo.web.snapshots : buildCatalogRow;
	import cydo.protocol : ImportUnavailableReason;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.domain.tasks.model : Watermark, parseRawTaskEnvelope, watermarkFromPath;
	import cydo.protocol : TaskHistoryEndMessage, TaskHistoryStartMessage;
	import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity, TaskReloadMessage, TaskReloadReason, TranslatedEventHead;
	import cydo.agent.contract : HistoryAccess, TaskHistoryResolutionKind;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.pipeline : HistoryBroadcastPlan, HistoryEventPipeline, HistoryEventPipelineHost;

	auto scratch = TestDir("tr");
	auto root = buildPath(scratch.path, "cydo-startup-failure");
	auto workspace = buildPath(root, "workspace");
	mkdirRecurse(workspace);
	scope (exit) rmdirRecurse(root);
	auto fixture = GitMetadataLaunchFixture(root: root, workspaceRoot: workspace);
	auto catalog = gitMetadataTaskCatalog(fixture,
		"task_types:\n  runner:\n    model_class: large\n");
	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "");
	auto task = &tasks[1];
	task.taskType = "runner";
	task.agentName = "claude";
	task.agentSessionId = resumeId;
	task.status = initialStatus;
	task.firstSubmissionAccepted = resumeId.length > 0 || initialStatus != TaskStatus.pending;
	const draft = !task.firstSubmissionAccepted;
	auto sandbox = unrestrictedLaunchTestSandbox();
	sandbox.env["PATH"] = "/usr/bin:/bin";
	auto credentialPath = buildPath(fixture.root, "missing-credential");
	if (missingCredential)
		sandbox.env["ANTHROPIC_API_KEY"] = `{{ read_file("` ~ credentialPath ~ `") }}`;
	auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
		sandbox, "", fixture.workspaceRoot);
	string failure = startupFailure;
	bool genericExit = stoppedByUser || (execFailureAtExit.isNull && startupFailure.length == 0);
	scope (exit) runner.cleanupTaskLaunch(task);

	auto agent = new DeferredExitTestAgent;
	if (failDuringCreate)
		agent.createFailure = failure;
	string[] publications;
	auto lifecycle = TaskLifecycle(
		getTask: runner.host_.getTask,
		persistStatus: (int tid, string status, string resultText, string failureText) {
			publications ~= status == "failed" ? "status:failed:" ~ failureText ~ ":" ~ resultText : "status:" ~ status;
		},
		publishSnapshot: (int tid) {
			auto entry = buildCatalogRow(*task, 0, false, task.projectPath, false);
			publications ~= "snapshot:" ~ cast(string) task.status
				~ ":" ~ task.failureText ~ ":" ~ task.resultText
				~ (entry.agent_bound ? ":bound" : ":unbound")
				~ (runner.sessionForTask(tid) is null ? ":stopped" : ":mapped");
		},
	);
	TaskStatus[] terminalOutcomes;
	auto hub = new ClientHub;
	auto ws = new TestWebSocket;
	scope(exit) ws.disconnectIfConnected("test complete", DisconnectType.requested);
	addTestClient(hub, ws);
	hub.subscribe(ws.client, 1, Nullable!HistoryOperations.init, task.history.generation);
	int startupHistoryResets;
	int historyUnsubscriptions;
	int historyReloads;
	auto historyResolution = TaskHistoryResolution.noSession();
	if (resumeId.length && startupReport.translated.length)
	{
		auto path = buildPath(root, "resumed.jsonl");
		write(path, "");
		historyResolution = TaskHistoryResolution.access(
			HistoryAccess(agent, NativeHistoryProfile(agent.driver, root), resumeId, path));
	}
	import cydo.workflow.history.native_history : prepareHistoryIndexForTest;
	prepareHistoryIndexForTest(agent, NativeHistoryProfile(agent.driver, buildPath(fixture.root, "claude-profile")));
	task.history.reset(Watermark.none());
	hub.subscribe(ws.client, 1, Nullable!HistoryOperations.init, task.history.generation);
	auto historyPipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		sendTo: &hub.sendTo,
		clientConnected: &hub.isConnected,
		getTask: runner.host_.getTask,
		planBroadcast: (int tid, TranslatedEvent event) => HistoryBroadcastPlan.init,
		sendToSubscribed: &hub.sendToSubscribed,
		subscribe: &hub.subscribe,
		resolveTaskHistory: (int tid) => historyResolution,
		historyOperations: (int tid, Agent agent) => HistoryOperations.init,
		broadcastHistoryOperations: (int tid) {},
		normalizeKnownSystemMessageMeta: (string event, int tid) => event,
		sendTaskDetails: (Client socket, int tid) => hub.sendTo(socket, taskDetailsFrameForTest(tid)),
		taskState: (int tid) => TaskStateMessage(tid: tid),
		makeTaskDiagnosticEventJson: (string subject, string body) =>
			toJson(TaskDiagnosticEvent("cydo/task_diagnostic",
				TaskDiagnosticSeverity.error, subject, body)),
	));
	with (runner.host_)
	{
		agentForTask = (int tid) => agent;
		taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
		shuttingDown = () => false;
		publishTaskSnapshot = lifecycle.publishSnapshot;
		broadcastTask = (int tid, TranslatedEvent event) {
			if (translatedEventAs!TranslatedEventHead(event.translated).type == "turn/result")
				historyPipeline.appendAndBroadcastTaskEvent(tid, event);
		};
		hasPendingChildQuestion = (int tid) => false;
		sendPendingChildAnswerReminder = (int tid, AgentSession target) => false;
		hasLiveBatchOwner = (int tid) => false;
		touchAndPersistLastActive = (int tid) {};
		ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution.init;
		finalReconcileJsonlIfPresent = (int tid, Nullable!TaskHistoryResolution resolution) {};
		ingestTranscriptRows = (int tid, const(string)[] rows) {};
		stopJsonlWatch = (int tid) {};
		failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {};
		failPendingPermissionPromptOnExit = (int tid) {};
		resetHistoryWatermarkOnly = (int tid) {
			startupHistoryResets++;
			task.history.reset(deferredReset ? Watermark.atBytes(42) : Watermark.none());
			historyUnsubscriptions++;
			hub.unsubscribeAll(tid);
			historyReloads++;
			hub.broadcast(toJson(TaskReloadMessage(tid: tid, reason: TaskReloadReason.exit)));
		};
		resetHistoryWatermarkAfterExit = (int tid) {
			task.history.reset(Watermark.none());
			hub.unsubscribeAll(tid);
			historyReloads++;
			hub.broadcast(toJson(TaskReloadMessage(tid: tid, reason: TaskReloadReason.exit)));
		};
		persistResultText = (int tid, string result) { publications ~= "result:" ~ result; };
		persistFailureText = (int tid, string reason) { publications ~= "failure:" ~ reason; };
		transitionTask = &lifecycle.transitionTask;
		transitionTaskFrom = &lifecycle.transitionTask;
		appendTaskDiagnostic = &historyPipeline.appendTaskDiagnostic;
		appendTaskEvent = &historyPipeline.appendTaskEvent;

		recordChildTerminal = (int tid) {
			terminalOutcomes ~= task.status;
			return true;
		};
	}

	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1),
		ProcessState.Dead));
	void runLaunchTick()
	{
		auto handlers = &__traits(getMember, socketManager, "nextTickHandlers");
		assert(handlers.length);
		handlers.drain();
	}

	if (failDuringCreate || missingCredential)
	{
		Exception[] rejections;
		void requestWake()
		{
			runner.resumeTask(1).then(() { assert(false, "launch unexpectedly succeeded"); },
				(Exception e) { rejections ~= e; }).ignoreResult();
		}
		requestWake();
		int deadGrants;
		if (deadOrder.length)
		{
			if (deadOrder == "staged")
				while (publications.length == 0)
					runLaunchTick();
			runner.requestDead(1, { ++deadGrants; }).ignoreResult();
			requestWake();
		}
		drainNextTicks();
		assert(rejections.length == (deadOrder.length ? 2 : 1));
		assert(deadGrants == (deadOrder.length ? 1 : 0));
		if (missingCredential)
		{
			assert(rejections[0].msg.startsWith("sandbox.env.ANTHROPIC_API_KEY: "), rejections[0].msg);
			assert(rejections[0].msg.canFind(credentialPath), rejections[0].msg);
			failure = rejections[0].msg;
		}
		if (deadOrder == "same tick")
			assert(cast(SessionSubmissionCancelled) rejections[0]);
		else
			assert(cast(TaskWakeFailed) rejections[0] && rejections[0].msg == failure);
		if (deadOrder.length)
			assert(cast(TaskWakeFailed) rejections[1] && rejections[1].msg == failure);
		assert(!task.processQueue.alivePending && !task.processQueue.deadPending);
		assert(runner.sessionForTask(1) is null);
		assert(agent.sessions.length == 0);
		assert(task.launch.nativeHistoryProfile.root.length == 0);
		assert(task.agentBound == (resumeId.length > 0));
	}
	else
	{
		auto wake = runner.resumeTask(1);
		Exception rejected;
		wake.except((Exception e) { rejected = e; }).ignoreResult();
		if (exitBeforeGrant)
		{
			while (!agent.sessions.length)
				runLaunchTick();
			assert(task.processQueue.alivePending);
		}
		else
			drainNextTicks();
		assert(agent.sessions.length == 1 && agent.resumeId == resumeId);
		assert(task.status == (initialStatus == TaskStatus.pending && !draft
			? TaskStatus.active : initialStatus));
		publications.length = 0;
		auto session = agent.sessions[0];
		session.failureAtExit = startupFailure;
		session.reportAtExit = startupReport;
		session.execFailureAtExit = execFailureAtExit;
		task.sessionKilled = stoppedByUser;
		task.history.reset(Watermark.atBytes(42));
		auto generation = task.history.generation;
		if (!exitBeforeGrant)
		{
			session.beginEnding(EndingCause.lost);
			assert(task.ending);
		}
		if (transportRecovery)
		{
			drainNextTicks();
			assert(task.processQueue.deadPending && task.killPromise !is null);
		}
		session.exit(execFailureAtExit.isNull && startupFailure.length > 0 ? 1 : 127);
		assert(!task.ending);
		drainNextTicks();
		assert(task.history.generation > generation);
		assert(task.history.watermark == (deferredReset ? Watermark.atBytes(42) : Watermark.none()));
		assert(startupHistoryResets == (genericExit ? 0 : 1));
		assert(historyUnsubscriptions == (genericExit ? 0 : 1));
		if (genericExit)
			failure = stoppedByUser ? (draft ? null : "The shared Codex app-server was killed")
				: "Process exited unexpectedly";
		else if (!execFailureAtExit.isNull)
			failure = expectedExecMessage;
		if (exitBeforeGrant)
			assert(cast(SessionSubmissionCancelled) rejected);
		else
			assert(rejected is null);
	}

	const statusAfterExit = draft ? TaskStatus.pending : TaskStatus.failed;
	assert(task.status == statusAfterExit);
	assert(task.failureText == failure && task.resultText == "");
	string[] expectedPublications;
	if (!failDuringCreate && !missingCredential)
	{
		auto startedStatus = initialStatus == TaskStatus.pending && !draft ? TaskStatus.active : initialStatus;
		expectedPublications ~= "snapshot:" ~ cast(string) startedStatus ~ ":::bound:mapped";
		expectedPublications ~= "snapshot:" ~ cast(string) startedStatus ~ ":::bound:stopped";
		if (resumeId.length == 0)
			expectedPublications ~= "snapshot:" ~ cast(string) startedStatus ~ ":::unbound:stopped";
	}
	if (!draft || !stoppedByUser || !genericExit || failDuringCreate || missingCredential)
		expectedPublications ~= initialStatus == TaskStatus.failed || draft
			? "failure:" ~ failure : "status:failed:" ~ failure ~ ":";
	if (!draft || failure.length || !genericExit || failDuringCreate || missingCredential)
		expectedPublications ~= "snapshot:" ~ cast(string) statusAfterExit ~ ":" ~ failure ~ ":"
			~ (resumeId.length > 0 ? ":bound" : ":unbound") ~ ":stopped";
	assert(publications == expectedPublications,
		format!"Expected publications %s, got %s"(expectedPublications, publications));
	assert(terminalOutcomes == (draft && genericExit && !failDuringCreate && !missingCredential && !stoppedByUser
		? [] : [statusAfterExit]));
	assert(historyReloads == 1 && historyUnsubscriptions == (genericExit ? 0 : 1));
	assert(ws.sent.length == 1);
	assert(jsonParse!TaskReloadMessage(ws.sent[0]).reason == TaskReloadReason.exit);
	if (genericExit)
	{
		assert(task.history.length == 0);
		return;
	}
	string replayOnlyEvent()
	{
		auto start = ws.sent.length;
		historyPipeline.handleRequestHistory(ws.client, 1);
		auto frames = ws.sent[start .. $];
		assert(frames.length == 5);
		assert(jsonParse!TaskHistoryStartMessage(frames[1]).type == "task_history_start");
		assert(jsonParse!TaskHistoryEndMessage(frames[$ - 1]).type == "task_history_end");
		assert(task.history.length == 1);
		auto event = parseRawTaskEnvelope(frames[2]).event;
		assert(event == parseRawTaskEnvelope(cast(string) task.history[0].toGC()).event);
		return event;
	}
	auto replayEvent = replayOnlyEvent();
	if (startupReport.translated.length)
	{
		assert(replayEvent == startupReport.translated);
		assert(task.history.rawAt(0) == startupReport.raw);
		if (resumeId.length)
		{
			task.history.reload(watermarkFromPath(historyResolution.requireAccess().path));
			assert(!task.history.isLoaded);
			hub.unsubscribeAll(1);
			assert(replayOnlyEvent() == startupReport.translated);
			assert(task.history.rawAt(0) == startupReport.raw);
		}
		return;
	}
	static struct Diagnostic
	{
		string type;
		string severity;
		string subject;
		string body;
	}
	auto diagnostic = jsonParse!Diagnostic(replayEvent);
	assert(diagnostic.type == "cydo/task_diagnostic");
	assert(diagnostic.severity == TaskDiagnosticSeverity.error);
	if (failDuringCreate || missingCredential)
	{
		assert(diagnostic.subject == "Failed to resume session");
		assert(diagnostic.body.canFind(failure));
		assert(!diagnostic.body.canFind("npm install"));
	}
	else if (!execFailureAtExit.isNull)
	{
		auto execFailure = execFailureAtExit.get;
		assert(diagnostic.subject == "Failed to resume session");
		assert(diagnostic.body.canFind("`" ~ execFailure.executable ~ "`"));
		assert(diagnostic.body.canFind("CYDO_CLAUDE_BIN"));
		if (execFailure.errorNumber == ENOENT)
		{
			assert(diagnostic.body.canFind("npm install -g @anthropic-ai/claude-code"));
			assert(diagnostic.body.canFind("on `PATH`") == !execFailure.executable.canFind('/'));
		}
		else
		{
			assert(diagnostic.body.canFind(strerror(execFailure.errorNumber).fromStringz));
			assert(diagnostic.body.canFind("`EACCES`"));
			assert(!diagnostic.body.canFind("npm install"));
		}
	}
	else
		assert(diagnostic.subject == "Agent startup failed" && diagnostic.body == markdownLiteral(failure));
}

@("Runner retains a startup refusal in the new history generation")
unittest
{
	auto report = TranslatedEvent(
		`{"type":"turn/result","startup_failure_reason":"proxy_invalid"}`,
		`{"type":"result","startup_failure_reason":"proxy_invalid"}`);
	testStartupFailureAtExit(null, TaskStatus.pending,
		startupFailure: "Claude refused to start (proxy_invalid): Invalid proxy URL",
		startupReport: report);
}

@("A resumed Claude startup refusal is replayed once after history reload")
unittest
{
	auto report = TranslatedEvent(
		`{"type":"turn/result","startup_failure_reason":"proxy_invalid"}`,
		`{"type":"result","startup_failure_reason":"proxy_invalid"}`);
	testStartupFailureAtExit("existing-session", TaskStatus.active,
		startupFailure: "Claude refused to start (proxy_invalid): Invalid proxy URL",
		startupReport: report);
}

@("Runner reloads subscribed history after synchronous resume setup fails")
unittest
{
	testStartupFailureAtExit("existing-session", TaskStatus.active,
		failDuringCreate: true, deferredReset: true);
}

@("Runner reloads subscribed history after a deferred failed-resume reset")
unittest
{
	import core.stdc.errno : ENOENT;

	testStartupFailureAtExit("existing-session", TaskStatus.active,
		execFailureAtExit: Nullable!ExecFailure(ExecFailure("custom-claude", ENOENT)),
		startupFailure: null, expectedExecMessage: "Failed to execute `custom-claude`: No such file or directory",
		deferredReset: true);
}

@("Runner persists a typed startup failure from a fresh session")
unittest
{
	testStartupFailureAtExit(null, TaskStatus.pending);
	testStartupFailureAtExit(null, TaskStatus.pending, false, true);
	testStartupFailureAtExit(null, TaskStatus.pending, false, false, null, true);
}

@("Runner persists a typed startup failure from a resumed session")
unittest
{
	foreach (status; [TaskStatus.active, TaskStatus.alive, TaskStatus.waiting,
		TaskStatus.completed, TaskStatus.failed])
		testStartupFailureAtExit("existing-session", status);
}

@("Runner suggests installing a missing CLI on fresh launch and resume")
unittest
{
	import core.stdc.errno : ENOENT;

	auto failure = Nullable!ExecFailure(ExecFailure("custom-claude", ENOENT));
	enum expected = "Failed to execute `custom-claude`: No such file or directory";
	testStartupFailureAtExit(null, TaskStatus.pending,
		execFailureAtExit: failure, startupFailure: null, expectedExecMessage: expected);
	foreach (status; [TaskStatus.active, TaskStatus.alive, TaskStatus.waiting,
		TaskStatus.completed, TaskStatus.failed])
		testStartupFailureAtExit("existing-session", status,
			execFailureAtExit: failure, startupFailure: null, expectedExecMessage: expected);
}

@("Runner prioritizes an absolute missing CLI over a concurrent readiness failure")
unittest
{
	import core.stdc.errno : ENOENT;

	testStartupFailureAtExit("existing-session", TaskStatus.active,
		execFailureAtExit: Nullable!ExecFailure(ExecFailure("/missing/custom-claude", ENOENT)),
		startupFailure: "App server did not become ready.",
		expectedExecMessage: "Failed to execute `/missing/custom-claude`: No such file or directory");
}

@("Runner reports permission denied without an install hint")
unittest
{
	import core.stdc.errno : EACCES;

	testStartupFailureAtExit(null, TaskStatus.pending,
		execFailureAtExit: Nullable!ExecFailure(ExecFailure("/opt/custom-claude", EACCES)),
		startupFailure: null,
		expectedExecMessage: "Failed to execute `/opt/custom-claude`: Permission denied");
}

@("Runner treats exit 127 without a startup failure as a generic process exit")
unittest
{
	testStartupFailureAtExit(null, TaskStatus.pending, startupFailure: null);
}

@("Runner suppresses the install hint when the user stops a failing launch")
unittest
{
	import core.stdc.errno : ENOENT;

	testStartupFailureAtExit(null, TaskStatus.pending,
		execFailureAtExit: Nullable!ExecFailure(ExecFailure("custom-claude", ENOENT)),
		startupFailure: null, stoppedByUser: true);
}

@("Runner reports a missing sandbox credential as a launch failure")
unittest
{
	testStartupFailureAtExit("existing-session", TaskStatus.failed,
		false, false, null, false, true);
}

@("Runner publishes synchronous session creation failures")
unittest
{
	testStartupFailureAtExit(null, TaskStatus.pending, true);
	testStartupFailureAtExit("existing-session", TaskStatus.failed, true);
	foreach (order; ["same tick", "staged"])
		testStartupFailureAtExit(null, TaskStatus.pending, true, false, order);
}

@("busy undo exit preserves history and a rejected Codex revert preserves a settled failure")
unittest
{
	import std.conv : to;
	import std.file : rmdirRecurse, tempDir;
	import std.process : thisProcessID;

	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.domain.tasks.model : Watermark;
	import cydo.workflow.tasks.mutations : rejectBusyCodexRevertForTest;
	import ae.sys.data : Data;
	import ae.net.asockets : ConnectionState, DisconnectType;
	import cydo.web.client_hub : ClientHub, addTestClient;
	import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;

	auto scratch = TestDir("tr");
	auto root = buildPath(scratch.path, "cydo-undo-stop-exit");
	auto workspace = buildPath(root, "workspace");
	mkdirRecurse(workspace);
	scope (exit) rmdirRecurse(root);
	auto fixture = GitMetadataLaunchFixture(root: root, workspaceRoot: workspace);
	auto catalog = gitMetadataTaskCatalog(fixture,
		"task_types:\n  runner:\n    model_class: large\n");

	void exercise(Agent agent, bool settledFailure = false)
	{
		TaskTable tasks;
		tasks[1] = TaskData(1, "local", "");
		auto task = &tasks[1];
		task.history.reset(Watermark.none());
		task.taskType = "runner";
		task.agentName = agent.driver.to!string;
		task.status = TaskStatus.alive;
		auto runner = gitMetadataTestRunner(&tasks, catalog, fixture,
			unrestrictedLaunchTestSandbox(), "", workspace, driver: agent.driver);
		scope (exit) runner.cleanupTaskLaunch(task);
		string persistedStatus, persistedResult;
		auto lifecycle = TaskLifecycle(
			getTask: (int tid) => tid in tasks,
			persistStatus: (int tid, string status, string result, string failureText) {
				persistedStatus = status;
				persistedResult = result;
			},
		);
		int watermarkOnlyResets;
		int fullHistoryResets;
		int reloads;
		int[] exitCodes;
		auto hub = new ClientHub;
		auto ws = new TestWebSocket;
		scope(exit)
			ws.disconnectIfConnected("test complete", DisconnectType.requested);
		addTestClient(hub, ws);
		hub.subscribe(ws.client, 1, Nullable!HistoryOperations.init, task.history.generation);
		with (runner.host_)
		{

			applyTaskTransition = &lifecycle.applyTransition;
			persistResultText = (int tid, string result) { persistedResult = result; };
			taskAgent = (const TaskData* task) => testTaskAgent(task.agentName, agent);
			shuttingDown = () => false;
			publishTaskSnapshot = (int tid) {};
			broadcastTask = (int tid, TranslatedEvent event) {
				import std.json : parseJSON;
				auto fields = parseJSON(event.translated);
				if (fields["type"].str == ProcessExitEvent.init.type)
					exitCodes ~= cast(int) fields["code"].integer;
			};
			hasPendingChildQuestion = (int tid) => false;
			sendPendingChildAnswerReminder = (int tid, AgentSession target) => false;
			pump = (int tid) => false;
			touchAndPersistLastActive = (int tid) {};
			ensureHistoryLoadedForExit = (int tid) => Nullable!TaskHistoryResolution.init;
			finalReconcileJsonlIfPresent = (int tid, Nullable!TaskHistoryResolution resolution) {};
			broadcastHistoryOperations = (int tid) {};
			ingestTranscriptRows = (int tid, const(string)[] rows) {};
			stopJsonlWatch = (int tid) {};
			failSessionQuestionsOnExit = (int tid, bool plannedContinuation) {};
			failPendingPermissionPromptOnExit = (int tid) {};
			resetHistoryWatermarkOnly = (int tid) {
				++watermarkOnlyResets;
				task.history.reset(Watermark.init);
				hub.unsubscribeAll(tid);
				++reloads;
			};
			resetHistoryWatermarkAfterExit = (int tid) {
				++fullHistoryResets;
				task.history.reset(Watermark.init);
				hub.unsubscribeAll(tid);
				++reloads;
			};
		}
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1),
			ProcessState.Dead));
		runner.resumeTask(1).ignoreResult();
		drainNextTicks();
		auto session = runner.sessionForTask(1);
		assert(session !is null && session.alive);
		auto generation = task.history.generation;
		task.setUndoStopInProgress(true, (int) {});
		enum failure = "independently settled child failure";
		if (settledFailure)
		{
			task.resultText = "last output";
			task.recordFailure(failure, "Task failed");
			lifecycle.applyTransition(1, [TaskStatus.alive], TaskStatus.failed,
				TaskNotificationChange.preserve);
			assert(!task.turns.failed);
		}

		bool stopped;
		runner.requestDead(1, mode: EndMode.cancelTurn)
			.then(() { stopped = true; }, (Exception e) { assert(false, e.msg); })
			.ignoreResult();
		drainNextTicks();
		assert(!stopped);
		if (auto claude = cast(DeferredExitTestSession) session)
		{
			assert(claude.inputClosed);
			claude.exit(0);
		}
		else
		{
			assert(session.inputClosed, "undo must end the Codex route");
			(cast(UnattachedExitTestCodexAgent) agent).confirmedExit(0);
		}
		drainNextTicksAndDueTimers();

		assert(stopped && runner.sessionForTask(1) is null,
			"The runner must handle the session exit and settle the stop");
		assert(reloads == 0 && fullHistoryResets == 0,
			"Undo owns the post-stop history reload");
		assert(hub.isSubscribed(ws.client, 1),
			"The old subscription must survive until undo finalization");
		if (agent.driver == AgentDriver.claude)
		{
			assert(watermarkOnlyResets == 0 && task.history.generation == generation);
			assert(exitCodes == [0]);
		}
		else
		{
			assert(watermarkOnlyResets == 0 && task.history.generation == generation,
				"Codex busy undo must preserve history until the revert settles");
			assert(exitCodes == [0], "Codex undo stop must publish one session exit");
			if (settledFailure)
			{
				assert(!task.turns.failed);
				assert(task.status == TaskStatus.failed && task.applyCodexUndoStopStatus !is null);
				task.history.noteLiveNativeTurn("turn-before-revert");
				rejectBusyCodexRevertForTest(task);
				assert(task.history.generation > generation);
				assert(task.history.liveNativeTurnIds.length == 0);
				assert(task.status == TaskStatus.failed && task.resultText == "last output" && task.failureText == failure);
				assert(persistedStatus == "failed" && persistedResult == "last output");
			}
		}
	}

	exercise(new DeferredExitTestAgent);
	exercise(new UnattachedExitTestCodexAgent);
	exercise(new UnattachedExitTestCodexAgent, true);
}

version (unittest) private enum CodexChildTeardown { close, exit, displaced }

version (unittest) private final class CodexRouteCapabilityProbe : CodexAgent
{
	override TaskCapabilities capabilities(TaskResourceKind kind, const ResourceLiveState state) pure
	{
		return TaskCapabilities(manage: kind == TaskResourceKind.codex_thread && state.routeAttached);
	}
}

version (unittest) private void checkCodexChildRouteTeardown(CodexChildTeardown path)
{
	import std.algorithm : canFind, sort;
	import cydo.agent.contract : ResourceDiscovery;
	import cydo.agent.drivers.codex : CodexChildRouteFixture, CodexSession, makeUnattachedCodexSessionForTest;
	import cydo.agent.drivers.codex.rpc : ThreadUnsubscribeParams;
	import cydo.agent.session : NativeRunView;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.web.snapshots : buildCatalogRow;
	import cydo.domain.tasks.model : TaskData, Watermark;
	import cydo.protocol : TaskStatus;
	import cydo.agent.contract : TaskResource;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import cydo.workflow.sessions.task_runner : TaskSessionRunner, TaskSessionRunnerHost;

	auto f = new CodexChildRouteFixture("owner");
	auto ownerTask = TaskData(f.ownerTid, "workspace", "/work");
	ownerTask.status = TaskStatus.active;
	auto child = TaskData(2, "workspace", "/work");
	auto grandchild = TaskData(3, "workspace", "/work");
	child.resource = TaskResource(TaskResourceKind.codex_thread, "child");
	child.title = "Child";
	child.status = TaskStatus.completed;
	child.parentTid = ownerTask.tid;
	grandchild.resource = TaskResource(TaskResourceKind.codex_thread, "grandchild");
	grandchild.title = "Grandchild";
	grandchild.parentTid = child.tid;
	child.history.reset(Watermark.driverServed());
	grandchild.history.reset(Watermark.driverServed());
	TaskData*[int] tasks = [1: &ownerTask, 2: &child, 3: &grandchild];
	int[] snapshots;
	int releases;
	auto agent = new CodexRouteCapabilityProbe;
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int tid) => tasks[tid],
		publishTaskSnapshot: (int tid) { snapshots ~= tid; },
	));
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => tasks[tid],
		taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
		openToolCalls: (int tid) {},
		startJsonlWatch: (int tid) {},
		closeToolCalls: (int tid) {},
		broadcastHistoryOperations: (int tid) {},
		discoverResource: (int tid, ref ResourceDiscovery report) {
			assert(tid == ownerTask.tid && report.resource == child.resource);
			assert(report.runId is null);
			return true;
		},
		releaseResourceRuns: (int tid) {
			assert(tid == ownerTask.tid);
			++releases;
			pipeline.releaseResourceRun(child.tid);
		},
		resourceTids: (int) => [child.tid, grandchild.tid],
		applyNativeRun: (int tid, NativeRunView view) { tasks[tid].resourceNativeRun = view; },
		shuttingDown: () => false,
		appendResourceEvent: (int, TranslatedEvent) {},
		publishTaskSnapshot: (int tid) { snapshots ~= tid; },
	));
	auto profile = NativeHistoryProfile(AgentDriver.codex, "/profile");
	if (path == CodexChildTeardown.displaced)
	{
		ownerTask.agentSessionId = "owner";
		runner.installResourceTestOwner(ownerTask.tid, f.owner, agent, profile);
	}
	else
		runner.bindResourceTestOwner(ownerTask.tid, f.owner, agent, profile);
	snapshots = null;

	foreach (task; [&child, &grandchild])
	{
		assert(runner.attachResourceRoute(ownerTask.tid, task.tid));
		assert(!runner.attachResourceRoute(ownerTask.tid, task.tid));
		assert(f.server.hasThreadRouteForTest(task.resource.id));
		assert(runner.admitTask(*task).capabilities.manage);
	}
	assert(snapshots == [child.tid, grandchild.tid]);
	snapshots = null;
	assert(f.connection.sentMessages.length == 0);

	f.status("child", "active");
	assert(buildCatalogRow(child, 0, false, child.projectPath, false).status == "active");

	CodexSession replacement;
	final switch (path)
	{
		case CodexChildTeardown.close:
			runner.resourceSessionForTask(child).end(EndMode.finishTurn);
			assert(child.isRunning(false));
			f.status("child", "idle");
			f.owner.end(EndMode.finishTurn);
			f.server.confirmedExit(0);
			break;
		case CodexChildTeardown.exit:
			f.server.confirmedExit(1);
			break;
		case CodexChildTeardown.displaced:
			void delegate(int) confirmedExit;
			replacement = makeUnattachedCodexSessionForTest(ownerTask.tid, SessionConfig.init, confirmedExit);
			runner.installResourceTestOwner(ownerTask.tid, replacement, agent, profile);
			assert(runner.sessionForTask(ownerTask.tid) is replacement);
			assert(!f.server.hasThreadRouteForTest("child") && !f.server.hasThreadRouteForTest("grandchild"));
			assert(!child.isRunning(false));
			f.status("child", "idle");
			f.owner.end(EndMode.finishTurn);
			f.server.confirmedExit(0);
			break;
	}
	drainNextTicksAndDueTimers();
	assert(f.server.dead);
	auto entry = buildCatalogRow(child, 0, false, child.projectPath, false);
	assert(releases == 1 && entry.status == "completed" && !entry.isProcessing);
	assert(runner.sessionForTask(ownerTask.tid) is replacement);
	foreach (id; ["owner", "child", "grandchild"])
		assert(!f.server.hasThreadRouteForTest(id));
	foreach (task; [&child, &grandchild])
		assert(!runner.admitTask(*task).capabilities.manage);
	assert(snapshots.canFind(child.tid) && snapshots.canFind(grandchild.tid));
	if (path == CodexChildTeardown.exit)
		assert(f.connection.sentMessages.length == 0);
	else
	{
		auto expected = path == CodexChildTeardown.close
			? ["child", "owner"] : ["child", "grandchild", "owner"];
		string[] released;
		foreach (id; expected)
		{
			auto request = f.connection.takeRequest("thread/unsubscribe");
			released ~= jsonParse!ThreadUnsubscribeParams(toJson(request.params)).threadId;
		}
		assert(released.sort().release == expected);
		assert(f.connection.sentMessages.length == 0);
	}
}

@("Closing an owner reaps any remaining child routes")
unittest
{
	checkCodexChildRouteTeardown(CodexChildTeardown.close);
}

@("Owner server exit removes child routes and republishes their snapshots")
unittest
{
	checkCodexChildRouteTeardown(CodexChildTeardown.exit);
}

@("Replacing the owner closes its previous child routes")
unittest
{
	checkCodexChildRouteTeardown(CodexChildTeardown.displaced);
}
