module cydo.workflow.tools.session_integration_test;

version (unittest) import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner;

version (unittest) import cydo.agent.resolver : testTaskAgent;

version (unittest):

import cydo.workflow.tools.backend : RecordingEnricher, makeTestWorkflowToolsBackend;
import cydo.domain.tasks.model : receiveForTest, withTestProcessQueue;
import cydo.foundation.testing : ScopedEnv, repositoryTestPath, testGitEnvironment, TestDir;
import std.conv : to;
import std.algorithm : canFind;
import std.file : exists, mkdirRecurse;
import std.path : buildPath;
import std.typecons : Nullable;
import ae.net.asockets : onNextTick, socketManager;
import ae.utils.json : JSONFragment, jsonParse, toJson;
import ae.utils.promise : Promise, reject, resolve;
import cydo.agent.contract : Agent;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.session : AgentSession, EndMode, SessionSubmissionCancelled, SubmissionOutcome, TaskWakeFailed;
import cydo.mcp.tool_descriptions : ToolDescriptionViolation;
import cydo.protocol : ContentBlock, TranslatedEvent;
import cydo.runtime.config : AgentDriver, CydoConfig, UnsandboxedCommandExecution;
import cydo.runtime.launch.sandbox_materialization : taskTmpHostPath;
import cydo.runtime.launch.types : RuntimeDirBase, AgentScopeHost;
import launchSandbox = cydo.runtime.launch.sandbox;
import cydo.workflow.history.native_history : TaskHistoryResolution;
import cydo.domain.tasks.model : PendingContinuation, ProcessState, TaskProcessQueue, TaskWakeWrite, TurnClaim, TurnPurpose, TaskData, TaskStatus;
import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.domain.policy.permissions : PermissionSettings;
import cydo.workflow.sessions.yield_gates : YieldGateFinding, shouldRetryYieldGate;
import cydo.workflow.sessions.disk_usage : DiskEvaluation;
import cydo.domain.tasks.yield_gate : YieldGate;
import cydo.foundation.testing : drainNextTicks;
import cydo.workflow.sessions.task_runner : GitMetadataLaunchFixture, MemoryExitFixture,
	SynchronousCloseTestAgent, TaskSessionRunner, TaskSessionRunnerHost, YieldGateTestAgent,
	YieldGateTestSession, assertRunnerMcpConfigCleanup, gitMetadataTaskCatalog,
	unrestrictedLaunchTestSandbox, withGitMetadataLaunchFixture;

version (unittest) private enum PermissionTeardown
{
	stop, closeStdin, observedExit, missingTask,
}

version (unittest) private void assertPermissionPromptTeardown(scope ref const(ScopedEnv) gitEnv, PermissionTeardown path)
{
	import ae.net.asockets : socketManager;
	import std.process : environment;
	import cydo.domain.tasks.model : PendingPermission, PermissionPromptMessage, WsMessage;
	import cydo.mcp : McpResult, ToolCallCancellation;
	import cydo.workflow.tools.backend : WorkflowToolsBackend, WorkflowToolsHost;

	auto agent = new SynchronousCloseTestAgent;
	WorkflowToolsBackend backend;
	assertRunnerMcpConfigCleanup(gitEnv, "cydo-task-runner-permission-" ~ path.to!string, "claude",
		"CYDO_CLAUDE_BIN", agent, false, (runner, tasks, lifecycle) {
			auto env = ScopedEnv(["SHELL": "/bin/sh"]);

			string[] shown;
			int clears;
			bool[] attentionWrites;
			backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
				canReceiveAsk: (int tid) => true,
				getTask: (int tid) => tid in *tasks,
				permissionSettings: (const TaskData*) => PermissionSettings.init,
				sendPermissionPrompt: (int tid, const PendingPermission pending) {
					assert(tid == 1);
					assert(pending.prompt.toolName == "UnsandboxedCommand");
					shown ~= pending.prompt.toolUseId;
				},
				clearPermissionPrompt: (int tid) { assert(tid == 1); clears++; },
				persistNeedsAttention: (int tid, bool needsAttention) {
					assert(tid == 1);
					attentionWrites ~= needsAttention;
				},
				touchTask: (int tid) {},
				persistLastActive: (int tid, long lastActive) {},
				broadcastTaskUpdate: (int tid) {},
			));

			auto task = 1 in *tasks;
			task.unsandboxedCommandExecution = UnsandboxedCommandExecution.ask;
			auto cwd = task.projectPath;
			string[] replay()
			{
				string[] ids;
				backend.replayPendingClientPrompts(1, (string payload) {
					ids ~= jsonParse!PermissionPromptMessage(payload).tool_use_id;
				});
				return ids;
			}

			McpResult[] visibleResults, queuedResults;
			backend.handleUnsandboxedCommand("1", "printf ran > visible-marker",
				"Write the visible marker", cwd, 5, new ToolCallCancellation).then((McpResult result) { visibleResults ~= result; });
			backend.handleUnsandboxedCommand("1", "printf ran > queued-marker",
				"Write the queued marker", cwd, 5, new ToolCallCancellation).then((McpResult result) { queuedResults ~= result; });
			assert(shown.length == 1 && replay() == shown);
			assert(task.needsAttention && task.hasPendingQuestion);
			assert(attentionWrites == [true]);

			final switch (path)
			{
				case PermissionTeardown.stop:
					runner.killTask(1);
					break;
				case PermissionTeardown.closeStdin:
					agent.session.exitOnClose = false;
					runner.endTask(1);
					drainNextTicks();
					break;
				case PermissionTeardown.observedExit:
					agent.session.exit(0);
					break;
				case PermissionTeardown.missingTask:
					assert((*tasks).remove(1));
					agent.session.result();
					break;
			}

			assert(clears == 1);
			assert(shown.length == 1);
			socketManager.loop();
			assert(visibleResults.length == 1 && visibleResults[0].isError);
			assert(visibleResults[0].text == "Task exited");
			assert(queuedResults.length == 1 && queuedResults[0].isError);
			assert(queuedResults[0].text == "Task exited");

			auto remaining = 1 in *tasks;
			if (path == PermissionTeardown.missingTask)
			{
				assert(remaining is null);
				assert(attentionWrites == [true]);
			}
			else
			{
				assert(remaining !is null);
				assert(!remaining.needsAttention && !remaining.hasPendingQuestion);
				assert(remaining.notificationBody == "");
				assert(attentionWrites == [true, false]);
				assert(replay().length == 0);
			}

			auto writesAfterTeardown = attentionWrites.length;
			WsMessage response;
			response.type = "permission_prompt_response";
			response.tid = 1;
			response.tool_use_id = shown[0];
			response.content = JSONFragment(toJson(`{"behavior":"allow"}`));
			backend.handlePermissionPromptResponse(response);
			socketManager.loop();

			assert(visibleResults.length == 1 && queuedResults.length == 1);
			assert(clears == 1 && shown.length == 1);
			assert(attentionWrites.length == writesAfterTeardown);
			// Replay requires a live task. Restore the ID to check for stale prompts.
			if (remaining is null)
				(*tasks)[1] = TaskData(1, "local", cwd);
			assert(replay().length == 0);
			assert(!exists(buildPath(cwd, "visible-marker")));
			assert(!exists(buildPath(cwd, "queued-marker")));
		}, (int tid) { backend.failPendingPermissionPromptOnExit(tid); });
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertPermissionPromptTeardown(gitEnv, PermissionTeardown.stop);
}
unittest
{
	auto gitEnv = testGitEnvironment();

	assertPermissionPromptTeardown(gitEnv, PermissionTeardown.closeStdin);
}
unittest
{
	auto gitEnv = testGitEnvironment();

	assertPermissionPromptTeardown(gitEnv, PermissionTeardown.observedExit);
}
unittest
{
	auto gitEnv = testGitEnvironment();

	assertPermissionPromptTeardown(gitEnv, PermissionTeardown.missingTask);
}

version (unittest) private enum HeldEndProbe
{
	none, clean, branch, outputsThenDisk, disk, endNowScan, endNowPending, endNowAccepted,
	userDuringScan, userDuringGate, noReset, reset, shutdownBefore, shutdownScan, failedTurn,
	scanFailure, consumer, undoBlocks, undoUnverified, branchProbeThrows, scanSetupThrows,
	sharedTmpOverlap, failedOwnTurn,
}

version (unittest) private enum FollowUpProbe
{
	none, user, parentDuringUser, endAfterFailure, parentAfterEnd,
}

version (unittest) private void assertYieldGateRunnerCase(scope ref const(ScopedEnv) gitEnv,
	string caseName, bool outputsPresent, bool consumerWaiting, bool failedTurn,
	int exitCode, bool continuation, bool onYield, bool secondExit,
	bool retryFails = false, bool highDisk = false, bool deferredScan = false,
	string staleMode = null, bool rejectScan = false,
	bool bothNagged = false, bool diskFirstThenMissing = false,
	bool laterHigh = false, bool laterMissing = false,
	bool diskRetryFails = false, bool heldEventAtIdle = false,
	bool unansweredFollowUp = false, bool branchOff = false,
	bool isolateFilesystem = false, bool repeatReminderTurn = false, bool userEnd = false,
	TaskStatus statusAtEnd = TaskStatus.active, bool overlappingSubtask = false,
	bool failDiskSetup = false, bool failBranchProbe = false, HeldEndProbe endProbe = HeldEndProbe.none,
	FollowUpProbe followUp = FollowUpProbe.none)
{
	import ae.net.asockets : onNextTick, socketManager;
	import std.algorithm.searching : canFind;
	import std.conv : to;
	import std.file : readText, write;
	import cydo.runtime.storage.disk_usage : DiskScanInput, DiskSymlink, measureDiskUsage;
	import cydo.runtime.storage.nix_roots : NixClosureEntry;
	import cydo.workflow.sessions.shared_tmp_runs : SharedTmpExclusivity, SharedTmpRuns;
	import std.process : environment;
	import configy.attributes : SetInfo;
	import cydo.domain.task_types.definition : substituteVars;
	import cydo.domain.tasks.yield_gate : YieldGate;
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.mcp : McpResult, ToolCallCancellation;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.workflow.tools.backend : WorkflowToolsBackend, WorkflowToolsHost;
	import cydo.runtime.config : AgentConfig, WorkspaceConfig;
	import cydo.workflow.sessions.yield_gates : evaluateWorktreeBranchGate;
	import cydo.workflow.workspace.worktree : worktreeHeadStatus, WorktreeHeadStatus;

	withGitMetadataLaunchFixture(gitEnv, "cydo-yield-gate-" ~ caseName,
		(GitMetadataLaunchFixture fixture) {
			ScopedEnv pathEnv;
			if (isolateFilesystem)
			{
				// The test agent never executes the sandbox command.
				auto fakeBin = buildPath(fixture.root, "bin");
				mkdirRecurse(fakeBin);
				write(buildPath(fakeBin, "bwrap"), "");
				pathEnv = ScopedEnv(["PATH": fakeBin ~ ":" ~ environment.get("PATH", "")]);
			}
			auto yaml = "task_types:\n"
				~ "  runner:\n"
				~ "    model_class: large\n";
			if (onYield)
				yaml ~= "    on_yield:\n      task_type: next\n      prompt_template: prompts/blank.md\n"
					~ "  next:\n    model_class: large\n";
			auto catalog = gitMetadataTaskCatalog(fixture, yaml);
			auto config = new CydoConfig;
			config.sandbox = unrestrictedLaunchTestSandbox();
			AgentConfig configuredAgent;
			configuredAgent.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
			configuredAgent.sandbox = unrestrictedLaunchTestSandbox();
			configuredAgent.sandbox.env = [
				"HOME": buildPath(fixture.root, "home"),
				"CLAUDE_CONFIG_DIR": buildPath(fixture.root, "claude-profile"),
			];
			config.agents["claude"] = configuredAgent;
			auto workspaceSandbox = unrestrictedLaunchTestSandbox();
			workspaceSandbox.isolate_filesystem = SetInfo!bool(isolateFilesystem);
			config.workspaces = [WorkspaceConfig(name: "local", root: fixture.workspaceRoot,
				sandbox: workspaceSandbox)];

			auto persistence = Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast);
			assert(persistence.createTask("local", fixture.linkedCheckout) == 1);
			TaskData[int] tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "runner";
			tasks[1].agentName = "claude";
			tasks[1].status = TaskStatus.active;
			if (bothNagged)
			{
				auto mask = tasks[1].naggedYieldGates;
				mask.mark(YieldGate.outputs);
				mask.mark(YieldGate.diskCleanup);
				tasks[1].naggedYieldGates = mask;
				persistence.setYieldGatesNagged(1, mask);
				assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
					.loadTasks()[0].naggedYieldGates.bits == 3);
			}
			auto agent = new YieldGateTestAgent;
			bool keptQuestions;
			bool shuttingDown;
			TurnClaim gateClaim;
			string[] diagnostics;
			int checks, scans, retries, diskRetries, deliveries, failedDeliveries, completedLiveTurns,
				continuations,
				onYieldContinuations;
			auto pendingScan = deferredScan ? new Promise!DiskEvaluation : null;
			auto diskRetryError = new Exception("simulated disk retry failure");
			enum diskSetupError = "simulated disk setup failure";
			bool diskSetupFailureArmed;
			string exitingSharedTmpPath;
			SharedTmpRuns.Run exitedRun;
			DiskEvaluation diskEvaluation;
			diskEvaluation.usage.totalBytes = highDisk ? 10_485_760 : 0;
			auto sharedTmp = buildPath(fixture.root, "shared-tmp");
			auto hostTemporaryDir = buildPath(sharedTmp, "cydo-task-1");
			auto hostLink = buildPath(hostTemporaryDir, "result");
			enum storePath = "/nix/store/example";
			diskEvaluation.usage.symlinks = [DiskSymlink(hostLink, storePath, "")];
			diskEvaluation.nix.entries = [NixClosureEntry([hostLink], storePath, 1)];
			YieldGate[] retryGates;
			WorkflowToolsBackend backend;
			auto lifecycle = TaskLifecycle(
				getTask: (int tid) => tid in tasks,
				persistStatus: &persistence.setLifecycleStatus,
				onTaskTerminal: (int tid) => backend.onTaskTerminal(tid),
			);
			TaskSessionRunner runner;
			runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
				runtimeBase: RuntimeDirBase(fixture.root, "cydo"),
				getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
				taskDir: (const TaskData* td) => buildPath(fixture.root, "tasks", "task"),
				outputPath: (const TaskData* td) => buildPath(fixture.root, "tasks", "task", "output.md"),
				effectiveCwd: (const TaskData* td) => fixture.linkedCheckout,
				worktreePath: (const TaskData* td) => "",
				currentConfig: () => config,
				currentAgentScopeHost: () => Nullable!AgentScopeHost.init,
				permissionSettings: (const TaskData*) => PermissionSettings.init,
				reportMcpToolDescriptionLimit: (string path, string type,
					ToolDescriptionViolation[] violations) {},
				resolveSharedTmpPath: (int tid) {
					if (diskSetupFailureArmed)
					{
						assert(tid == 1);
						assert(tid !in runner.pendingDiskExits_);
						if (exitingSharedTmpPath !is null)
							exitedRun = runner.sharedTmpRuns_.trackedRunForTest(exitingSharedTmpPath, tid);
						diskSetupFailureArmed = false;
						throw new Exception(diskSetupError);
					}
					return sharedTmp;
				},
				mcpSocketPath: () => "",
				agentForTask: (int tid) => agent,
				taskAgent: (const TaskData* task) => testTaskAgent(task.agentName, agent),
				broadcastTask: (int tid, TranslatedEvent event) {},
				appendTaskDiagnostic: (int tid, string subject, string body) {
					diagnostics ~= subject;
					if (failBranchProbe)
					{
						assert(subject == "Pre-yield check failed" && body.canFind("rev-parse"));
						return;
					}
					assert(subject == (diskRetryFails
						? "Failed to request disk cleanup" : "Disk usage evaluation failed"));
					assert(body == (diskRetryFails
						? "simulated disk retry failure"
						: failDiskSetup ? diskSetupError : "simulated disk scan failure"));
				},
				publishTaskSnapshot: (int tid) {},
				hasLiveBatchOwner: (int tid) =>
					backend is null ? consumerWaiting : backend.hasLiveBatchOwner(tid),
				hasPendingChildQuestion: (int tid) =>
					backend !is null && backend.hasPendingChildQuestion(tid),
				failPresentedChildQuestions: (int tid, string reason) {
					backend.failPresentedChildQuestions(tid, reason);
				},
				sendPendingChildAnswerReminder: (int tid, AgentSession target) =>
					backend !is null && backend.sendPendingChildAnswerReminder(tid, target),
				checkOutputGate: (int tid) {
					checks++;
					return YieldGateFinding(YieldGate.outputs,
						outputsPresent ? null : "missing report");
				},
				checkWorktreeBranchGate: (int tid) {
					assert(tid == 1);
					if (failBranchProbe)
						worktreeHeadStatus(buildPath(fixture.root, "removed-worktree"), 7);
					auto status = WorktreeHeadStatus(branchOff ? "abc" : null, "", "abc");
					return evaluateWorktreeBranchGate(status, fixture.linkedCheckout, 7);
				},
				evaluateDiskUsage: (int tid) {
					scans++;
					if (staleMode == "relaunch" && scans > 1)
						return resolve(DiskEvaluation.init);
					return deferredScan ? pendingScan : resolve(diskEvaluation);
				},
				finalizeCompletedSubTask: (int tid) {
					deliveries++;
					tasks[tid].status = TaskStatus.completed;
					return true;
				},
				recordChildTerminal: (int tid) {
					failedDeliveries++;
					return true;
				},
				failSessionQuestionsOnExit: (int tid, bool plannedContinuation) {
					keptQuestions = plannedContinuation;
				},
				failPendingPermissionPromptOnExit: (int tid) {},
				abandonToolCalls: (int tid) {},
				closeToolCalls: (int tid) {},
				openToolCalls: (int tid) {},
				pump: (int tid) => backend !is null && backend.pump(tid),
				cancelExitBackgroundWork: (int tid) {},
				resetHistoryWatermarkAfterExit: (int tid) => false,
				touchAndPersistLastActive: (int tid) {},
				transitionTask: (int tid, TaskStatus from, TaskStatus to,
					TaskNotificationChange change) { tasks[tid].status = to; },
				transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to,
					TaskNotificationChange change) {
					if (repeatReminderTurn || followUp == FollowUpProbe.parentAfterEnd)
						lifecycle.applyTransition(tid, from, to, change);
					else
						tasks[tid].status = to;
				},
				persistResultText: &persistence.setResultText,
				persistYieldedOutcome: &persistence.setYieldedOutcome,
				markYieldGateNagged: (int tid, YieldGate gate) {
					auto mask = tasks[tid].naggedYieldGates;
					mask.mark(gate);
					persistence.setYieldGatesNagged(tid, mask);
					tasks[tid].naggedYieldGates = mask;
				},
				requestYieldGateRetry: (int tid, YieldGateFinding finding) {
					if (heldEventAtIdle)
						assert(deliveries == 0 && failedDeliveries == 0);
					auto storedMask = Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
						.loadTasks()[0].naggedYieldGates;
					assert(storedMask.contains(finding.gate));
					if (finding.gate == YieldGate.outputs)
						assert(finding.detail == "missing report");
					else if (finding.gate == YieldGate.worktreeBranch)
					{
						assert(finding.vars["worktree_path"] == fixture.linkedCheckout);
						assert(finding.vars["branch"] == "cydo/7");
						assert(finding.vars["head"] == "a detached HEAD at abc");
						auto templatePath = buildPath(repositoryTestPath("defs"),
							"gates", "worktree_branch.md");
						auto body = substituteVars(readText(templatePath), finding.vars);
						assert(body.canFind("Your worktree " ~ fixture.linkedCheckout
							~ " is assigned the branch `cydo/7`"));
						assert(body.canFind("on a detached HEAD at abc."));
						assert(body.canFind("`git switch -C cydo/7`"));
						assert(storedMask.bits == (outputsPresent ? 4 : 5));
					}
					else
					{
						assert(finding.gate == YieldGate.diskCleanup);
						assert(finding.vars["total_bytes"] == "10485760");
						if (overlappingSubtask)
							assert(finding.vars["shared_tmp_attribution"] == "own_and_subtasks");
						if (endProbe == HeldEndProbe.sharedTmpOverlap)
							assert(finding.vars["shared_tmp_attribution"] == "shared");
						auto templatePath = buildPath(repositoryTestPath("defs"),
							"gates", "disk_cleanup.md");
						auto body = substituteVars(readText(templatePath), finding.vars);
						auto temporaryDir = isolateFilesystem ? "/tmp/cydo-task-1" : hostTemporaryDir;
						assert(body.canFind("\nTemporary directory " ~ temporaryDir ~ ": 0 bytes\n"), body);
						assert(body.canFind("\n1 " ~ storePath ~ " "
							~ buildPath(temporaryDir, "result") ~ "\n"), body);
						diskRetries++;
					}
					retryGates ~= finding.gate;
					retries++;
					if (endProbe != HeldEndProbe.none && !consumerWaiting)
						gateClaim = runner.claimTurn(tid, TurnPurpose.gate);
					if (retryFails && finding.gate == YieldGate.outputs)
						throw new Exception("simulated retry submission failure");
					if (diskRetryFails && finding.gate == YieldGate.diskCleanup)
						throw diskRetryError;
				},
				spawnContinuation: (int tid) { continuations++; },
				spawnOnYieldContinuation: (int tid) { onYieldContinuations++; },
				emitTaskReload: (int tid) {},
				ingestTranscriptRows: (int tid, const(string)[] rows) {},
				startJsonlWatch: (int tid) {},
				broadcastHistoryOperations: (int tid) {},
				ensureHistoryLoadedForExit: (int tid) => Nullable!TaskHistoryResolution.init,
				finalReconcileJsonlIfPresent: (int tid, Nullable!TaskHistoryResolution r) {},
				stopJsonlWatch: (int tid) {},
				shuttingDown: () => shuttingDown,
				onTaskTurnCompletedAlive: (int tid) { completedLiveTurns++; },
				taskTypeCatalog: catalog,
			));

			tasks[1].processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1));
			if (heldEventAtIdle || unansweredFollowUp || endProbe == HeldEndProbe.consumer
				|| followUp != FollowUpProbe.none)
			{
				assert(persistence.createTask("local", fixture.linkedCheckout) == 2);
				persistence.setParentTid(1, 2);
				persistence.setRelationType(1, "subtask");
				tasks[2] = TaskData(2, "local", fixture.linkedCheckout);
				tasks[2].status = TaskStatus.active;
				tasks[1].parentTid = 2;
				tasks[1].relationType = "subtask";
			}

			enum originalReport = "Original task report";
			enum userReport = "Report after user follow-up";
			void expectUserSessionOpen(AgentSession session)
			{
				assert(runner.writableSession(1) is session, "the user's session must stay writable");
				assert(tasks[1].status == TaskStatus.active);
				assert(tasks[1].resultText == userReport);
				assert(checks == 0 && scans == 0);
				assert(onYieldContinuations == 0 && continuations == 0);
			}
			void runUserFollowUp(TaskStatus priorStatus)
			{
				tasks[1].status = priorStatus;
				tasks[1].resultText = originalReport;
				persistence.setLifecycleStatus(1, priorStatus, originalReport);
				auto claim = runner.claimTurn(1, TurnPurpose.userWork);
				runner.wakeSession(1, (AgentSession target) {
					// Model the user message committing when the driver accepts it.
					tasks[1].status = TaskStatus.active;
					persistence.setLifecycleStatus(1, TaskStatus.active, originalReport);
					tasks[1].turns.accept(claim);
					return resolve();
				}).then(() => runner.settleClaim(1, claim, SubmissionOutcome())).ignoreResult();
				drainNextTicks();
				agent.session.result(false, userReport);
				drainNextTicks();
				expectUserSessionOpen(agent.session);
			}

			if (followUp == FollowUpProbe.user)
			{
				runUserFollowUp(TaskStatus.completed);
				return;
			}
			void endUserFollowUp()
			{
				runUserFollowUp(TaskStatus.failed);
				auto session = agent.session;
				runner.requestTaskEnd(1);
				drainNextTicks();
				assert(checks == 1 && scans == 1 && retries == 0, "End must run the pre-yield checks");
				assert(!session.stdinClosed, "End must wait for the pending disk check");
				pendingScan.fulfill(diskEvaluation);
				drainNextTicks();
				assert(session.stdinClosed && session.endModes == [EndMode.finishTurn]);
				session.exit(0);
				drainNextTicks();
				assert(runner.sessionForTask(1) is null && tasks[1].status == TaskStatus.completed);
				assert(persistence.loadTasks()[0].resultText == userReport);
				assert(onYieldContinuations == 0 && continuations == 0);
			}
			if (followUp == FollowUpProbe.endAfterFailure)
			{
				endUserFollowUp();
				return;
			}

			if (unansweredFollowUp || followUp == FollowUpProbe.parentDuringUser
				|| followUp == FollowUpProbe.parentAfterEnd)
			{
				enum question = "What did you verify?";
				tasks[1].status = TaskStatus.completed;
				tasks[1].resultText = originalReport;
				persistence.setResultText(1, originalReport);
				string[] presented, reminders, batchSends;
				auto reminderAcceptance = new Promise!SubmissionOutcome;
				auto batchAcceptance = new Promise!SubmissionOutcome;
				if (unansweredFollowUp)
				{
					assert(persistence.createTask("local", fixture.linkedCheckout) == 3);
					tasks[3] = TaskData(3, "local", fixture.linkedCheckout);
					tasks[3].parentTid = 1;
					tasks[3].status = TaskStatus.active;
					persistence.addTaskDep(1, 3, 1, 0);
				}
				backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
					canReceiveAsk: (int tid) => true,
					getTask: (int tid) => withTestProcessQueue(tid in tasks),
					shuttingDown: () => false,
					afterWorkspacesSettled: lookup => resolve().then(lookup),
					tasksShareWorkspace: (int asker, int answerer) => true,
					persistInsertQuestion: &persistence.insertQuestion,
					persistRemindQuestion: &persistence.remindQuestion,
					persistAnswerQuestion: &persistence.answerQuestion,
					persistTaskDepResult: &persistence.setTaskDepResult,
					persistDeleteQuestion: &persistence.deleteQuestion,
					loadTaskDeps: &persistence.loadTaskDeps,
					loadQuestions: &persistence.loadQuestions,
					persistRemoveTaskBatch: &persistence.removeTaskBatch,
					outputPath: (const TaskData* td) => "",
					taskProducesCommitOutput: (string projectPath, string taskType) => false,
					onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
					transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to,
						TaskNotificationChange change) {
						assert(from.canFind(tasks[tid].status));
						tasks[tid].status = to;
					},
					broadcastFocusHint: (int asker, int answerer) {},
					broadcastTaskUpdate: (int tid) {},
					wakeSession: (int tid, TaskWakeWrite write) {
						assert(tid == 1);
						return runner.wakeSession(tid, write);
					},
					systemKeyword: () => "SYSTEM",
					readPromptFile: (string path, string projectPath, string[string] vars) =>
						vars[path == "prompts/sub_task_waiting_for_answer.md" ? "question" : "message"],
					buildKnownSystemMessageMeta: (KnownSystemMessageKind kind,
						string subject, string[string] vars, string bodyVar) => "{}",
					sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
						string meta, string nonce, void delegate(TaskData*) commit) {
						assert(tid == 1 && blocks.length == 1);
						if (nonce == "batch:1")
						{
							batchSends ~= blocks[0].text;
							return batchAcceptance.then((SubmissionOutcome outcome) =>
								receiveForTest(&tasks[tid], claim, outcome,
									runner.sessionForTask(tid) is target && !runner.sessionEnding(tid), commit));
						}
						tasks[tid].status = TaskStatus.active;
						presented ~= blocks[0].text;
						if (commit !is null) commit(&tasks[tid]);
						tasks[tid].turns.accept(claim);
						return resolve(SubmissionOutcome());
					},
					sendTaskMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
						const(ContentBlock)[] broadcastContent, string meta, string nonce, void delegate(TaskData*) commit) {
						assert(tid == 1 && blocks.length == 1);
						reminders ~= blocks[0].text;
						return reminderAcceptance.then((SubmissionOutcome outcome) =>
							receiveForTest(&tasks[tid], claim, outcome,
								runner.sessionForTask(tid) is target && !runner.sessionEnding(tid), commit));
					},
				));

				if (followUp == FollowUpProbe.parentDuringUser)
					runUserFollowUp(TaskStatus.completed);
				else if (followUp == FollowUpProbe.parentAfterEnd)
					endUserFollowUp();
				auto userSession = agent.session;
				backend.rebuildWaits();
				McpResult askResult;
				backend.handleAsk("2", new RecordingEnricher, question, 1, new ToolCallCancellation)
					.then((McpResult result) { askResult = result; }).ignoreResult();
				socketManager.loop();
				assert(presented.length == 1 && presented[0].canFind(question));
				assert(backend.hasPendingChildQuestion(1));
				assert(!backend.hasLiveBatchOwner(1) && !backend.hasBatchChild(1));
				assert(reminders.length == 0);

				if (followUp == FollowUpProbe.parentDuringUser || followUp == FollowUpProbe.parentAfterEnd)
				{
					enum answer = "I verified the generated report.";
					tasks[2].turns.observeTurn();
					auto questions = persistence.loadQuestions();
					assert(questions.length == 1);
					backend.handleAnswer("1", new RecordingEnricher, questions[0].qid, answer)
						.then((McpResult result) { assert(!result.isError); }).ignoreResult();
					drainNextTicks();
					assert(!askResult.isError && askResult.text.canFind(answer));
					if (followUp == FollowUpProbe.parentDuringUser)
					{
						assert(agent.session is userSession);
						userSession.result(false, "I answered the parent's question.");
						drainNextTicks();
						expectUserSessionOpen(userSession);
					}
					else
					{
						assert(agent.session !is userSession);
						agent.session.result(false, answer);
						drainNextTicks();
						assert(agent.session.stdinClosed && tasks[1].status == TaskStatus.completed);
						assert(persistence.loadTasks()[0].resultText == userReport);
					}
					return;
				}

				if (failedTurn)
				{
					import std.format : format;

					// This fixture only drives the answerer's session.
					tasks[2].turns.observeTurn();
					if (continuation)
						tasks[1].pendingContinuation = new PendingContinuation(
							PendingContinuation.Kind.switchMode, "next");
					agent.session.result(true);
					socketManager.loop();
					assert(tasks[1].turns.failed);
					auto afterFirstError = reminders.length;
					if (!agent.session.stdinClosed)
					{
						agent.session.result(true);
						socketManager.loop();
					}
					assert(reminders.length == 0,
						format!"Expected no answer reminders after error turns. After first: %s. Total: %s. Prompts: %s"(
							afterFirstError, reminders.length, reminders));
					assert(agent.session.stdinClosed);
					assert(backend.hasPendingChildQuestion(1) == continuation);
					return;
				}

				agent.session.result();
				socketManager.loop();
				assert(tasks[1].status == TaskStatus.active,
					"an unanswered follow-up must keep the reawakened subtask active");
				assert(reminders.length == 1 && reminders[0].canFind(question),
					"idle must send the existing answer reminder");
				assert(!agent.session.stdinClosed);
				if (repeatReminderTurn)
				{
					auto questions = persistence.loadQuestions();
					assert(questions.length == 1 && questions[0].reminded);
					// The asker receives the failure through its outstanding Ask.
					tasks[2].turns.observeTurn();
					reminderAcceptance.fulfill(SubmissionOutcome());
					drainNextTicks();
					agent.session.result(false, "I finished verifying the report.");
					socketManager.loop();
					assert(reminders.length == 1);
					assert(tasks[1].status == TaskStatus.completed && agent.session.stdinClosed);
					assert(persistence.loadTasks()[0].resultText == originalReport);
					assert(!backend.hasPendingChildQuestion(1) && persistence.loadQuestions().length == 0);
					assert(askResult.isError
						&& askResult.text.canFind("Session ended while waiting for Ask response"));
					return;
				}

				// The sibling finishes before the driver confirms the reminder send.
				tasks[3].status = TaskStatus.completed;
				tasks[3].resultText = "sibling batch result";
				assert(backend.recordChildTerminal(3));
				drainNextTicks();
				assert(batchSends.length == 0);

				reminderAcceptance.fulfill(SubmissionOutcome());
				drainNextTicks();
				assert(batchSends.length == 0);
				agent.session.result();
				drainNextTicks();
				assert(batchSends.length == 1 && batchSends[0].canFind("sibling batch result"));
				assert(reminders.length == 1, "the claimed batch must take priority over another reminder");
				assert(!tasks[1].processQueue.deadPending && !agent.session.stdinClosed);
				assert(persistence.loadTaskDeps().length == 1);

				auto cancelledBatch = batchAcceptance;
				batchAcceptance = new Promise!SubmissionOutcome;
				cancelledBatch.fulfill(SubmissionOutcome(new SessionSubmissionCancelled("batch send cancelled")));
				drainNextTicks();
				assert(batchSends.length == 2 && batchSends[1] == batchSends[0],
					"cancelling the claimed send must retry the same batch");
				assert(persistence.loadTaskDeps().length == 1);

				batchAcceptance.fulfill(SubmissionOutcome());
				drainNextTicks();
				assert(batchSends.length == 2 && persistence.loadTaskDeps().length == 0,
					"accepting the retried batch must retire it without resending");
				return;
			}

			mkdirRecurse(sharedTmp);
			write(buildPath(sharedTmp, "pre-launch"), "preexisting");
			runner.resumeTask(1).ignoreResult();
			drainNextTicks();
			auto usage = measureDiskUsage(DiskScanInput(fixture.linkedCheckout,
				launchSandbox.taskTmpHostPath(sharedTmp, 1), sharedTmpDir: sharedTmp,
				sharedBaseline: runner.sharedTmpBaseline(1)));
			assert(usage.sharedTemporaryBytes == 5);
			void startOverlappingSession(bool subtask)
			{
				assert(persistence.createTask("local", fixture.linkedCheckout) == 2);
				tasks[2] = TaskData(2, "local", fixture.linkedCheckout);
				tasks[2].taskType = "runner";
				tasks[2].agentName = "claude";
				tasks[2].status = TaskStatus.active;
				if (subtask)
				{
					tasks[2].parentTid = 1;
					tasks[2].relationType = "subtask";
				}
				auto parentSession = agent.session;
				runner.spawnTaskSession(2);
				agent.session = parentSession;
			}
			if (endProbe != HeldEndProbe.none)
			{
				auto task = &tasks[1];
				auto session = agent.session;
				enum prior = "done";
				enum note = "\n\nNote added after a pre-yield check: ";
				void expect(int expectedChecks, int expectedScans, YieldGate[] gates,
					uint bits, string report = prior)
				{
					assert(checks == expectedChecks);
					assert(scans == expectedScans);
					assert(retries == gates.length && retryGates == gates);
					int expectedDiskRetries;
					foreach (gate; gates)
						expectedDiskRetries += gate == YieldGate.diskCleanup;
					assert(diskRetries == expectedDiskRetries);
					assert(task.naggedYieldGates.bits == bits);
					assert(persistence.loadTasks()[0].naggedYieldGates.bits == bits);
					assert(task.resultText == report, task.resultText);
				}
				void held()
				{
					assert(task.turns.endRequested);
					assert(!task.processQueue.deadPending && !session.stdinClosed);
					assert(1 !in runner.pendingDiskExits_);
				}
				void closed(EndMode mode = EndMode.finishTurn, bool userEnd = true)
				{
					assert(task.processQueue.deadPending);
					auto intent = task.processQueue.deadIntentFor(task.sessionIncarnation);
					assert(intent.mode == mode && intent.userEnd == userEnd);
					drainNextTicks();
					assert(session.endModes == [mode] && session.stdinClosed);
					assert(1 !in runner.pendingDiskExits_);
				}
				void acceptGate()
				{
					task.turns.accept(gateClaim);
					runner.settleClaim(1, gateClaim, SubmissionOutcome());
				}
				void gateResult(string report)
				{
					acceptGate();
					session.result(false, report);
					drainNextTicks();
				}
				void acceptUser(TurnClaim claim)
				{
					// Model the accepted-user mutation performed by App.sendTaskMessage.
					task.naggedYieldGates = typeof(task.naggedYieldGates).init;
					persistence.setYieldGatesNagged(1, task.naggedYieldGates);
					task.turns.accept(claim);
					runner.settleClaim(1, claim, SubmissionOutcome());
				}

				if (endProbe == HeldEndProbe.failedOwnTurn)
				{
					enum failure = "settled failure";
					task.status = TaskStatus.failed;
					task.resultText = failure;
					persistence.setLifecycleStatus(1, TaskStatus.failed, failure);
					session.outputCallback(TranslatedEvent(`{"type":"turn/working"}`, null));
					assert(task.turns.turnOpen && !task.processQueue.deadPending && !session.stdinClosed);
					session.result(false, "late");
					assert(task.turns.quiescent && task.hadTurnResult && completedLiveTurns == 0);
					closed(EndMode.finishTurn, false);
					session.exit(0);
					drainNextTicks();
					assert(runner.sessionForTask(1) is null);
					assert(task.status == TaskStatus.failed && task.resultText == failure);
					auto row = persistence.loadTasks()[0];
					assert(row.status == "failed" && row.resultText == failure);
					return;
				}

				if (consumerWaiting)
					task.turns.observeTurn();
				else
					session.result(failedTurn);
				if (endProbe == HeldEndProbe.undoBlocks || endProbe == HeldEndProbe.undoUnverified)
					task.beginConfirmedNativeUndo();
				if (endProbe == HeldEndProbe.undoUnverified)
					task.markNativeUndoUnverified();
				diskSetupFailureArmed = endProbe == HeldEndProbe.scanSetupThrows;
				shuttingDown = endProbe == HeldEndProbe.shutdownBefore;
				runner.requestTaskEnd(1);

				final switch (endProbe)
				{
				case HeldEndProbe.none:
				case HeldEndProbe.failedOwnTurn:
					assert(0);
				case HeldEndProbe.undoBlocks:
				case HeldEndProbe.undoUnverified:
					expect(0, 0, [], 0);
					assert(task.status != TaskStatus.failed && diagnostics.length == 0);
					closed();
					break;
				case HeldEndProbe.branchProbeThrows:
					assert(task.status == TaskStatus.failed && task.error.canFind("rev-parse"));
					assert(diagnostics == ["Pre-yield check failed"]);
					assert(scans == 0 && retries == 0 && 1 !in runner.endScans_);
					closed();
					break;
				case HeldEndProbe.scanSetupThrows:
					expect(1, 0, [], 0, diskSetupError);
					assert(task.status == TaskStatus.failed && task.error == diskSetupError);
					assert(diagnostics == ["Disk usage evaluation failed"]);
					assert(1 !in runner.endScans_);
					closed();
					break;
				case HeldEndProbe.sharedTmpOverlap:
					held();
					assert(1 in runner.endScans_);
					auto path = task.launch.sandbox.sharedTmpPath;
					auto endRun = runner.sharedTmpRuns_.trackedRunForTest(path, 1);
					assert(endRun !is null);
					startOverlappingSession(false);
					scope (exit) runner.cleanupTaskLaunch(&tasks[2]);
					assert(runner.sharedTmpRuns_.trackedRunForTest(path, 2) !is null);
					diskEvaluation.usage.sharedTemporaryBytes = 10_485_760;
					pendingScan.fulfill(diskEvaluation);
					drainNextTicks();
					expect(1, 1, [YieldGate.diskCleanup], 2);
					assert(1 !in runner.endScans_);
					assert(runner.sharedTmpRuns_.trackedRunForTest(path, 1) is endRun);
					break;
				case HeldEndProbe.clean:
					held();
					drainNextTicks();
					expect(1, 1, [], 0);
					closed();
					break;
				case HeldEndProbe.branch:
					held();
					expect(1, 0, [YieldGate.worktreeBranch], 4);
					gateResult("branch restored");
					expect(2, 1, [YieldGate.worktreeBranch], 4, prior ~ note ~ "branch restored");
					closed();
					break;
				case HeldEndProbe.outputsThenDisk:
					held();
					expect(1, 0, [YieldGate.outputs], 1);
					gateResult("report saved");
					held();
					expect(1, 1, [YieldGate.outputs, YieldGate.diskCleanup], 3,
						prior ~ note ~ "report saved");
					gateResult("disk cleaned");
					expect(1, 1, [YieldGate.outputs, YieldGate.diskCleanup], 3,
						prior ~ note ~ "report saved" ~ note ~ "disk cleaned");
					closed();
					break;
				case HeldEndProbe.disk:
					drainNextTicks();
					held();
					expect(1, 1, [YieldGate.diskCleanup], 2);
					gateResult("disk cleaned");
					expect(2, 1, [YieldGate.diskCleanup], 2, prior ~ note ~ "disk cleaned");
					closed();
					break;
				case HeldEndProbe.endNowScan:
					held();
					expect(1, 1, [], 0);
					runner.requestTaskEnd(1);
					assert(1 in runner.endScans_);
					closed();
					pendingScan.fulfill(diskEvaluation);
					drainNextTicks();
					expect(1, 1, [], 0);
					closed();
					assert(diagnostics.length == 0);
					session.exit(0);
					drainNextTicks();
					assert(1 !in runner.endScans_);
					assert(runner.sessionForTask(1) is null && task.turns.owed.isNull);
					task.status = TaskStatus.active;
					pendingScan = new Promise!DiskEvaluation;
					runner.resumeTask(1).ignoreResult();
					drainNextTicks();
					assert(agent.session !is session);
					session = agent.session;
					runner.requestTaskEnd(1);
					held();
					assert(scans == 2);
					pendingScan.fulfill(DiskEvaluation.init);
					drainNextTicks();
					assert(diagnostics.length == 0 && retries == 0);
					closed();
					break;
				case HeldEndProbe.endNowPending:
					held();
					runner.requestTaskEnd(1);
					runner.settleClaim(1, gateClaim,
						SubmissionOutcome(new SessionSubmissionCancelled("session ending")));
					closed();
					expect(1, 0, [YieldGate.worktreeBranch], 4);
					assert(diagnostics.length == 0 && task.status != TaskStatus.failed);
					break;
				case HeldEndProbe.endNowAccepted:
					held();
					acceptGate();
					runner.requestTaskEnd(1);
					closed();
					session.result(false, "branch restored");
					expect(1, 0, [YieldGate.worktreeBranch], 4, prior ~ note ~ "branch restored");
					closed();
					break;
				case HeldEndProbe.userDuringScan:
					held();
					acceptUser(runner.claimTurn(1, TurnPurpose.mainWork));
					session.outputCallback(TranslatedEvent(`{"type":"turn/working"}`, null));
					pendingScan.fulfill(diskEvaluation);
					drainNextTicks();
					held();
					expect(1, 1, [], 0);
					pendingScan = new Promise!DiskEvaluation;
					session.result(false, "follow-up");
					held();
					expect(2, 2, [], 0, "follow-up");
					pendingScan.fulfill(DiskEvaluation.init);
					drainNextTicks();
					expect(2, 2, [], 0, "follow-up");
					closed();
					break;
				case HeldEndProbe.userDuringGate:
					expect(1, 0, [YieldGate.worktreeBranch], 4);
					acceptGate();
					auto userClaim = runner.claimTurn(1, TurnPurpose.mainWork);
					session.result(false, "first gate");
					held();
					expect(1, 0, [YieldGate.worktreeBranch], 4, prior ~ note ~ "first gate");
					acceptUser(userClaim);
					session.result(false, "follow-up");
					held();
					expect(2, 0, [YieldGate.worktreeBranch, YieldGate.worktreeBranch], 4, "follow-up");
					gateResult("second gate");
					expect(3, 1, [YieldGate.worktreeBranch, YieldGate.worktreeBranch], 4,
						"follow-up" ~ note ~ "second gate");
					closed();
					break;
				case HeldEndProbe.noReset:
				case HeldEndProbe.reset:
					gateResult("branch restored");
					expect(2, 1, [YieldGate.worktreeBranch], 4, prior ~ note ~ "branch restored");
					closed();
					session.exit(0);
					drainNextTicks();
					assert(persistence.loadTasks()[0].naggedYieldGates.bits == 4);
					task.status = TaskStatus.active;
					runner.resumeTask(1).ignoreResult();
					drainNextTicks();
					assert(agent.session !is session);
					session = agent.session;
					if (endProbe == HeldEndProbe.reset)
					{
						acceptUser(runner.claimTurn(1, TurnPurpose.mainWork));
						assert(persistence.loadTasks()[0].naggedYieldGates.bits == 0);
					}
					session.result();
					runner.requestTaskEnd(1);
					if (endProbe == HeldEndProbe.reset)
					{
						held();
						expect(3, 1, [YieldGate.worktreeBranch, YieldGate.worktreeBranch], 4);
						gateResult("branch restored again");
						expect(4, 2, [YieldGate.worktreeBranch, YieldGate.worktreeBranch], 4,
							prior ~ note ~ "branch restored again");
					}
					else
					{
						drainNextTicks();
						expect(3, 2, [YieldGate.worktreeBranch], 4);
					}
					closed();
					break;
				case HeldEndProbe.shutdownBefore:
				case HeldEndProbe.failedTurn:
					expect(0, 0, [], 0);
					closed();
					break;
				case HeldEndProbe.shutdownScan:
					held();
					shuttingDown = true;
					pendingScan.fulfill(diskEvaluation);
					drainNextTicks();
					held();
					expect(1, 1, [], 0);
					assert(1 in runner.endScans_);
					runner.requestDead(1, null, EndMode.cancelTurn).ignoreResult();
					closed(EndMode.cancelTurn, false);
					break;
				case HeldEndProbe.scanFailure:
					held();
					pendingScan.reject(new Exception("simulated disk scan failure"));
					drainNextTicks();
					expect(1, 1, [], 0, "simulated disk scan failure");
					assert(task.status == TaskStatus.failed);
					assert(diagnostics == ["Disk usage evaluation failed"]);
					closed();
					break;
				case HeldEndProbe.consumer:
					held();
					session.result();
					expect(0, 0, [], 0);
					closed();
					session.exit(0);
					drainNextTicks();
					expect(1, 1, [], 0);
					assert(deliveries == 1 && failedDeliveries == 0);
					break;
				}
				return;
			}

			if (heldEventAtIdle)
			{
				enum answer = "I verified the report format.";
				persistence.addTaskDep(2, 1, 1, 0);
				auto qid = persistence.insertQuestion(1, 2, "What did you verify?");
				persistence.answerQuestion(qid, answer);

				int wakeRequests;
				string[] preparedAnswers;
				backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
					canReceiveAsk: (int tid) => true,
					getTask: (int tid) => withTestProcessQueue(tid in tasks),
					shuttingDown: () => false,
					persistTaskDepResult: &persistence.setTaskDepResult,
					loadTaskDeps: &persistence.loadTaskDeps,
					loadQuestions: &persistence.loadQuestions,
					persistRemoveTaskBatch: &persistence.removeTaskBatch,
					persistDeleteQuestion: &persistence.deleteQuestion,
					broadcastTaskUpdate: (int tid) {},
					wakeSession: (int tid, TaskWakeWrite write) {
						assert(tid == 1);
						wakeRequests++;
						return runner.wakeSession(tid, write);
					},
					systemKeyword: () => "SYSTEM",
					buildKnownSystemMessageMeta: (KnownSystemMessageKind kind,
						string subject, string[string] vars, string bodyVar) => "{}",
					sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
						string meta, string nonce, void delegate(TaskData*) commit) {
						assert(tid == 1 && blocks.length == 1);
						assert(nonce == "answer:" ~ qid.to!string);
						preparedAnswers ~= blocks[0].text;
						if (commit !is null) commit(&tasks[tid]);
						tasks[tid].turns.accept(claim);
						return resolve(SubmissionOutcome());
					},
					onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
				));
				runner.resumeTask(1).ignoreResult();
				drainNextTicks();
				tasks[1].turns.observeTurn();
				backend.rebuildWaits();
				assert(backend.hasLiveBatchOwner(1) && backend.hasBatchChild(1));
				assert(backend.hasOutstandingWork(1));
				backend.pumpRestoredMailboxes();
				socketManager.loop();
				assert(wakeRequests == 0 && preparedAnswers.length == 0);
				assert(persistence.loadQuestions().length == 1);

				auto session = agent.session;
				session.result();
				assert(wakeRequests == 1, "idle must wake the session for the held answer");
				assert(!session.stdinClosed, "idle must leave the session open for delivery");
				socketManager.loop();
				assert(preparedAnswers.length == 1 && preparedAnswers[0].canFind(answer),
					"idle must deliver the held answer");
				assert(persistence.loadQuestions().length == 0);
				assert(backend.hasLiveBatchOwner(1) && backend.hasBatchChild(1));
				assert(checks == 0 && retries == 0 && scans == 0);
				assert(deliveries == 0 && failedDeliveries == 0);
				assert(tasks[1].status == TaskStatus.active);

				assert(!backend.hasOutstandingWork(1));
				session.result();
				assert(tasks[1].processQueue.deadPending && !session.stdinClosed);
				drainNextTicks();
				assert(session.endModes == [EndMode.finishTurn],
					"idle with an empty mailbox must initiate a clean exit");
				assert(checks == 0 && retries == 0 && scans == 0);
				assert(deliveries == 0 && failedDeliveries == 0);

				session.exit(0);
				socketManager.loop();
				assert(checks == 1 && retries == 1 && scans == 0 && diskRetries == 0);
				assert(tasks[1].naggedYieldGates.contains(YieldGate.outputs));
				assert(deliveries == 0 && failedDeliveries == 0);
				return;
			}
			if (overlappingSubtask)
			{
				diskEvaluation.usage.sharedTemporaryBytes = 10_485_760;
				if (!deferredScan)
					startOverlappingSession(true);
			}
			scope (exit) if (overlappingSubtask && 2 in tasks)
				runner.cleanupTaskLaunch(&tasks[2]);
			if (continuation)
				tasks[1].pendingContinuation = new PendingContinuation;
			if (consumerWaiting)
				agent.session.result(failedTurn);
			assert(deliveries == 0);
			if (userEnd)
			{
				tasks[1].status = statusAtEnd;
				runner.endTask(1);
			}
			else if (!consumerWaiting)
				runner.requestDead(1).ignoreResult();
			if (failDiskSetup)
			{
				exitingSharedTmpPath = tasks[1].launch.sandbox.sharedTmpPath;
				diskSetupFailureArmed = true;
			}
			if (retryFails)
			{
				bool failureObserved;
				try
					agent.session.exit(exitCode);
				catch (Exception e)
					failureObserved = e.msg == "simulated retry submission failure";
				assert(failureObserved);
			}
			else
				agent.session.exit(exitCode);
			if (failBranchProbe)
			{
				drainNextTicks();
				assert(tasks[1].status == TaskStatus.failed && tasks[1].error.canFind("rev-parse"));
				assert(diagnostics == ["Pre-yield check failed"]);
				assert(1 !in runner.pendingDiskExits_);
				assert(scans == 0 && retries == 0 && deliveries == 0 && failedDeliveries == 1);
				return;
			}
			if (failDiskSetup)
			{
				drainNextTicks();
				assert(exitedRun !is null);
				assert(runner.sharedTmpRuns_.trackedRunForTest(exitingSharedTmpPath, 1) is null);
				assert(scans == 0 && retries == 0 && diskRetries == 0);
				assert((1 in runner.pendingDiskExits_) is null && !runner.taskCanKill(1));
				assert(diagnostics == ["Disk usage evaluation failed"] && tasks[1].error == diskSetupError);
				assert(tasks[1].status == TaskStatus.failed);
				assert(failedDeliveries == 1 && deliveries == 0);

				// A later unrelated run would change attribution if the exited run were still tracked.
				auto unrelatedRun = runner.sharedTmpRuns_.start(exitingSharedTmpPath, 2, (int tid) => 0);
				scope (exit) runner.sharedTmpRuns_.finish(unrelatedRun);
				assert(runner.sharedTmpRuns_.finish(exitedRun) == SharedTmpExclusivity.alone);
				return;
			}
			if (branchOff)
			{
				auto expectedRetries = outputsPresent
					? [YieldGate.worktreeBranch] : [YieldGate.outputs, YieldGate.worktreeBranch];
				foreach (i; 0 .. expectedRetries.length)
				{
					assert(retryGates == expectedRetries[0 .. i + 1]);
					assert(scans == 0 && deliveries == 0);
					tasks[1].naggedYieldGates = Persistence(buildPath(fixture.root,
						"yield-gates.db"), Durability.fast).loadTasks()[0].naggedYieldGates;
					runner.resumeTask(1).ignoreResult();
					drainNextTicks();
					agent.session.result();
					agent.session.exit(0);
					socketManager.loop();
				}
				assert(retryGates == expectedRetries);
				assert(scans == 1 && deliveries == 1 && failedDeliveries == 0);
				assert(tasks[1].status == TaskStatus.completed);
				return;
			}
			if (deferredScan && scans > 0)
			{
				assert(deliveries == 0 && diskRetries == 0);
				if (overlappingSubtask)
					startOverlappingSession(true);
				assert(diskEvaluation.usage.totalBytes >= 10_485_760
					|| staleMode.length == 0);
				if (staleMode == "relaunch")
				{
					runner.resumeTask(1).ignoreResult();
					drainNextTicks();
				}
				else if (staleMode == "archive")
				{
					assert(runner.taskCanKill(1));
					runner.settlePendingExit(1);
					tasks[1].archived = true;
				}
				else if (staleMode == "removal")
				{
					runner.discardPendingExit(1);
					tasks.remove(1);
				}
				else if (staleMode == "stop" || staleMode == "stop-reject")
				{
					assert(runner.taskCanKill(1));
					runner.killTask(1);
					assert(!runner.taskCanKill(1));
				}
				else if (staleMode == "generation" || staleMode == "generation-reject")
				{
					import cydo.domain.tasks.model : Watermark;
					tasks[1].history.reset(Watermark.none());
				}
				else if (staleMode == "consumer")
					consumerWaiting = false;
				else if (staleMode == "goal-alive")
					runner.resumeTask(1).ignoreResult();
				auto beforeStatus = staleMode == "removal"
					? TaskStatus.active : tasks[1].status;
				if (staleMode == "stop" || staleMode == "stop-reject"
					|| staleMode == "archive")
				{
					assert(deliveries == 1 && retries == 0 && diskRetries == 0);
					assert(tasks[1].status == TaskStatus.completed);
				}
				if (rejectScan)
					pendingScan.reject(new Exception("simulated disk scan failure"));
				else
					pendingScan.fulfill(diskEvaluation);
				if (staleMode == "stop" || staleMode == "stop-reject"
					|| staleMode == "archive")
				{
					import ae.net.asockets : socketManager;
					socketManager.loop();
					assert(deliveries == 1 && retries == 0 && diskRetries == 0);
					assert(failedDeliveries == 0 && tasks[1].status == TaskStatus.completed);
					return;
				}
				if (staleMode.length)
				{
					import ae.net.asockets : socketManager;
					socketManager.loop();
					assert(deliveries == 0 && retries == 0 && failedDeliveries == 0);
					if (staleMode != "removal")
						assert(tasks[1].status == beforeStatus);
					if (staleMode == "generation" || staleMode == "generation-reject"
						|| staleMode == "consumer")
					{
						assert(!runner.taskCanKill(1));
						runner.killTask(1);
						assert(deliveries == 0 && retries == 0 && failedDeliveries == 0);
						assert(tasks[1].status == beforeStatus);
					}
					if (staleMode == "goal-alive")
						assert(runner.taskCanKill(1));
					if (staleMode == "relaunch")
					{
						agent.session.result();
						agent.session.exit(0);
						socketManager.loop();
						assert(deliveries == 1 && retries == 0
							&& tasks[1].status == TaskStatus.completed);
					}
					return;
				}
				if (rejectScan)
				{
					import ae.net.asockets : socketManager;
					socketManager.loop();
					assert(tasks[1].status == TaskStatus.failed);
					assert(tasks[1].resultText == "done\n\nNote added after a pre-yield check: simulated disk scan failure");
					assert(failedDeliveries == 1 && deliveries == 0 && retries == 0);
					return;
				}
				if (diskRetryFails)
				{
					import std.exception : collectException;
					assert(collectException(drainNextTicks()) is diskRetryError);
					assert(tasks[1].status == TaskStatus.active);
					assert(tasks[1].naggedYieldGates.bits == 2);
					assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
						.loadTasks()[0].naggedYieldGates.bits == 2);
					assert(failedDeliveries == 0 && retries == 1 && deliveries == 0);
					return;
				}
			}
			if (consumerWaiting && outputsPresent && !failedTurn && exitCode == 0
				&& !continuation && !onYield)
			{
				import ae.net.asockets : socketManager;
				socketManager.loop();
			}
			bool eligible = consumerWaiting && !failedTurn && exitCode == 0
				&& !continuation && !onYield;
			bool outputsFire = eligible && !outputsPresent && !bothNagged;
			bool diskRuns = eligible && !outputsFire && !bothNagged;
			bool diskFires = diskRuns && highDisk;
			assert(scans == (diskRuns ? 1 : 0));
			assert(retries == (outputsFire || diskFires ? 1 : 0));
			assert(tasks[1].naggedYieldGates.contains(YieldGate.outputs)
				== (bothNagged || outputsFire));
			assert(tasks[1].naggedYieldGates.contains(YieldGate.diskCleanup)
				== (bothNagged || diskFires));
			auto storedBits = Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
				.loadTasks()[0].naggedYieldGates.bits;
			assert(storedBits == (bothNagged ? 3 : outputsFire ? 1 : diskFires ? 2 : 0),
				caseName ~ " stored bits " ~ to!string(storedBits));
			bool dispatch = !userEnd || exitCode == 0;
			assert(continuations == (continuation && dispatch ? 1 : 0));
			assert(onYieldContinuations == (onYield && dispatch ? 1 : 0));
			if (userEnd)
				assert(keptQuestions == (dispatch && (continuation || onYield)));
			if (userEnd && statusAtEnd == TaskStatus.completed)
				assert(tasks[1].status == TaskStatus.completed && deliveries == 0);
			else if (exitCode != 0 || failedTurn)
				assert(tasks[1].status == TaskStatus.failed && deliveries == 0);
			else if (continuation || onYield)
				assert(tasks[1].status == TaskStatus.active && deliveries == 0);
			else if (!consumerWaiting)
				assert(tasks[1].status == TaskStatus.completed && deliveries == 0);
			else if (diskFires)
				assert(tasks[1].status == TaskStatus.active && deliveries == 0);
			else if (bothNagged)
				assert(tasks[1].status == TaskStatus.completed && deliveries == 1
					&& scans == 0);
			if (laterHigh || laterMissing)
			{
				import ae.net.asockets : socketManager;
				assert(tasks[1].naggedYieldGates.bits == 0 && deliveries == 1);
				if (laterHigh)
				{
					foreach (attempt; 0 .. 2)
					{
						tasks[1].status = TaskStatus.active;
						runner.resumeTask(1).ignoreResult();
						drainNextTicks();
						agent.session.result();
						agent.session.exit(0);
						socketManager.loop();
						assert(tasks[1].naggedYieldGates.bits == 0);
						assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
							.loadTasks()[0].naggedYieldGates.bits == 0);
					}
					diskEvaluation.usage.totalBytes = 10_485_760;
				}
				else
					outputsPresent = false;
				tasks[1].status = TaskStatus.active;
				runner.resumeTask(1).ignoreResult();
				drainNextTicks();
				agent.session.result();
				agent.session.exit(0);
				socketManager.loop();
				assert(retries == 1);
				assert(tasks[1].naggedYieldGates.bits == (laterHigh ? 2 : 1));
				assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
					.loadTasks()[0].naggedYieldGates.bits == (laterHigh ? 2 : 1));
				return;
			}
			if (secondExit)
			{
				tasks[1].naggedYieldGates = Persistence(buildPath(fixture.root,
					"yield-gates.db"), Durability.fast).loadTasks()[0].naggedYieldGates;
				if (diskFirstThenMissing)
				{
					assert(tasks[1].naggedYieldGates.contains(YieldGate.diskCleanup));
					assert(!tasks[1].naggedYieldGates.contains(YieldGate.outputs));
					outputsPresent = false;
				}
				else
				{
					assert(!shouldRetryYieldGate(tasks[1].naggedYieldGates,
						YieldGateFinding(YieldGate.outputs, "missing report")));
					assert(shouldRetryYieldGate(tasks[1].naggedYieldGates,
						YieldGateFinding(YieldGate.diskCleanup, "disk")));
					assert(!tasks[1].naggedYieldGates.contains(YieldGate.diskCleanup));
				}
				runner.resumeTask(1).ignoreResult();
				drainNextTicks();
				agent.session.result();
				assert(deliveries == 0);
				agent.session.exit(0);
				import ae.net.asockets : socketManager;
				socketManager.loop();
				assert(retries == (highDisk ? 2 : 1));
				assert(deliveries == (highDisk ? 0 : 1));
				if (diskFirstThenMissing)
				{
					assert(scans == 1);
					assert(tasks[1].naggedYieldGates.bits == 3);
				}
			}
			if (!consumerWaiting)
				assert(checks == 0);
		});
}

@("Held End E1 passes the End gates")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "clean", true, false, false, 0,
		false, false, false, endProbe: HeldEndProbe.clean);
}

@("Held End E2 retries a worktree gate before closing")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "branch", true, false, false, 0,
		false, false, false, branchOff: true, endProbe: HeldEndProbe.branch);
}

@("Held End E2 retries outputs before the disk gate")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "outputsThenDisk", false, false, false, 0,
		false, false, false, highDisk: true, endProbe: HeldEndProbe.outputsThenDisk);
}

@("Held End E3 retries disk cleanup only once")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "disk", true, false, false, 0,
		false, false, false, highDisk: true, endProbe: HeldEndProbe.disk);
}

@("End now during a scan closes once")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "endNowScan", true, false, false, 0,
		false, false, false, deferredScan: true, endProbe: HeldEndProbe.endNowScan);
}

@("Held End E4 ignores a high disk scan after End now")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "endNowScan-high", true, false, false, 0,
		false, false, false, deferredScan: true, highDisk: true, endProbe: HeldEndProbe.endNowScan);
}

@("Held End E5 cancels the pending gate claim on End now")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "endNowPending", true, false, false, 0,
		false, false, false, branchOff: true, endProbe: HeldEndProbe.endNowPending);
}

@("Held End E5 retains an accepted gate result after End now")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "endNowAccepted", true, false, false, 0,
		false, false, false, branchOff: true, endProbe: HeldEndProbe.endNowAccepted);
}

@("Held End E6 ignores a disk scan overtaken by a user turn")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "userDuringScan", true, false, false, 0,
		false, false, false, deferredScan: true, highDisk: true, endProbe: HeldEndProbe.userDuringScan);
}

@("Held End E7 retries the gate after an accepted user turn")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "userDuringGate", true, false, false, 0,
		false, false, false, branchOff: true, endProbe: HeldEndProbe.userDuringGate);
}

@("Held End E8 keeps a prior nag on reopening")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "noReset", true, false, false, 0,
		false, false, false, branchOff: true, endProbe: HeldEndProbe.noReset);
}

@("Held End E8 allows another nag after a user message")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "reset", true, false, false, 0,
		false, false, false, branchOff: true, endProbe: HeldEndProbe.reset);
}

@("Held End E9 skips End gates during shutdown")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "shutdownBefore", true, false, false, 0,
		false, false, false, highDisk: true, endProbe: HeldEndProbe.shutdownBefore);
}

@("Held End E9 discards a pending scan during shutdown")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "shutdownScan", true, false, false, 0,
		false, false, false, deferredScan: true, highDisk: true, endProbe: HeldEndProbe.shutdownScan);
}

@("Held End E10 skips End gates after a failed turn")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "failedTurn", true, false, true, 0,
		false, false, false, branchOff: true, endProbe: HeldEndProbe.failedTurn);
}

@("Held End E11 fails and closes after a rejected scan")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "scanFailure", true, false, false, 0,
		false, false, false, deferredScan: true, rejectScan: true, endProbe: HeldEndProbe.scanFailure);
}

@("Held End E12 checks a consumer-waiting child only after exit")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "consumer", true, true, false, 0,
		false, false, false, endProbe: HeldEndProbe.consumer);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertYieldGateRunnerCase(gitEnv, "branch-off", true, true, false, 0,
		false, false, false, branchOff: true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertYieldGateRunnerCase(gitEnv, "outputs-then-branch", false, true, false, 0,
		false, false, false, branchOff: true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertYieldGateRunnerCase(gitEnv, "held-event-at-idle", false, false, false, 0,
		false, false, false, false, false, false, null, false, false, false,
		false, false, false, true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertYieldGateRunnerCase(gitEnv, "unanswered-follow-up", false, false, false, 0,
		false, false, false, false, false, false, null, false, false, false,
		false, false, false, false, true);
}

@("A completed subtask stays open after a user follow-up")
unittest
{
	auto gitEnv = testGitEnvironment();
	foreach (onYield; [false, true])
		assertYieldGateRunnerCase(gitEnv, "user-follow-up", true, false, false, 0,
			false, onYield, false, followUp: FollowUpProbe.user);
}

@("A parent Ask leaves a user-reopened subtask session open")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "parent-ask-during-user-session", true, false, false, 0,
		false, true, false, followUp: FollowUpProbe.parentDuringUser);
}

@("End checks and completes a user-reopened failed subtask")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "end-user-follow-up", true, false, false, 0,
		false, true, false, deferredScan: true, followUp: FollowUpProbe.endAfterFailure);
}

@("After the user's End, a parent follow-up Ask closes the child again")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "parent-ask-after-end", true, false, false, 0,
		false, false, false, deferredScan: true, followUp: FollowUpProbe.parentAfterEnd);
}

@("successful reminder turn does not remind a settled subtask again for the same question")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "repeated-answer-reminder", false, false, false, 0,
		false, false, false, unansweredFollowUp: true, repeatReminderTurn: true);
}

@("translated error turns do not send answer reminders to a settled subtask")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "unanswered-follow-up-error", false, false, true, 0,
		false, false, false, false, false, false, null, false, false, false,
		false, false, false, false, true);
}

@("translated error turns preserve an owed question during an accepted continuation")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "unanswered-follow-up-switch-mode", false, false, true, 0,
		true, false, false, false, false, false, null, false, false, false,
		false, false, false, false, true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	assertYieldGateRunnerCase(gitEnv, "missing", false, true, false, 0, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "retry-fails", false, true, false, 0, false, false, true, true);
	assertYieldGateRunnerCase(gitEnv, "present", true, true, false, 0, false, false, false);
	assertYieldGateRunnerCase(gitEnv, "nonzero", false, true, false, 1, false, false, false);
	assertYieldGateRunnerCase(gitEnv, "failed-turn", false, true, true, 0, false, false, false);
	assertYieldGateRunnerCase(gitEnv, "no-consumer", false, false, false, 0, false, false, false);
	assertYieldGateRunnerCase(gitEnv, "continuation", false, true, false, 0, true, false, false);
	assertYieldGateRunnerCase(gitEnv, "on-yield", false, true, false, 0, false, true, false);
}

@("End dispatches a successor only on a zero exit")
unittest
{
	auto gitEnv = testGitEnvironment();
	import std.conv : to;

	foreach (exitCode; [0, 1])
	{
		auto name = "end-" ~ to!string(exitCode);
		assertYieldGateRunnerCase(gitEnv, name, true, false, false, exitCode,
			false, false, false, userEnd: true);
		assertYieldGateRunnerCase(gitEnv, name ~ "-continuation", true, false, false, exitCode,
			true, false, false, userEnd: true);
		assertYieldGateRunnerCase(gitEnv, name ~ "-on-yield", true, false, false, exitCode,
			false, true, false, userEnd: true);
	}
	assertYieldGateRunnerCase(gitEnv, "end-completed", true, false, false, 1,
		false, false, false, userEnd: true, statusAtEnd: TaskStatus.completed);
}

@("disk cleanup prompt uses the task-visible temporary directory")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "disk-path-isolated", true, true, false, 0,
		false, false, false, highDisk: true, isolateFilesystem: true);
	assertYieldGateRunnerCase(gitEnv, "disk-path-host", true, true, false, 0,
		false, false, false, highDisk: true);
}

@("disk cleanup receives the session's shared temporary attribution")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "disk-overlapping-subtask", true, true, false, 0,
		false, false, false, highDisk: true, overlappingSubtask: true);
}

@("disk cleanup counts a subtask started after session exit during a pending scan")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "disk-deferred-overlapping-subtask", true, true, false, 0,
		false, false, false, highDisk: true, deferredScan: true, overlappingSubtask: true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	// The awaiting parent stays unresolved until the disk promise settles.
	assertYieldGateRunnerCase(gitEnv, "disk-deferred-pass", true, true, false, 0,
		false, false, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "disk-deferred-retry", true, true, false, 0,
		false, false, false, false, true, true);
	// Outputs preempt scanning, then disk remains eligible at the next exit.
	assertYieldGateRunnerCase(gitEnv, "outputs-then-disk", false, true, false, 0,
		false, false, true, false, true);
	assertYieldGateRunnerCase(gitEnv, "no-consumer-high-disk", true, false, false, 0,
		false, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "failed-turn-high-disk", true, true, true, 0,
		false, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "nonzero-high-disk", true, true, false, 1,
		false, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "continuation-high-disk", true, true, false, 0,
		true, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "on-yield-high-disk", true, true, false, 0,
		false, true, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "both-gates-nagged", false, true, false, 0,
		false, false, false, false, true, false, null, false, true);
	assertYieldGateRunnerCase(gitEnv, "disk-then-missing-output", true, true, false, 0,
		false, false, true, false, true, false, null, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "later-disk-growth", true, true, false, 0,
		false, false, false, false, false, false, null, false, false, false, true);
	assertYieldGateRunnerCase(gitEnv, "later-output-loss", true, true, false, 0,
		false, false, false, false, false, false, null, false, false, false, false, true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	foreach (mode; ["relaunch", "archive", "removal", "stop", "generation", "consumer", "goal-alive"])
		assertYieldGateRunnerCase(gitEnv, "disk-stale-" ~ mode, true, true, false, 0,
			false, false, false, false, true, true, mode);
	assertYieldGateRunnerCase(gitEnv, "disk-stale-generation-rejection", true, true, false, 0,
		false, false, false, false, true, true, "generation-reject", true);
	assertYieldGateRunnerCase(gitEnv, "disk-stop-rejected-late-scan", true, true, false, 0,
		false, false, false, false, true, true, "stop-reject", true);
	assertYieldGateRunnerCase(gitEnv, "disk-scan-rejection", true, true, false, 0,
		false, false, false, false, false, true, null, true);
	assertYieldGateRunnerCase(gitEnv, "disk-retry-submission-failure", true, true, false, 0,
		false, false, false, false, true, true, null, false,
		false, false, false, false, true);
}

@("a clean child exit fails and releases its shared temporary run when scan setup throws")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "disk-setup-failure", true, true, false, 0,
		false, false, false, failDiskSetup: true);
}

unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.workflow.tasks.subtask_delivery : SubtaskResultDelivery, SubtaskResultDeliveryHost;

	TaskData task = TaskData(1, "local", "/tmp");
	task.status = TaskStatus.active;
	int nudges;
	void delegate() nudgeTick;
	SubtaskResultDelivery delivery;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => &task,
		shuttingDown: () => false,
		hasLiveBatchOwner: (int tid) => false,
		pump: (int tid) => false,
		publishTaskSnapshot: (int tid) {},
		sendSystemRestartNudge: (int tid, AgentSession target, TurnClaim claim, bool retry) {
			++nudges;
			return delivery.sendSystemRestartNudge(tid, target, claim, retry);
		},
	));
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Dead);

	Exception rejected;
	void expectRejection(Promise!void wake)
	{
		rejected = null;
		wake.then(() { assert(false, "wake unexpectedly succeeded"); },
			(Exception e) { rejected = e; }).ignoreResult();
	}
	expectRejection(runner.resumeTask(1));
	runner.requestDead(1).ignoreResult();
	drainNextTicks();
	assert(cast(SessionSubmissionCancelled) rejected);

	runner.resumeActiveTask(1, true);
	runner.requestDead(1).ignoreResult();
	drainNextTicks();
	assert(nudges == 0 && task.status == TaskStatus.active && task.turns.quiescent);

	runner.forkSourceOperations_[1] = null;
	expectRejection(runner.resumeTask(1));
	drainNextTicks();
	assert(cast(TaskWakeFailed) rejected && task.status == TaskStatus.active);
	runner.forkSourceOperations_.remove(1);

	auto session = new YieldGateTestSession;
	runner.sessions_[1] = TaskSessionRunner.SessionBinding(session, new ClaudeCodeAgent);
	task.processQueue = new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Alive);
	AgentSession bound;
	runner.wakeSession(1, (AgentSession target) {
		bound = target;
		return resolve();
	}).ignoreResult();
	drainNextTicks();
	assert(bound is session);

	expectRejection(runner.wakeSession(1, delegate Promise!void(AgentSession target) {
		throw new Exception("grant failed");
	}));
	drainNextTicks();
	assert(rejected !is null && rejected.msg == "grant failed");
	runner.wakeSession(1, (AgentSession target) {
		assert(target is session);
		return resolve();
	}).ignoreResult();
	drainNextTicks();
	assert(!task.processQueue.alivePending && !task.processQueue.deadPending);

	delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		getTask: (int tid) => &task,
		taskAlive: &runner.taskAlive,
		canWrite: &runner.canWrite,
		onNextTick: (void delegate() callback) { nudgeTick = callback; },
		sendKnownSystemMessage: (int, AgentSession, TurnClaim, KnownSystemMessageKind, string) {
			assert(0, "A nudge must skip a session that started ending before its write");
			return resolve(SubmissionOutcome());
		},
	));
	runner.resumeActiveTask(1, true);
	drainNextTicks();
	assert(nudges == 1 && nudgeTick !is null && task.turns.busy && !task.turns.turnOpen);

	task.ending = true;
	nudgeTick();
	drainNextTicks();
	assert(task.turns.quiescent && task.status == TaskStatus.active);
}

@("Replacing a memory-killed session retries parked delivery in normal turn order")
unittest
{
	import cydo.domain.storage.persistence : PersistedBatch, QuestionRecord;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.mcp.payloads : TaskResult;
	import cydo.workflow.tools.backend : WorkflowToolsHost;

	import std.algorithm : canFind;

	foreach (mode; ["unparked", "parked", "replacement refuses", "active turn"])
	{
		auto scratch = TestDir("memory-exit");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.waiting);
		auto runner = fixture.runner;
		auto original = runner.sessionForTask(1);
		fixture.tasks[2] = TaskData(2, "local", "");
		fixture.tasks[2].status = TaskStatus.completed;
		enum report = "queued child report";
		string[] attempts;
		string[] refusals;
		bool delivered;
		auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: (int tid) => tid in fixture.tasks,
			loadTaskDeps: () => [PersistedBatch(1, 1, [2], [toJson(TaskResult(summary: report))])],
			loadQuestions: () => cast(QuestionRecord[]) null,
			shuttingDown: () => false,
			wakeSession: (int tid, TaskWakeWrite write) => runner.wakeSession(tid, write),
			broadcastTaskUpdate: (int tid) {},
			appendAndBroadcastRecoveryDeliveryDiagnostic: (int tid, string subject, string error) {
				assert(tid == 1);
				refusals ~= error;
			},
			broadcastFocusHint: (int from, int to) {},
			persistRemoveTaskBatch: (ulong batchId) { assert(batchId == 1); },
			systemKeyword: () => "SYSTEM",
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
				string[string] vars, string bodyVar) => "{}",
			sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim,
				const(ContentBlock)[] blocks, string meta, string nonce, void delegate(TaskData*) commit) {
				assert(tid == 1 && target is runner.sessionForTask(tid));
				assert(blocks.length == 1 && nonce == "batch:1" && blocks[0].text.canFind(report));
				auto isOriginal = target is original;
				auto label = isOriginal ? "original" : "replacement";
				attempts ~= label;
				if (isOriginal || mode == "replacement refuses")
					return resolve(SubmissionOutcome(new Exception(label ~ " refused")));
				delivered = true;
				commit(fixture.task);
				fixture.task.turns.accept(claim);
				return resolve(SubmissionOutcome());
			},
		));
		backend.rebuildWaits();
		runner.host_.hasOutstandingWork = &backend.hasOutstandingWork;
		runner.host_.pump = &backend.pump;
		runner.host_.unparkMailbox = &backend.unparkMailbox;
		if (mode != "unparked")
		{
			assert(backend.pump(1));
			drainNextTicks();
			assert(attempts == ["original"] && refusals == ["original refused"]);
			assert(!backend.pump(1), "Original refusal must park the mailbox");
		}
		assert(backend.hasOutstandingWork(1) && !delivered);

		if (mode == "active turn")
		{
			auto userClaim = runner.claimTurn(1, TurnPurpose.mainWork);
			runner.wakeSession(1, (AgentSession target) {
				assert(target is original);
				fixture.task.turns.accept(userClaim);
				return resolve();
			}).ignoreResult();
			drainNextTicks();
			fixture.agent.sessions[0].emit(TranslatedEvent(`{"type":"turn/working"}`, null));
			assert(fixture.task.status == TaskStatus.active && fixture.task.turns.busy);
		}

		fixture.exit();
		assert(fixture.task.memoryKillResumes == 1 && fixture.agent.sessions.length == 2);
		if (mode == "active turn")
		{
			assert(fixture.nudges.length == 1 && fixture.task.turns.busy);
			assert(attempts == ["original"] && !delivered);
			runner.host_.startJsonlWatch = (int tid) {};
			runner.host_.broadcastHistoryOperations = (int tid) {};
			fixture.agent.sessions[1].emit(TranslatedEvent(`{"type":"turn/result","result":"Recovered"}`, null));
			drainNextTicks();
		}
		else
			assert(fixture.nudges.length == 0 && fixture.diagnostics.length == 1);
		assert(attempts == (mode == "unparked" ? ["replacement"] : ["original", "replacement"]));
		if (mode == "replacement refuses")
		{
			assert(!delivered && backend.hasOutstandingWork(1));
			assert(refusals == ["original refused", "replacement refused"]);
			assert(!backend.pump(1), "Replacement refusal must park the mailbox again");
		}
		else
			assert(delivered && !backend.hasOutstandingWork(1));
	}
}

@("a clean child exit fails when the pre-yield branch probe throws")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "exit-branch-probe-throws", true, true, false, 0,
		false, false, false, failBranchProbe: true);
}

@("End skips pre-yield checks during native undo")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "undoBlocks", true, false, false, 0,
		false, false, false, endProbe: HeldEndProbe.undoBlocks);
}

@("End skips pre-yield checks after an unverified native undo")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "undoUnverified", true, false, false, 0,
		false, false, false, endProbe: HeldEndProbe.undoUnverified);
}

@("End closes the session when the branch probe throws")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "branchProbeThrows", true, false, false, 0,
		false, false, false, failBranchProbe: true, endProbe: HeldEndProbe.branchProbeThrows);
}

@("End closes the session when disk scan setup throws")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "scanSetupThrows", true, false, false, 0,
		false, false, false, highDisk: true, failDiskSetup: true, endProbe: HeldEndProbe.scanSetupThrows);
}

@("End scan attributes overlap with an unrelated session to shared temporary storage")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "sharedTmpOverlap", true, false, false, 0,
		false, false, false, highDisk: true, deferredScan: true, endProbe: HeldEndProbe.sharedTmpOverlap);
}

@("a failed task drains its own late turn and preserves the settled outcome")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "failedOwnTurn", true, false, false, 0,
		false, false, false, endProbe: HeldEndProbe.failedOwnTurn);
}
