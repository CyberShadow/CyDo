module cydo.workflow.tools.session_integration_test;

version (unittest) import cydo.runtime.launch.types : testLaunchVariant;
import cydo.workflow.workspace.project_repos : ProjectRepoResolution;

version (unittest) import cydo.workflow.sessions.task_runner : makeTestTaskSessionRunner;

import cydo.domain.tasks.model : TaskTable, TurnLedger;

version (unittest) import cydo.agent.resolver : testTaskAgent;

version (unittest):

import cydo.workflow.tools.backend : RecordingEnricher, makeTestWorkflowToolsBackend;
import cydo.domain.tasks.model : receiveForTest, withTestProcessQueue;
import cydo.foundation.testing : ScopedEnv, repositoryTestPath, testGitEnvironment, TestDir;
import std.conv : to;
import std.algorithm : canFind;
import std.file : exists, mkdirRecurse;
import std.path : buildPath;
import std.json : parseJSON;
import std.typecons : Nullable, Rebindable;
import ae.net.asockets : onNextTick, socketManager;
import cydo.foundation.json : JSONFragment, jsonParse, toJson;
import ae.utils.promise : Promise, reject, resolve;
import cydo.agent.contract : Agent;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.session : AgentSubmissionReceipt, AgentSession, EndMode, SessionSubmissionCancelled, SubmissionOutcome, TaskWakeFailed;
import cydo.mcp.tool_descriptions : ToolDescriptionViolation;
import cydo.protocol : CydoMeta, ContentBlock, TaskDiagnosticSeverity, TranslatedEvent, TaskStatus, WsMessage, WsRequestType;
import cydo.runtime.config : AgentDriver, CydoConfig, UnsandboxedCommandExecution;
import cydo.runtime.launch.sandbox_materialization : taskTmpHostPath;
import cydo.runtime.launch.types : RuntimeDirBase, AgentScopeHost, ProcessLaunch;
import launchSandbox = cydo.runtime.launch.sandbox;
import cydo.agent.contract : TaskHistoryResolution;
import cydo.domain.tasks.model : PendingContinuation, ProcessState, TaskProcessQueue, TaskWakeWrite, TurnClaim, TurnPurpose, TaskData;
import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.domain.policy.permissions : PermissionSettings;
import cydo.workflow.sessions.yield_gates : GateFinding, diskCleanupFinding, missingOutputsFinding,
	shouldRetryYieldGate;
version (unittest) import std.typecons : nullable;
import cydo.workflow.sessions.disk_usage : DiskEvaluation;
import cydo.domain.tasks.yield_gate : diskCleanupGate, outputsGate, worktreeBranchGate;
import cydo.foundation.testing : drainNextTicks;
import cydo.workflow.sessions.task_runner : GitMetadataLaunchFixture, maxMemoryKillResumes, MemoryExitFixture, MemoryKillNotice,
	SynchronousCloseTestAgent, TaskSessionRunner, TaskSessionRunnerHost, YieldGateTestAgent,
	YieldGateTestSession, assertRunnerMcpConfigCleanup, gitMetadataTaskCatalog,
	unrestrictedLaunchTestSandbox, withGitMetadataLaunchFixture;

private enum heldReapNotice = "Agent process exited while paused; handled on Unpause";

version (unittest) private enum PermissionTeardown
{
	stop, closeStdin, observedExit, missingTask,
}

version (unittest) private void assertPermissionPromptTeardown(scope ref const(ScopedEnv) gitEnv, PermissionTeardown path)
{
	import ae.net.asockets : socketManager;
	import std.process : environment;
	import cydo.domain.tasks.model : PendingPermission;
	import cydo.protocol : PermissionPromptMessage;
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
			));

			auto task = 1 in *tasks;
			task.unsandboxedCommandExecution = UnsandboxedCommandExecution.ask;
			auto cwd = task.projectPath;
			string[] replay()
			{
				auto prompt = backend.pendingClientPrompts(1).permissionPrompt;
				return prompt.isNull ? [] : [prompt.get.tool_use_id];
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
					runner.killTask(1, true);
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
			response.type = WsRequestType.permission_prompt_response;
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

version (unittest) private enum FailedDiskRetryProbe
{
	none, paused, unpausedThenSuccess, pausedThenSuccess, pausedThenMemoryExit,
}

version (unittest) private enum FirstFailureProbe
{
	none, control, openSuccessor, memoryExit,
}

/// Gate steps that complete through a next-tick batch without any I/O.
version (unittest) private enum TickStep
{
	none, diskOff, diskSetupThrows,
}

/// What another next-tick handler does before that step's result is accepted.
version (unittest) private enum TickEvent
{
	none, kill, end, userMessage,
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
	FollowUpProbe followUp = FollowUpProbe.none, bool probePause = false,
	bool bufferedWhilePaused = false, FailedDiskRetryProbe failedDiskRetry = FailedDiskRetryProbe.none,
	FirstFailureProbe firstFailure = FirstFailureProbe.none, string[]* observations = null,
	bool deferGitProbe = false, TickStep tickStep = TickStep.none,
	TickEvent tickEvent = TickEvent.none)
{
	import ae.net.asockets : onNextTick, socketManager;
	import std.algorithm.searching : canFind;
	import std.conv : to;
	import std.file : readText, write;
	import cydo.runtime.storage.disk_usage : DiskScanInput, DiskSymlink, SharedTmpBaseline, measureDiskUsage;
	import cydo.runtime.storage.nix_roots : NixClosureEntry;
	import cydo.workflow.sessions.shared_tmp_runs : SharedTmpExclusivity, SharedTmpRuns;
	import std.process : environment;
	import configy.attributes : SetInfo;
	import cydo.domain.task_types.definition : substituteVars;
	import cydo.domain.tasks.yield_gate : diskCleanupGate, outputsGate, worktreeBranchGate;
	import cydo.domain.storage.persistence : Durability, Persistence;
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.mcp : McpResult, ToolCallCancellation;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.workflow.tools.backend : WorkflowToolsBackend, WorkflowToolsHost;
	import cydo.runtime.config : AgentConfig, WorkspaceConfig;
	import cydo.workflow.sessions.yield_gates : YieldProbeInput, YieldGitProbes;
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
			if (tickStep == TickStep.diskOff)
				yaml ~= "    disk_cleanup: {on_exit: false}\n";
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
			TaskTable tasks;
			tasks[1] = TaskData(1, "local", fixture.linkedCheckout);
			tasks[1].taskType = "runner";
			tasks[1].agentName = "claude";
			tasks[1].status = TaskStatus.active;
			tasks[1].firstSubmissionAccepted = true;
			if (bothNagged)
			{
				auto mask = tasks[1].naggedYieldGates;
				mask.mark(outputsGate);
				mask.mark(diskCleanupGate);
				tasks[1].naggedYieldGates = mask;
				persistence.setYieldGatesNagged(1, mask);
				assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
					.loadTasks()[0].naggedYieldGates.ids == [outputsGate, diskCleanupGate]);
			}
			const memoryExitAfterFailure = failedDiskRetry == FailedDiskRetryProbe.pausedThenMemoryExit;
			const pauseFailedRetry = failedDiskRetry != FailedDiskRetryProbe.none
				&& failedDiskRetry != FailedDiskRetryProbe.unpausedThenSuccess;
			auto agent = new YieldGateTestAgent;
			agent.useFreezer = bufferedWhilePaused || pauseFailedRetry || firstFailure != FirstFailureProbe.none;
			bool keptQuestions;
			bool shuttingDown;
			TurnClaim gateClaim;
			string[] diagnostics;
			string[] turnReports;
			string[] heldReapSubjects;
			int checks, scans, retries, diskRetries, deliveries, failedDeliveries, completedLiveTurns,
				continuations,
				onYieldContinuations;
			auto pendingScan = deferredScan ? new Promise!DiskEvaluation : null;
			auto pendingProbe = deferGitProbe ? new Promise!YieldGitProbes : null;
			Rebindable!(immutable(SharedTmpBaseline)) expectedBaseline;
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
			string[] retryGates;
			WorkflowToolsBackend backend;
			auto lifecycle = TaskLifecycle(
				getTask: (int tid) => tid in tasks,
				persistStatus: &persistence.setLifecycleStatus,
				onTaskTerminal: (int tid) => backend.onTaskTerminal(tid),
			);
			string[] publishedPauseReasons, diagnosticBodies;
			const observeParentWrites = failedDiskRetry != FailedDiskRetryProbe.none
				|| firstFailure != FirstFailureProbe.none;
			string[] parentWrites, parentErrors;
			TaskSessionRunner runner;
			runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
				runtimeBase: RuntimeDirBase(fixture.root, "cydo"),
				getTask: (int tid) => tid in tasks ? &tasks[tid] : null,
				pauseUnavailableReason: () => cast(string) null,
				persistTaskPaused: &persistence.setTaskPaused,
				pauseAvailabilityChanged: (int tid) {
					if (probePause && staleMode.length && tid == 1)
						publishedPauseReasons ~= runner.pauseUnavailable(&tasks[tid], null);
				},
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
						assert(runner.hasPendingExit(tid) == (exitingSharedTmpPath !is null));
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
				broadcastTask: (int tid, TranslatedEvent event) {
					if (tid != 1 || (failedDiskRetry == FailedDiskRetryProbe.none && firstFailure == FirstFailureProbe.none))
						return;
					auto json = parseJSON(event.translated);
					if (json["type"].str == "cydo/task_diagnostic")
					{
						assert(json["severity"].str == "info");
						heldReapSubjects ~= json["subject"].str;
					}
					if (json["type"].str == "turn/result")
						turnReports ~= json["result"].str;
				},
				appendTaskDiagnostic: (int tid, string subject, string body, TaskDiagnosticSeverity severity) {
					if (subject == "Conversation not saved")
					{
						assert(tasks[tid].firstSubmissionAccepted && !tasks[tid].agentSessionId.length);
						assert(body.canFind("The agent stopped before it saved this conversation"));
						return;
					}
					diagnostics ~= subject;
					diagnosticBodies ~= body;
					if (memoryExitAfterFailure || firstFailure == FirstFailureProbe.memoryExit)
					{
						assert(subject == "Agent killed for memory");
						return;
					}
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
				catalogChanged: (int tid) {},
				hasLiveBatchOwner: (int tid) =>
					backend is null ? consumerWaiting : backend.hasLiveBatchOwner(tid),
				hasPendingChildQuestion: (int tid) =>
					backend !is null && backend.hasPendingChildQuestion(tid),
				failPresentedChildQuestions: (int tid, string reason) {
					backend.failPresentedChildQuestions(tid, reason);
				},
				sendPendingChildAnswerReminder: (int tid, AgentSession target) =>
					backend !is null && backend.sendPendingChildAnswerReminder(tid, target),
				runYieldProbe: (YieldProbeInput input, YieldGitProbes delegate() job) {
					if (!input.nagged.contains(outputsGate))
						checks++;
					if (deferGitProbe)
						return pendingProbe;
					if (failBranchProbe)
					{
						try worktreeHeadStatus(buildPath(fixture.root, "removed-worktree"), 7);
						catch (Exception e) return reject!YieldGitProbes(e);
						assert(0, "Expected Git to reject the removed checkout");
					}
					return resolve(YieldGitProbes(
						branch: WorktreeHeadStatus(branchOff ? "abc" : null, "", "abc"),
						missingOutputs: outputsPresent ? null : "missing report"));
				},
				evaluateDiskUsage: (tid, baseline) {
					if (deferGitProbe)
						assert(baseline is expectedBaseline.get);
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
					if (observeParentWrites)
						return backend.recordChildTerminal(tid);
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
				resetHistoryWatermarkAfterExit: (int tid) {},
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
				persistFailureText: &persistence.setFailureText,
				persistResultText: &persistence.setResultText,
				persistYieldedOutcome: &persistence.setYieldedOutcome,
				markYieldGateNagged: (int tid, string gate) {
					auto mask = tasks[tid].naggedYieldGates;
					mask.mark(gate);
					persistence.setYieldGatesNagged(tid, mask);
					tasks[tid].naggedYieldGates = mask;
				},
				requestYieldGateRetry: (int tid, GateFinding finding) {
					if (heldEventAtIdle)
						assert(deliveries == 0 && failedDeliveries == 0);
					auto storedMask = Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
						.loadTasks()[0].naggedYieldGates;
					assert(storedMask.contains(finding.gate));
					if (finding.gate == outputsGate)
						assert(finding.message.vars["missing_outputs"] == "missing report");
					else if (finding.gate == worktreeBranchGate)
					{
						assert(finding.message.vars["worktree_path"] == "");
						assert(finding.message.vars["branch"] == "cydo/0");
						assert(finding.message.vars["head"] == "a detached HEAD at abc");
						auto templatePath = buildPath(repositoryTestPath("defs"),
							"gates", "worktree_branch.md");
						auto body = substituteVars(readText(templatePath), finding.message.vars);
						assert(body.canFind("Your worktree  is assigned the branch `cydo/0`"));
						assert(body.canFind("on a detached HEAD at abc."));
						assert(body.canFind("`git switch -C cydo/0`"));
						assert(storedMask.ids == (outputsPresent
							? [worktreeBranchGate] : [outputsGate, worktreeBranchGate]));
					}
					else
					{
						assert(finding.gate == diskCleanupGate);
						assert(finding.message.vars["total_bytes"] == "10485760");
						if (overlappingSubtask)
							assert(finding.message.vars["shared_tmp_attribution"] == "own_and_subtasks");
						if (endProbe == HeldEndProbe.sharedTmpOverlap)
							assert(finding.message.vars["shared_tmp_attribution"] == "shared");
						auto templatePath = buildPath(repositoryTestPath("defs"),
							"gates", "disk_cleanup.md");
						auto body = substituteVars(readText(templatePath), finding.message.vars);
						auto temporaryDir = isolateFilesystem ? "/tmp/cydo-task-1" : hostTemporaryDir;
						assert(body.canFind("\nTemporary directory " ~ temporaryDir ~ ": 0 bytes\n"), body);
						assert(body.canFind("\n1 " ~ storePath ~ " "
							~ buildPath(temporaryDir, "result") ~ "\n"), body);
						diskRetries++;
						if (probePause)
							runner.wakeSession(tid, (AgentSession target) => target.sendMessage(
								[ContentBlock("text", "Clean up disk usage")]).then((AgentSubmissionReceipt) {}))
								.ignoreResult();
					}
					retryGates ~= finding.gate;
					retries++;
					if (endProbe != HeldEndProbe.none && !consumerWaiting)
						gateClaim = runner.claimTurn(tid, TurnPurpose.gate);
					if (retryFails && finding.gate == outputsGate)
						throw new Exception("simulated retry submission failure");
					if (diskRetryFails && finding.gate == diskCleanupGate)
						throw diskRetryError;
				},
				spawnContinuation: (int tid) { continuations++; },
				spawnOnYieldContinuation: (int tid) { onYieldContinuations++; },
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

			tasks[1].installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1)));
			if (heldEventAtIdle || unansweredFollowUp || endProbe == HeldEndProbe.consumer
				|| followUp != FollowUpProbe.none || observeParentWrites)
			{
				assert(persistence.createTask("local", fixture.linkedCheckout) == 2);
				persistence.setParentTid(1, 2);
				persistence.setRelationType(1, "subtask");
				tasks[2] = TaskData(2, "local", fixture.linkedCheckout);
				tasks[2].status = TaskStatus.active;
				tasks[2].firstSubmissionAccepted = true;
				tasks[1].parentTid = 2;
				tasks[1].relationType = "subtask";
			}

			if (observeParentWrites)
			{
				import cydo.workflow.tasks.subtask_delivery : parseRecoveredBatchResults;

				persistence.addTaskDep(2, 1, 1, 0);
				auto parentSession = new YieldGateTestSession;
				backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
					getTask: (int tid) => withTestProcessQueue(tid in tasks),
					shuttingDown: () => shuttingDown,
					persistTaskDepResult: &persistence.setTaskDepResult,
					loadTaskDeps: &persistence.loadTaskDeps,
					loadQuestions: &persistence.loadQuestions,
					persistRemoveTaskBatch: &persistence.removeTaskBatch,
					outputPath: (const TaskData*) => "",
					taskProducesCommitOutput: (string projectPath, string taskType) => false,
					broadcastFocusHint: (int, int) {},
					wakeSession: (int tid, TaskWakeWrite write) {
						assert(tid == 2);
						return write(parentSession);
					},
					systemKeyword: () => "SYSTEM",
					buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
						string[string] vars, string bodyVar, int tid) => CydoMeta.init,
					sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim,
						const(ContentBlock)[] blocks, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
						assert(tid == 2 && target is parentSession);
						assert(blocks.length == 1 && nonce == "batch:1");
						auto results = parseRecoveredBatchResults(blocks[0].text);
						assert(results.length == 1 && results[0].tid == 1 && results[0].status == "error");
						parentWrites ~= results[0].summary;
						parentErrors ~= results[0].error;
						commit(&tasks[2]);
						tasks[2].acceptTurn(claim);
						// Keep the recipient ready to receive any subsequent write.
						tasks[2].closeTurnForTest();
						return resolve(SubmissionOutcome());
					},
				));
				backend.rebuildWaits();
				assert(backend.hasLiveBatchOwner(1));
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
				persistence.setLifecycleStatus(1, priorStatus, originalReport, null);
				auto claim = runner.claimTurn(1, TurnPurpose.userWork);
				runner.wakeSession(1, (AgentSession target) {
					// Model the user message committing when the driver accepts it.
					tasks[1].status = TaskStatus.active;
					tasks[1].firstSubmissionAccepted = true;
					persistence.setLifecycleStatus(1, TaskStatus.active, originalReport, null);
					tasks[1].acceptTurn(claim);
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
				import cydo.workflow.sessions.task_runner : YieldGateTestSession;

				auto askerSession = new YieldGateTestSession;
				tasks[2].observeTurn();
				backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
					sessionForTask: (int tid) => tid == 2 ? askerSession : runner.sessionForTask(tid),
					canWrite: (int tid, AgentSession target) => tid == 2
						? target is askerSession && !target.inputClosed : runner.canWrite(tid, target),
					canReceiveAsk: (int tid) => true,
					getTask: (int tid) => withTestProcessQueue(tid in tasks),
					shuttingDown: () => false,
					afterWorkspacesSettled: lookup => resolve().then(lookup),
					placementsShareWorkspace: (aWorkspace, aProjectPath, bWorkspace, bProjectPath) => true,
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
					wakeSession: (int tid, TaskWakeWrite write) {
						assert(tid == 1);
						return runner.wakeSession(tid, write);
					},
					systemKeyword: () => "SYSTEM",
					readPromptFile: (string path, string projectPath, string[string] vars) =>
						vars[path == "prompts/sub_task_waiting_for_answer.md" ? "question" : "message"],
					buildKnownSystemMessageMeta: (KnownSystemMessageKind kind,
						string subject, string[string] vars, string bodyVar, int tid) => CydoMeta.init,
					sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
						const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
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
						tasks[tid].acceptTurn(claim);
						return resolve(SubmissionOutcome());
					},
					sendTaskMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
						const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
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
					tasks[2].observeTurn();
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
					tasks[2].observeTurn();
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
					tasks[2].observeTurn();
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
				tasks[2].firstSubmissionAccepted = true;
				if (subtask)
				{
					tasks[2].parentTid = 1;
					tasks[2].relationType = "subtask";
				}
				auto parentSession = agent.session;
				runner.spawnTaskSession(2);
				agent.session = parentSession;
			}
			if (tickStep != TickStep.none)
			{
				// A consumer-waiting child runs its gates after exit, otherwise on End.
				const exitPath = consumerWaiting;
				const setupThrows = tickStep == TickStep.diskSetupThrows;
				auto task = &tasks[1];
				auto session = agent.session;
				const label = caseName ~ (exitPath ? " exit " : " End ") ~ tickStep.to!string;
				bool interfered;
				void interfere()
				{
					interfered = true;
					final switch (tickEvent)
					{
					case TickEvent.none:
						break;
					case TickEvent.kill:
						assert(runner.killTask(1, true) is null);
						break;
					case TickEvent.end:
						runner.requestTaskEnd(1);
						break;
					case TickEvent.userMessage:
						auto claim = runner.claimTurn(1, TurnPurpose.userWork);
						if (exitPath)
							runner.wakeSession(1, (AgentSession target) {
								task.acceptTurn(claim);
								return resolve();
							}).then(() => runner.settleClaim(1, claim, SubmissionOutcome())).ignoreResult();
						else
						{
							// Model the accepted-user mutation performed by App.sendTaskMessage.
							task.acceptTurn(claim);
							runner.settleClaim(1, claim, SubmissionOutcome());
							session.outputCallback(TranslatedEvent(`{"type":"turn/working"}`, null));
						}
						break;
					}
				}

				session.result();
				if (exitPath)
				{
					drainNextTicks();
					exitingSharedTmpPath = task.launch.sandbox.sharedTmpPath;
					diskSetupFailureArmed = setupThrows;
					session.exit(0);
					assert(runner.hasPendingExit(1), label);
				}
				else
				{
					diskSetupFailureArmed = setupThrows;
					runner.requestTaskEnd(1);
					assert(1 in runner.endScans_, label);
				}
				drainNextTicks();

				void drainBatch()
				{
					__traits(getMember, socketManager, "nextTickHandlers").drain();
				}
				// The Git result takes two batches to be accepted. These handlers run
				// ahead of it and put the event into the disk result's batch.
				onNextTick(socketManager, () {
					onNextTick(socketManager, () { onNextTick(socketManager, &interfere); });
				});
				pendingProbe.fulfill(YieldGitProbes.init);
				drainBatch();
				drainBatch();
				assert(!interfered && !diskSetupFailureArmed, label);
				assert(diagnostics.length == 0 && deliveries == 0 && failedDeliveries == 0, label);
				if (exitPath)
					assert(runner.hasPendingExit(1), label);
				else
					assert(1 in runner.endScans_ && !task.processQueue.deadPending, label);
				drainBatch();
				assert(interfered, label);

				// End has no session left to close after exit, so the exit result still applies.
				const applied = tickEvent == TickEvent.none || (exitPath && tickEvent == TickEvent.end);
				void expectOutcome()
				{
					assert(scans == 0 && retries == 0, label);
					assert(diagnostics == (applied && setupThrows ? ["Disk usage evaluation failed"] : []),
						label ~ " " ~ diagnostics.to!string);
					assert((task.status == TaskStatus.failed) == (applied && setupThrows), label);
					assert(task.failureText == (applied && setupThrows ? diskSetupError : null), label);
					if (exitPath)
					{
						// Kill settles the exit itself. A new message keeps the task running.
						assert(!runner.hasPendingExit(1), label);
						assert(failedDeliveries == (applied && setupThrows ? 1 : 0), label);
						assert(deliveries == (tickEvent == TickEvent.kill || (applied && !setupThrows) ? 1 : 0), label);
						return;
					}
					assert(1 !in runner.endScans_, label);
					if (tickEvent == TickEvent.userMessage)
					{
						assert(task.turns.turnOpen, label);
						assert(!task.processQueue.deadPending && !session.stdinClosed, label);
						return;
					}
					if (tickEvent == TickEvent.kill)
					{
						// Accepting the stale pass would turn the Kill into a user End.
						assert(!task.processQueue.deadIntentFor(task.sessionIncarnation).userEnd, label);
					}
				}
				expectOutcome();
				drainNextTicks();
				expectOutcome();
				if (!exitPath && (tickEvent == TickEvent.none || tickEvent == TickEvent.end))
					assert(session.stdinClosed && session.endModes == [EndMode.finishTurn], label);
				if (exitPath && tickEvent == TickEvent.userMessage)
					assert(agent.session !is session && runner.sessionForTask(1) is agent.session, label);
				return;
			}

			if (endProbe != HeldEndProbe.none)
			{
				auto task = &tasks[1];
				auto session = agent.session;
				enum prior = "done";
				enum note = "\n\nNote added after a pre-yield check: ";
				void expect(int expectedChecks, int expectedScans, string[] gates,
					string[] nagged, string report = prior)
				{
					assert(checks == expectedChecks);
					assert(scans == expectedScans);
					assert(retries == gates.length && retryGates == gates);
					int expectedDiskRetries;
					foreach (gate; gates)
						expectedDiskRetries += gate == diskCleanupGate;
					assert(diskRetries == expectedDiskRetries);
					assert(task.naggedYieldGates.ids == nagged);
					assert(persistence.loadTasks()[0].naggedYieldGates.ids == nagged);
					assert(task.resultText == report, task.resultText);
				}
				void held()
				{
					assert(task.turns.endRequested);
					assert(!task.processQueue.deadPending && !session.stdinClosed);
					assert(!runner.hasPendingExit(1));
				}
				void closed(EndMode mode = EndMode.finishTurn, bool userEnd = true)
				{
					assert(task.processQueue.deadPending);
					auto intent = task.processQueue.deadIntentFor(task.sessionIncarnation);
					assert(intent.mode == mode && intent.userEnd == userEnd);
					drainNextTicks();
					assert(session.endModes == [mode] && session.stdinClosed);
					assert(!runner.hasPendingExit(1));
				}
				void acceptGate()
				{
					task.acceptTurn(gateClaim);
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
					task.acceptTurn(claim);
					runner.settleClaim(1, claim, SubmissionOutcome());
				}

				if (endProbe == HeldEndProbe.failedOwnTurn)
				{
					enum failure = "settled failure";
					task.status = TaskStatus.failed;
					task.resultText = "last report";
					task.recordFailure(failure, "Task failed");
					persistence.setLifecycleStatus(1, TaskStatus.failed, task.resultText, task.failureText);
					session.outputCallback(TranslatedEvent(`{"type":"turn/working"}`, null));
					assert(task.turns.turnOpen && !task.processQueue.deadPending && !session.stdinClosed);
					session.result(false, "late");
					assert(task.turns.quiescent && task.hadTurnResult && completedLiveTurns == 0);
					closed(EndMode.finishTurn, false);
					session.exit(0);
					drainNextTicks();
					assert(runner.sessionForTask(1) is null);
					assert(task.status == TaskStatus.failed && task.resultText == "last report" && task.failureText == failure);
					auto row = persistence.loadTasks()[0];
					assert(row.status == "failed" && row.resultText == "last report" && row.failureText == failure);
					return;
				}

				if (consumerWaiting)
					task.observeTurn();
				else
					session.result(failedTurn);
				if (endProbe == HeldEndProbe.undoBlocks || endProbe == HeldEndProbe.undoUnverified)
					task.beginConfirmedNativeUndo((int) {});
				if (endProbe == HeldEndProbe.undoUnverified)
					task.markNativeUndoUnverified((int) {});
				diskSetupFailureArmed = endProbe == HeldEndProbe.scanSetupThrows;
				shuttingDown = endProbe == HeldEndProbe.shutdownBefore;
				runner.requestTaskEnd(1);

				// Process the Git result while leaving the follow-up disk or agent operation pending.
				void drainProbe()
				{
					drainNextTicks();
				}

				final switch (endProbe)
				{
				case HeldEndProbe.none:
				case HeldEndProbe.failedOwnTurn:
					assert(0);
				case HeldEndProbe.undoBlocks:
				case HeldEndProbe.undoUnverified:
					expect(0, 0, [], []);
					assert(task.status != TaskStatus.failed && diagnostics.length == 0);
					closed();
					break;
				case HeldEndProbe.branchProbeThrows:
					drainProbe();
					assert(task.status == TaskStatus.failed && task.failureText.canFind("rev-parse"));
					assert(diagnostics == ["Pre-yield check failed"]);
					assert(scans == 0 && retries == 0 && 1 !in runner.endScans_);
					closed();
					break;
				case HeldEndProbe.scanSetupThrows:
					drainProbe();
					expect(1, 0, [], []);
					assert(task.status == TaskStatus.failed && task.failureText == diskSetupError);
					assert(diagnostics == ["Disk usage evaluation failed"]);
					assert(1 !in runner.endScans_);
					closed();
					break;
				case HeldEndProbe.sharedTmpOverlap:
					drainProbe();
					held();
					assert(1 in runner.endScans_);
					auto path = task.launch.sandbox.sharedTmpPath;
					auto endRun = runner.sharedTmpRuns_.trackedRunForTest(path, 1);
					assert(endRun !is null);
					startOverlappingSession(false);
					scope (exit) tasks[2].releaseLaunch();
					assert(runner.sharedTmpRuns_.trackedRunForTest(path, 2) !is null);
					diskEvaluation.usage.sharedTemporaryBytes = 10_485_760;
					pendingScan.fulfill(diskEvaluation);
					drainNextTicks();
					expect(1, 1, [diskCleanupGate], [diskCleanupGate]);
					assert(1 !in runner.endScans_);
					assert(runner.sharedTmpRuns_.trackedRunForTest(path, 1) is endRun);
					break;
				case HeldEndProbe.clean:
					held();
					drainNextTicks();
					expect(1, 1, [], []);
					closed();
					break;
				case HeldEndProbe.branch:
					drainProbe();
					held();
					expect(1, 0, [worktreeBranchGate], [worktreeBranchGate]);
					gateResult("branch restored");
					expect(2, 1, [worktreeBranchGate], [worktreeBranchGate], prior ~ note ~ "branch restored");
					closed();
					break;
				case HeldEndProbe.outputsThenDisk:
					drainProbe();
					held();
					expect(1, 0, [outputsGate], [outputsGate]);
					gateResult("report saved");
					held();
					expect(1, 1, [outputsGate, diskCleanupGate], [outputsGate, diskCleanupGate],
						prior ~ note ~ "report saved");
					gateResult("disk cleaned");
					expect(1, 1, [outputsGate, diskCleanupGate], [outputsGate, diskCleanupGate],
						prior ~ note ~ "report saved" ~ note ~ "disk cleaned");
					closed();
					break;
				case HeldEndProbe.disk:
					drainNextTicks();
					held();
					expect(1, 1, [diskCleanupGate], [diskCleanupGate]);
					gateResult("disk cleaned");
					expect(2, 1, [diskCleanupGate], [diskCleanupGate], prior ~ note ~ "disk cleaned");
					closed();
					break;
				case HeldEndProbe.endNowScan:
					drainProbe();
					held();
					expect(1, 1, [], []);
					runner.requestTaskEnd(1);
					assert(1 in runner.endScans_);
					closed();
					pendingScan.fulfill(diskEvaluation);
					drainNextTicks();
					expect(1, 1, [], []);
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
					drainProbe();
					held();
					assert(scans == 2);
					pendingScan.fulfill(DiskEvaluation.init);
					drainNextTicks();
					assert(diagnostics.length == 0 && retries == 0);
					closed();
					break;
				case HeldEndProbe.endNowPending:
					drainProbe();
					held();
					runner.requestTaskEnd(1);
					runner.settleClaim(1, gateClaim,
						SubmissionOutcome(new SessionSubmissionCancelled("session ending")));
					closed();
					expect(1, 0, [worktreeBranchGate], [worktreeBranchGate]);
					assert(diagnostics.length == 0 && task.status != TaskStatus.failed);
					break;
				case HeldEndProbe.endNowAccepted:
					drainProbe();
					held();
					acceptGate();
					runner.requestTaskEnd(1);
					closed();
					session.result(false, "branch restored");
					expect(1, 0, [worktreeBranchGate], [worktreeBranchGate], prior ~ note ~ "branch restored");
					closed();
					break;
				case HeldEndProbe.userDuringScan:
					drainProbe();
					held();
					acceptUser(runner.claimTurn(1, TurnPurpose.mainWork));
					session.outputCallback(TranslatedEvent(`{"type":"turn/working"}`, null));
					pendingScan.fulfill(diskEvaluation);
					drainNextTicks();
					held();
					expect(1, 1, [], []);
					pendingScan = new Promise!DiskEvaluation;
					session.result(false, "follow-up");
					drainProbe();
					held();
					expect(2, 2, [], [], "follow-up");
					pendingScan.fulfill(DiskEvaluation.init);
					drainNextTicks();
					expect(2, 2, [], [], "follow-up");
					closed();
					break;
				case HeldEndProbe.userDuringGate:
					drainProbe();
					expect(1, 0, [worktreeBranchGate], [worktreeBranchGate]);
					acceptGate();
					auto userClaim = runner.claimTurn(1, TurnPurpose.mainWork);
					session.result(false, "first gate");
					held();
					expect(1, 0, [worktreeBranchGate], [worktreeBranchGate], prior ~ note ~ "first gate");
					acceptUser(userClaim);
					session.result(false, "follow-up");
					drainProbe();
					held();
					expect(2, 0, [worktreeBranchGate, worktreeBranchGate], [worktreeBranchGate], "follow-up");
					gateResult("second gate");
					expect(3, 1, [worktreeBranchGate, worktreeBranchGate], [worktreeBranchGate],
						"follow-up" ~ note ~ "second gate");
					closed();
					break;
				case HeldEndProbe.noReset:
				case HeldEndProbe.reset:
					drainProbe();
					gateResult("branch restored");
					expect(2, 1, [worktreeBranchGate], [worktreeBranchGate], prior ~ note ~ "branch restored");
					closed();
					session.exit(0);
					drainNextTicks();
					assert(persistence.loadTasks()[0].naggedYieldGates.ids == [worktreeBranchGate]);
					task.status = TaskStatus.active;
					runner.resumeTask(1).ignoreResult();
					drainNextTicks();
					assert(agent.session !is session);
					session = agent.session;
					if (endProbe == HeldEndProbe.reset)
					{
						acceptUser(runner.claimTurn(1, TurnPurpose.mainWork));
						assert(persistence.loadTasks()[0].naggedYieldGates.ids.length == 0);
					}
					session.result();
					runner.requestTaskEnd(1);
					if (endProbe == HeldEndProbe.reset)
					{
						drainProbe();
						held();
						expect(3, 1, [worktreeBranchGate, worktreeBranchGate], [worktreeBranchGate]);
						gateResult("branch restored again");
						expect(4, 2, [worktreeBranchGate, worktreeBranchGate], [worktreeBranchGate],
							prior ~ note ~ "branch restored again");
					}
					else
					{
						drainNextTicks();
						expect(3, 2, [worktreeBranchGate], [worktreeBranchGate]);
					}
					closed();
					break;
				case HeldEndProbe.shutdownBefore:
				case HeldEndProbe.failedTurn:
					expect(0, 0, [], []);
					closed();
					break;
				case HeldEndProbe.shutdownScan:
					drainProbe();
					held();
					shuttingDown = true;
					pendingScan.fulfill(diskEvaluation);
					drainNextTicks();
					held();
					expect(1, 1, [], []);
					assert(1 in runner.endScans_);
					runner.requestDead(1, mode: EndMode.cancelTurn).ignoreResult();
					closed(EndMode.cancelTurn, false);
					break;
				case HeldEndProbe.scanFailure:
					drainProbe();
					held();
					pendingScan.reject(new Exception("simulated disk scan failure"));
					drainNextTicks();
					expect(1, 1, [], []);
					assert(task.status == TaskStatus.failed && task.failureText == "simulated disk scan failure");
					assert(diagnostics == ["Disk usage evaluation failed"]);
					closed();
					break;
				case HeldEndProbe.consumer:
					held();
					session.result();
					expect(0, 0, [], []);
					closed();
					session.exit(0);
					drainNextTicks();
					expect(1, 1, [], []);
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
					wakeSession: (int tid, TaskWakeWrite write) {
						assert(tid == 1);
						wakeRequests++;
						return runner.wakeSession(tid, write);
					},
					systemKeyword: () => "SYSTEM",
					buildKnownSystemMessageMeta: (KnownSystemMessageKind kind,
						string subject, string[string] vars, string bodyVar, int tid) => CydoMeta.init,
					sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks,
						const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
						assert(tid == 1 && blocks.length == 1);
						assert(nonce == "answer:" ~ qid.to!string);
						preparedAnswers ~= blocks[0].text;
						if (commit !is null) commit(&tasks[tid]);
						tasks[tid].acceptTurn(claim);
						return resolve(SubmissionOutcome());
					},
					onNextTick: (void delegate() cb) { onNextTick(socketManager, cb); },
				));
				runner.resumeTask(1).ignoreResult();
				drainNextTicks();
				tasks[1].observeTurn();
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
				assert(tasks[1].naggedYieldGates.contains(outputsGate));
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
				tasks[2].releaseLaunch();
			if (continuation)
				tasks[1].pendingContinuation = new PendingContinuation;
			if (firstFailure != FirstFailureProbe.none)
			{
				import std.stdio : writeln;
				import cydo.runtime.launch.types : AgentScope, MemoryKill, MemoryKiller;

				auto task = &tasks[1];
				auto session = cast(YieldGateTestAgent.FreezerSession) agent.session;
				bool paused = firstFailure != FirstFailureProbe.control;
				bool memory = firstFailure == FirstFailureProbe.memoryExit;
				int recoveryNudges;
				runner.host_.hasOutstandingWork = (int tid) => false;
				runner.host_.unparkMailbox = (int tid) {};
				runner.host_.sendMemoryKillResume = (int tid, AgentSession target, TurnClaim claim,
					MemoryKillNotice notice) {
					assert(tid == 1 && target !is session);
					recoveryNudges++;
					task.acceptTurn(claim);
					return resolve(SubmissionOutcome());
				};

				session.outputCallback(TranslatedEvent(`{"type":"turn/working"}`, null));
				assert(task.turns.turnOpen && !task.turns.yielded && !task.turns.submissionPending);
				if (paused)
					assert(runner.pauseTask(1) is null && session.frozen);

				session.result(true, "first report", `"subtype":"error","is_error":true,"errors":["first-turn sentinel"]`);
				if (paused)
					assert(task.status == TaskStatus.active && parentWrites.length == 0 && task.turns.turnOpen && !task.hadTurnResult);
				if (memory)
				{
					task.agentSessionId = "resumable-first-turn";
					{
						auto sandbox = task.launch.sandboxCopyForTest;
						sandbox.agentScope = AgentScope.init;
						task.installLaunch(testLaunchVariant(task.launch, null, null, &sandbox));
					}
					session.memoryKillAtExit = MemoryKill(MemoryKiller.kernelTaskLimit, 1);
					session.exit(-9);
					drainNextTicks();
					assert(task.paused && task.status == TaskStatus.active && runner.sessionForTask(1) is session);
					assert(!session.canKill && !task.ending && !task.processQueue.deadPending);
					assert(task.memoryKillResumes == 0 && diagnostics.length == 0 && heldReapSubjects == [heldReapNotice]);
				}
				else
				{
					// Observe the next turn before its result. An unpaused source
					// has already recorded the failure at this boundary.
					session.outputCallback(TranslatedEvent(`{"type":"turn/working"}`, null));
					assert(task.turns.turnOpen == paused);
				}
				if (paused)
					assert(runner.unpauseTask(1) is null && !task.paused);
				drainNextTicks();

				auto boundary = task.status.to!string ~ ":" ~ parentWrites.length.to!string;
				assert(agent.session is session);
				if (memory)
					assert(runner.sessionForTask(1) is null && task.memoryKillResumes == 0 && diagnostics.length == 0 && heldReapSubjects == [heldReapNotice]);
				else
					session.result(false, "second-turn sentinel");
				drainNextTicks();
				auto report = task.status.to!string ~ ":" ~ parentWrites.length.to!string
					~ ":" ~ task.resultText;
				writeln("FIRST_FAILURE ", firstFailure, " at-unpause=", boundary,
					" after-success=", report, " delivered=", parentWrites,
					" recovery-nudges=", recoveryNudges);
				assert(parentWrites == ["first report"] && parentErrors == ["first-turn sentinel"]);
				assert(task.resultText == "first report" && task.failureText == "first-turn sentinel");
				*observations ~= boundary ~ " " ~ report ~ " " ~ recoveryNudges.to!string;
				return;
			}
			if (bufferedWhilePaused)
			{
				auto session = cast(YieldGateTestAgent.FreezerSession) agent.session;
				assert(runner.pauseTask(1) is null && tasks[1].paused && session.frozen);
				session.result();
				drainNextTicks();
				assert(!session.stdinClosed && session.frozen && !tasks[1].processQueue.deadPending,
					"A buffered result must leave the paused consumer's session frozen");
				assert(scans == 0 && retries == 0 && continuations == 0);
				assert(runner.unpauseTask(1) is null && !tasks[1].paused && !session.frozen);
				drainNextTicks();
				assert(session.endModes == [EndMode.finishTurn]);
			}
			else if (consumerWaiting)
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
			if (deferGitProbe)
			{
				expectedBaseline = runner.sharedTmpBaseline(1);
				assert(expectedBaseline.get !is null);
			}
			agent.session.exit(exitCode);
			if (deferGitProbe)
			{
				assert(runner.hasPendingExit(1) && scans == 0);
				pendingProbe.fulfill(YieldGitProbes.init);
			}
			if (retryFails)
			{
				import std.exception : collectException;

				auto failure = collectException(drainNextTicks());
				assert(failure && failure.msg == "simulated retry submission failure");
			}
			else if (runner.hasPendingExit(1))
				drainNextTicks();
			if (failBranchProbe)
			{
				drainNextTicks();
				assert(tasks[1].status == TaskStatus.failed && tasks[1].failureText.canFind("rev-parse"));
				assert(diagnostics == ["Pre-yield check failed"]);
				assert(!runner.hasPendingExit(1));
				assert(scans == 0 && retries == 0 && deliveries == 0 && failedDeliveries == 1);
				return;
			}
			if (failDiskSetup)
			{
				drainNextTicks();
				assert(exitedRun !is null);
				assert(runner.sharedTmpRuns_.trackedRunForTest(exitingSharedTmpPath, 1) is null);
				assert(scans == 0 && retries == 0 && diskRetries == 0);
				assert(!runner.hasPendingExit(1) && !runner.taskCanKill(1));
				assert(diagnostics == ["Disk usage evaluation failed"] && tasks[1].failureText == diskSetupError);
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
					? [worktreeBranchGate] : [outputsGate, worktreeBranchGate];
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
				if (probePause)
				{
					drainNextTicks();
					assert(runner.hasPendingExit(1) && !tasks[1].processQueue.deadPending);
					assert(runner.pauseTask(1) == "Task is ending" && !tasks[1].paused,
						"Pause must refuse during post-exit disk evaluation");
					assert(!persistence.loadTasks()[0].paused);
					if (staleMode.length)
					{
						assert(publishedPauseReasons.length > 0
							&& publishedPauseReasons[$ - 1] == "Task is ending");
						publishedPauseReasons.length = 0;
					}
				}
				if (overlappingSubtask)
					startOverlappingSession(true);
				assert(diskEvaluation.usage.totalBytes >= 10_485_760
					|| staleMode.length == 0 || staleMode == "cache-reload");
				if (staleMode == "cache-reload")
				{
					import cydo.domain.tasks.model : Watermark;
					assert(runner.hasPendingExit(1));
					tasks[1].history.reload(Watermark.none());
					pendingScan.fulfill(diskEvaluation);
					socketManager.loop();
					assert(deliveries == 1);
					assert(tasks[1].status == TaskStatus.completed);
					assert(!runner.hasPendingExit(1));
					return;
				}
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
					assert(runner.killPlan(1, true).action == TaskSessionRunner.KillAction.settlePendingExit);
					assert(runner.taskCanKill(1));
					assert(runner.killTask(1, true) is null);
					assert(!runner.taskCanKill(1));
				}
				else if (staleMode == "lineage" || staleMode == "lineage-reject")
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
					if (probePause)
						assert(publishedPauseReasons.length > 0
							&& publishedPauseReasons[$ - 1] is null,
							"Discarding the stale scan must publish that Pause is available");
					assert(deliveries == 0 && retries == 0 && failedDeliveries == 0);
					if (staleMode != "removal")
						assert(tasks[1].status == beforeStatus);
					if (staleMode == "lineage" || staleMode == "lineage-reject"
						|| staleMode == "consumer")
					{
						assert(!runner.hasPendingExit(1));
						assert(runner.killPlan(1, true).action == TaskSessionRunner.KillAction.failWithoutProcess);
						assert(runner.taskCanKill(1));
						assert(runner.killTask(1, true) is null);
						assert(deliveries == 0 && retries == 0 && diskRetries == 0 && failedDeliveries == 1);
						assert(tasks[1].status == TaskStatus.failed && tasks[1].resultText == "done"
							&& tasks[1].failureText == "Killed by the user");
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
					assert(tasks[1].resultText == "done"
						&& tasks[1].failureText == "simulated disk scan failure");
					assert(failedDeliveries == 1 && deliveries == 0 && retries == 0);
					return;
				}
				if (diskRetryFails)
				{
					import std.exception : collectException;
					assert(collectException(drainNextTicks()) is diskRetryError);
					assert(tasks[1].status == TaskStatus.active);
					assert(tasks[1].naggedYieldGates.ids == [diskCleanupGate]);
					assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
						.loadTasks()[0].naggedYieldGates.ids == [diskCleanupGate]);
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
			if (probePause)
			{
				assert(runner.pauseUnavailable(&tasks[1], null) != "Task is ending");
				assert(tasks[1].status != TaskStatus.failed && !tasks[1].failureText.canFind("Task is paused"));
				foreach (body; diagnosticBodies)
					assert(!body.canFind("Task is paused"), body);
				if (highDisk)
					assert(runner.sessionForTask(1) is agent.session && agent.session.submissions == 1);
			}
			if (failedDiskRetry != FailedDiskRetryProbe.none)
			{
				auto session = agent.session;
				auto freezer = cast(YieldGateTestAgent.FreezerSession) session;
				assert(runner.sessionForTask(1) is session);
				assert(diskRetries == 1 && session.submissions == 1);
				assert(tasks[1].turns.yielded && tasks[1].status == TaskStatus.active);
				assert(parentWrites.length == 0 && deliveries == 0);
				auto claim = runner.claimTurn(1, TurnPurpose.gate);
				tasks[1].acceptTurn(claim);
				if (pauseFailedRetry)
					assert(runner.pauseTask(1) is null && tasks[1].paused && freezer.frozen);

				turnReports.length = 0;
				session.result(true);
				drainNextTicks();
				const laterSuccess = failedDiskRetry == FailedDiskRetryProbe.pausedThenSuccess
					|| failedDiskRetry == FailedDiskRetryProbe.unpausedThenSuccess;
				if (laterSuccess)
				{
					session.result(false, "Later successful result");
					drainNextTicks();
				}

				if (pauseFailedRetry)
				{
					assert(tasks[1].paused && freezer.frozen && !session.stdinClosed && turnReports.length == 0);
					assert(tasks[1].status == TaskStatus.active && parentWrites.length == 0 && deliveries == 0,
						"A failed retry must stay buffered until Unpause");
					if (memoryExitAfterFailure)
					{
						import cydo.runtime.launch.types : AgentScope, MemoryKill, MemoryKiller;

						tasks[1].agentSessionId = "resumable-disk-retry";
						{
							auto sandbox = tasks[1].launch.sandboxCopyForTest;
							sandbox.agentScope = AgentScope.init;
							tasks[1].installLaunch(testLaunchVariant(tasks[1].launch, null, null, &sandbox));
						}
						session.memoryKillAtExit = MemoryKill(MemoryKiller.kernelTaskLimit, 1);
						session.exit(-9);
						drainNextTicks();
						assert(runner.sessionForTask(1) is session && tasks[1].paused);
						assert(tasks[1].status == TaskStatus.active && parentWrites.length == 0 && deliveries == 0);
						assert(tasks[1].memoryKillResumes == 0 && diagnostics.length == 0 && heldReapSubjects == [heldReapNotice]);
						runner.host_.hasOutstandingWork = (int tid) => false;
						runner.host_.unparkMailbox = (int tid) {};
						runner.host_.sendMemoryKillResume = (int tid, AgentSession target, TurnClaim claim,
							MemoryKillNotice notice) {
							assert(false, "A terminal outcome must skip the memory recovery nudge");
							return resolve(SubmissionOutcome());
						};
					}
					assert(runner.unpauseTask(1) is null && !tasks[1].paused);
					drainNextTicks();
				}

				assert(turnReports == (laterSuccess ? ["done", "Later successful result"] : ["done"]));
				if (laterSuccess)
					assert(!tasks[1].turns.failed, "The later success must reach turn settlement");
				assert(tasks[1].status == TaskStatus.failed && parentWrites.length == 1 && deliveries == 0,
					"The awaiting parent must receive the failed retry");
				assert(parentWrites == ["done\n\nNote added after a pre-yield check: done"]);
				assert(parentErrors == ["first detail\nπ second detail"]);
				if (memoryExitAfterFailure)
				{
					assert(runner.sessionForTask(1) is null && agent.session is session
						&& tasks[1].memoryKillResumes == 0 && diagnostics.length == 0 && heldReapSubjects == [heldReapNotice],
						"A terminal outcome must skip memory recovery");
					return;
				}

				if (pauseFailedRetry)
					assert(!freezer.frozen);
				assert(session.endModes == [EndMode.finishTurn]);
				session.exit(0);
				drainNextTicks();
				assert(tasks[1].status == TaskStatus.failed && parentWrites.length == 1 && deliveries == 0,
					"Session exit must not deliver the buffered failure again");
				return;
			}
			bool eligible = consumerWaiting && !failedTurn && exitCode == 0
				&& !continuation && !onYield;
			bool outputsFire = eligible && !outputsPresent && !bothNagged;
			bool diskRuns = eligible && !outputsFire && !bothNagged;
			bool diskFires = diskRuns && highDisk;
			assert(scans == (diskRuns ? 1 : 0));
			assert(retries == (outputsFire || diskFires ? 1 : 0));
			assert(tasks[1].naggedYieldGates.contains(outputsGate)
				== (bothNagged || outputsFire));
			assert(tasks[1].naggedYieldGates.contains(diskCleanupGate)
				== (bothNagged || diskFires));
			auto storedGates = Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
				.loadTasks()[0].naggedYieldGates.ids;
			assert(storedGates == (bothNagged ? [outputsGate, diskCleanupGate]
				: outputsFire ? [outputsGate] : diskFires ? [diskCleanupGate] : []),
				caseName ~ " stored gates " ~ to!string(storedGates));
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
				assert(tasks[1].naggedYieldGates.ids.length == 0 && deliveries == 1);
				if (laterHigh)
				{
					foreach (attempt; 0 .. 2)
					{
						tasks[1].status = TaskStatus.active;
						tasks[1].firstSubmissionAccepted = true;
						runner.resumeTask(1).ignoreResult();
						drainNextTicks();
						agent.session.result();
						agent.session.exit(0);
						socketManager.loop();
						assert(tasks[1].naggedYieldGates.ids.length == 0);
						assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
							.loadTasks()[0].naggedYieldGates.ids.length == 0);
					}
					diskEvaluation.usage.totalBytes = 10_485_760;
				}
				else
					outputsPresent = false;
				tasks[1].status = TaskStatus.active;
				tasks[1].firstSubmissionAccepted = true;
				runner.resumeTask(1).ignoreResult();
				drainNextTicks();
				agent.session.result();
				agent.session.exit(0);
				socketManager.loop();
				assert(retries == 1);
				assert(tasks[1].naggedYieldGates.ids == [laterHigh ? diskCleanupGate : outputsGate]);
				assert(Persistence(buildPath(fixture.root, "yield-gates.db"), Durability.fast)
					.loadTasks()[0].naggedYieldGates.ids == [laterHigh ? diskCleanupGate : outputsGate]);
				return;
			}
			if (secondExit)
			{
				tasks[1].naggedYieldGates = Persistence(buildPath(fixture.root,
					"yield-gates.db"), Durability.fast).loadTasks()[0].naggedYieldGates;
				if (diskFirstThenMissing)
				{
					assert(tasks[1].naggedYieldGates.contains(diskCleanupGate));
					assert(!tasks[1].naggedYieldGates.contains(outputsGate));
					outputsPresent = false;
				}
				else
				{
					assert(!shouldRetryYieldGate(tasks[1].naggedYieldGates,
						nullable(missingOutputsFinding("missing report"))));
					assert(shouldRetryYieldGate(tasks[1].naggedYieldGates,
						nullable(diskCleanupFinding(null))));
					assert(!tasks[1].naggedYieldGates.contains(diskCleanupGate));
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
					assert(tasks[1].naggedYieldGates.ids == [diskCleanupGate, outputsGate]);
				}
			}
			if (!consumerWaiting)
				assert(checks == 0);
		});
}

version (unittest) private void assertTickRace(scope ref const(ScopedEnv) gitEnv,
	bool exitPath, TickStep step)
{
	import std.conv : to;
	import std.traits : EnumMembers;

	foreach (event; EnumMembers!TickEvent)
		assertYieldGateRunnerCase(gitEnv, "tick-" ~ event.to!string, true, exitPath, false, 0,
			false, false, false, deferGitProbe: true, tickStep: step, tickEvent: event,
			failDiskSetup: step == TickStep.diskSetupThrows);
}

@("End gates recheck a disabled disk step's result after a next-tick batch")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertTickRace(gitEnv, false, TickStep.diskOff);
}

@("End gates recheck a disk setup failure after a next-tick batch")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertTickRace(gitEnv, false, TickStep.diskSetupThrows);
}

@("Exit gates recheck a disabled disk step's result after a next-tick batch")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertTickRace(gitEnv, true, TickStep.diskOff);
}

@("Exit gates recheck a disk setup failure after a next-tick batch")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertTickRace(gitEnv, true, TickStep.diskSetupThrows);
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

@("A buffered result holds idle close and post-exit work until Unpause")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "paused-buffered-result", true, true, false, 0,
		false, false, false, highDisk: true, bufferedWhilePaused: true);
	assertYieldGateRunnerCase(gitEnv, "paused-buffered-continuation", true, true, false, 0,
		true, false, false, bufferedWhilePaused: true);
}

@("Pause refuses a pending disk scan until the exit settles or the retry wakes a fresh session")
unittest
{
	auto gitEnv = testGitEnvironment();
	foreach (highDisk; [false, true])
		assertYieldGateRunnerCase(gitEnv, highDisk ? "pause-disk-retry" : "pause-disk-pass",
			true, true, false, 0, false, false, false, highDisk: highDisk, deferredScan: true,
			probePause: true);
}

@("Discarding a stale post-exit disk scan publishes that Pause is available")
unittest
{
	auto gitEnv = testGitEnvironment();
	foreach (mode; ["lineage", "lineage-reject", "consumer"])
		assertYieldGateRunnerCase(gitEnv, "pause-disk-stale-" ~ mode,
			true, true, false, 0, false, false, false, highDisk: true, deferredScan: true,
			staleMode: mode, rejectScan: mode == "lineage-reject", probePause: true);
}

@("Unpause settles a buffered disk retry failure exactly once")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "paused-failed-disk-retry", true, true, false, 0,
		false, false, false, highDisk: true, deferredScan: true, probePause: true,
		failedDiskRetry: FailedDiskRetryProbe.paused);
}

@("A failed disk retry followed by success delivers the same failure with or without Pause")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "unpaused-failed-disk-retry-then-success", true, true, false, 0,
		false, false, false, highDisk: true, deferredScan: true, probePause: true,
		failedDiskRetry: FailedDiskRetryProbe.unpausedThenSuccess);
	assertYieldGateRunnerCase(gitEnv, "paused-failed-disk-retry-then-success", true, true, false, 0,
		false, false, false, highDisk: true, deferredScan: true, probePause: true,
		failedDiskRetry: FailedDiskRetryProbe.pausedThenSuccess);
}

@("Unpause after a memory exit delivers the buffered disk retry failure without restarting")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "paused-failed-disk-retry-then-memory-exit", true, true, false, 0,
		false, false, false, highDisk: true, deferredScan: true, probePause: true,
		failedDiskRetry: FailedDiskRetryProbe.pausedThenMemoryExit);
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

	foreach (mode; ["relaunch", "archive", "removal", "stop", "lineage", "consumer", "goal-alive"])
		assertYieldGateRunnerCase(gitEnv, "disk-stale-" ~ mode, true, true, false, 0,
			false, false, false, false, true, true, mode);
	assertYieldGateRunnerCase(gitEnv, "disk-stale-lineage-rejection", true, true, false, 0,
		false, false, false, false, true, true, "lineage-reject", true);
	assertYieldGateRunnerCase(gitEnv, "disk-stop-rejected-late-scan", true, true, false, 0,
		false, false, false, false, true, true, "stop-reject", true);
	assertYieldGateRunnerCase(gitEnv, "disk-scan-rejection", true, true, false, 0,
		false, false, false, false, false, true, null, true);
	assertYieldGateRunnerCase(gitEnv, "disk-retry-submission-failure", true, true, false, 0,
		false, false, false, false, true, true, null, false,
		false, false, false, false, true);
}

private enum HeldClosedInput
{
	memoryReap, stdinDisconnect, heldResult,
}

private void assertHeldClosedInputBatch(HeldClosedInput path)
{
	import cydo.agent.session : EndingCause;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.mcp : ToolCallCancellation;
	import cydo.mcp.tools : LaunchedTask;
	import cydo.workflow.tools.backend : WorkflowToolsHost;

	auto scratch = TestDir("held-closed-input-batch");
	const heldResult = path == HeldClosedInput.heldResult;
	auto fixture = new MemoryExitFixture(scratch.path,
		heldResult ? TaskStatus.active : TaskStatus.waiting);
	auto runner = fixture.runner;
	auto original = fixture.agent.sessions[0];
	fixture.tasks[2] = TaskData(2, "local", "");
	fixture.tasks[2].status = TaskStatus.active;

	enum report = "child finished while input was closed";
	ulong batchId;
	int wakes, cancelled, deliveries, removals;
	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int tid) => tid in fixture.tasks,
		sessionForTask: &runner.sessionForTask,
		canWrite: &runner.canWrite,
		shuttingDown: () => false,
		wakeSession: (int tid, TaskWakeWrite write) {
			if (heldResult)
			{
				assert(fixture.task.status == TaskStatus.failed);
				assert(fixture.exitCodes == [-9] && runner.sessionForTask(tid) is null);
			}
			++wakes;
			return runner.wakeSession(tid, write);
		},
		broadcastFocusHint: (int from, int to) {},
		persistAddTaskDep: (int parent, int child, ulong id, size_t ordinal) {
			assert(parent == 1 && child == 2 && ordinal == 0);
			batchId = id;
		},
		persistTaskDepResult: (ulong id, int child, string result) {
			assert(id == batchId && child == 2 && result.canFind(report));
		},
		persistRemoveTaskBatch: (ulong id) {
			assert(id == batchId);
			++removals;
		},
		outputPath: (const TaskData*) => "",
		taskProducesCommitOutput: (string projectPath, string taskType) => false,
		systemKeyword: () => "SYSTEM",
		buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
			string[string] vars, string bodyVar, int tid) => CydoMeta.init,
		sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim,
			const(ContentBlock)[] blocks, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
			assert(tid == 1 && blocks.length == 1 && blocks[0].text.canFind(report));
			if (!runner.canWrite(tid, target))
			{
				// Match the app's cancellation and bound a broken next-tick retry loop.
				assert(++cancelled == 1, "Mailbox rescheduled a send to the closed input");
				return resolve(SubmissionOutcome(new SessionSubmissionCancelled("agent input is closed")));
			}
			assert(target !is original);
			++deliveries;
			commit(fixture.task);
			fixture.task.acceptTurn(claim);
			return resolve(SubmissionOutcome());
		},
	));
	runner.host_.persistTaskPaused = (int, bool) {};
	runner.host_.hasLiveBatchOwner = &backend.hasLiveBatchOwner;
	runner.host_.hasOutstandingWork = &backend.hasOutstandingWork;
	runner.host_.pump = &backend.pump;
	runner.host_.unparkMailbox = &backend.unparkMailbox;

	enum recipientResult = "recipient finished before exit";
	TaskStatus[] transitions;
	if (heldResult)
	{
		fixture.task.relationType = "subtask";
		runner.host_.startJsonlWatch = (int tid) {};
		runner.host_.broadcastHistoryOperations = (int tid) {};
		auto transition = runner.host_.transitionTaskFrom;
		runner.host_.transitionTaskFrom = (int tid, TaskStatus[] from, TaskStatus to,
			TaskNotificationChange change) {
			assert(tid == 1);
			if (to == TaskStatus.waiting)
			{
				assert(runner.sessionForTask(tid) is original && original.inputClosed);
				assert(!fixture.task.processQueue.deadPending && fixture.exitCodes.length == 0);
				assert(fixture.task.resultText == recipientResult);
			}
			else
			{
				assert(to == TaskStatus.failed);
				assert(runner.sessionForTask(tid) is null && fixture.exitCodes == [-9]);
			}
			transitions ~= to;
			transition(tid, from, to, change);
			if (to == TaskStatus.failed)
				backend.onTaskTerminal(tid);
		};
	}

	// Register through the real batch registry with an abandoned carrier.
	auto carrier = new ToolCallCancellation;
	carrier.cancel();
	backend.registerBatchAndAwait("1", new RecordingEnricher, [LaunchedTask(2)], carrier).ignoreResult();
	assert(batchId != 0 && backend.hasLiveBatchOwner(2));
	assert(runner.pauseTask(1) is null && original.frozen);
	final switch (path)
	{
	case HeldClosedInput.memoryReap:
		fixture.exit();
		break;
	case HeldClosedInput.stdinDisconnect:
		original.beginEnding(EndingCause.lost);
		break;
	case HeldClosedInput.heldResult:
		original.result(false, recipientResult);
		fixture.exit(false);
		break;
	}

	void assertReleasePending()
	{
		assert(runner.sessionForTask(1) is original && original.inputClosed);
		assert(!fixture.task.ending && !fixture.task.processQueue.deadPending
			&& fixture.task.turns.quiescent && fixture.exitCodes.length == 0);
	}
	assertReleasePending();

	fixture.tasks[2].status = TaskStatus.completed;
	fixture.tasks[2].resultText = report;
	assert(backend.recordChildTerminal(2));
	drainNextTicks();
	assert(wakes == 0 && cancelled == 0 && deliveries == 0 && removals == 0);
	assert(backend.mailbox(1).events.length == 1);

	assert(runner.unpauseTask(1) is null && !fixture.task.paused && !original.frozen);
	assertReleasePending();
	if (heldResult)
		assert(fixture.task.status == TaskStatus.active && transitions.length == 0);
	else
	{
		const admitted = backend.pump(1);
		assert(!admitted && cancelled == 0, "Mailbox admitted a wake before the ending callback");
	}
	drainNextTicks();
	assert(cancelled == 0);
	if (path == HeldClosedInput.stdinDisconnect)
	{
		assert(fixture.task.ending && fixture.exitCodes.length == 0);
		assert(wakes == 0 && deliveries == 0 && removals == 0);
		assert(backend.mailbox(1).events.length == 1);
		fixture.exit();
	}

	assert(fixture.exitCodes == [-9]);
	if (heldResult)
	{
		assert(transitions == [TaskStatus.waiting, TaskStatus.failed] && fixture.task.status == TaskStatus.failed);
		assert(fixture.task.memoryKillResumes == 0 && fixture.nudges.length == 0);
	}
	else
		assert(fixture.task.memoryKillResumes == 1);
	assert(wakes == 1 && deliveries == 1 && removals == 1,
		"Queued batch must be delivered and retired after the old session exits");
	assert(runner.sessionForTask(1) is fixture.agent.sessions[1]);
	assert(!backend.hasOutstandingWork(1));
}

@("A completed batch waits for Unpause and recovery after held reap closes input")
unittest
{
	assertHeldClosedInputBatch(HeldClosedInput.memoryReap);
}

@("A completed batch waits for exit after a held stdin disconnect")
unittest
{
	assertHeldClosedInputBatch(HeldClosedInput.stdinDisconnect);
}

@("A held result leaves a recipient waiting for its batch until an unexpected exit")
unittest
{
	assertHeldClosedInputBatch(HeldClosedInput.heldResult);
}

@("A pending exit settles after a history cache reload")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "disk-cache-reload", true, true, false, 0,
		false, false, false, deferredScan: true, staleMode: "cache-reload");
}

@("A deferred Git probe keeps the clean exit's shared temporary baseline")
unittest
{
	auto gitEnv = testGitEnvironment();
	assertYieldGateRunnerCase(gitEnv, "exit-deferred-git-baseline", true, true, false, 0,
		false, false, false, deferGitProbe: true);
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
		catalogChanged: (int tid) {},
		unparkMailbox: (int) {},
		broadcastHistoryOperations: (int) {},
		sendSystemRestartNudge: (int tid, AgentSession target, TurnClaim claim, bool retry) {
			++nudges;
			return delivery.sendSystemRestartNudge(tid, target, claim, retry);
		},
	));
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Dead));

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

	import cydo.workflow.sessions.task_runner : CodexForkSourceOperation;
	auto operation = new CodexForkSourceOperation(ProcessLaunch.init);
	runner.registerForkSourceOperation(1, operation);
	expectRejection(runner.resumeTask(1));
	drainNextTicks();
	assert(cast(TaskWakeFailed) rejected && task.status == TaskStatus.active);
	operation.closeStdin();

	auto session = new YieldGateTestSession;
	static assert(!__traits(compiles, runner.sessions_[1] = session));
	static assert(!__traits(compiles, runner.pendingExits_.clear()));
	runner.mapTestSession(1, session, new ClaudeCodeAgent);
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(1), ProcessState.Alive));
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
		projectRepo: path => ProjectRepoResolution(path, false),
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

	foreach (mode; ["unparked", "parked", "replacement refuses", "active turn",
		"paused waiting", "paused active"])
	{
		auto scratch = TestDir("memory-exit");
		auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.waiting);
		auto runner = fixture.runner;
		auto original = runner.sessionForTask(1);
		const paused = mode == "paused waiting" || mode == "paused active";
		const active = mode == "active turn" || mode == "paused active";
		int removals;
		runner.host_.persistTaskPaused = (int, bool) {};
		fixture.tasks[2] = TaskData(2, "local", "");
		fixture.tasks[2].status = TaskStatus.completed;
		enum report = "queued child report";
		string[] attempts;
		string[] refusals;
		bool delivered;
		auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: (int tid) => tid in fixture.tasks,
			sessionForTask: &runner.sessionForTask,
			loadTaskDeps: () => [PersistedBatch(1, 1, [2], [toJson(TaskResult(summary: report))])],
			loadQuestions: () => cast(QuestionRecord[]) null,
			shuttingDown: () => false,
			wakeSession: (int tid, TaskWakeWrite write) => runner.wakeSession(tid, write),
			appendAndBroadcastRecoveryDeliveryDiagnostic: (int tid, string subject, string error) {
				assert(tid == 1);
				refusals ~= error;
			},
			broadcastFocusHint: (int from, int to) {},
			persistRemoveTaskBatch: (ulong batchId) { assert(batchId == 1); ++removals; },
			systemKeyword: () => "SYSTEM",
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
				string[string] vars, string bodyVar, int tid) => CydoMeta.init,
			sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim,
				const(ContentBlock)[] blocks, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
				assert(tid == 1 && target is runner.sessionForTask(tid));
				assert(blocks.length == 1 && nonce == "batch:1" && blocks[0].text.canFind(report));
				auto isOriginal = target is original;
				auto label = isOriginal ? "original" : "replacement";
				attempts ~= label;
				if (isOriginal || mode == "replacement refuses")
					return resolve(SubmissionOutcome(new Exception(label ~ " refused")));
				delivered = true;
				commit(fixture.task);
				fixture.task.acceptTurn(claim);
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

		if (active)
		{
			auto userClaim = runner.claimTurn(1, TurnPurpose.mainWork);
			runner.wakeSession(1, (AgentSession target) {
				assert(target is original);
				fixture.task.acceptTurn(userClaim);
				return resolve();
			}).ignoreResult();
			drainNextTicks();
			fixture.agent.sessions[0].emit(TranslatedEvent(`{"type":"turn/working"}`, null));
			assert(fixture.task.status == TaskStatus.active && fixture.task.turns.busy);
		}

		if (paused)
			assert(runner.pauseTask(1) is null && fixture.agent.sessions[0].frozen);
		fixture.pendingQuestion = true;
		const statusBeforeDeath = fixture.task.status;
		fixture.exit();
		if (paused)
		{
			assert(fixture.task.paused && fixture.task.status == statusBeforeDeath
				&& runner.sessionForTask(1) is original && backend.hasOutstandingWork(1));
			assert(original.inputClosed && fixture.task.turns.quiescent == !active);
			assert(fixture.exitCodes.length == 0);
			assert(fixture.task.memoryKillResumes == 0 && fixture.pendingQuestion);
			assert(fixture.diagnostics.length == 0 && fixture.heldReapSubjects == [heldReapNotice] && fixture.nudges.length == 0);
			assert(runner.unpauseTask(1) is null);
			drainNextTicks();
			assert(fixture.exitCodes == [-9] && fixture.heldReapSubjects == [heldReapNotice]);
		}
		assert(fixture.task.memoryKillResumes == 1 && fixture.agent.sessions.length == 2);
		if (active)
		{
			assert(fixture.nudges.length == 1 && fixture.task.turns.busy);
			assert(attempts == ["original"] && !delivered);
			runner.host_.startJsonlWatch = (int tid) {};
			runner.host_.broadcastHistoryOperations = (int tid) {};
			fixture.agent.sessions[1].emit(TranslatedEvent(`{"type":"turn/result","result":"Recovered"}`, null));
			drainNextTicks();
		}
		else
			{
			assert(fixture.nudges.length == 0 && fixture.diagnostics.length == 1);
			assert(fixture.diagnostics[$-1].canFind("resumed automatically (1 of"));
		}
		assert(attempts == (mode == "unparked" ? ["replacement"] : ["original", "replacement"]));
		if (paused)
			assert(removals == 1 && !backend.hasOutstandingWork(1));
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

@("Unpause processes a held memory exit at the recovery limit")
unittest
{
	import std.algorithm : canFind;

	auto scratch = TestDir("paused-memory-limit");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto runner = fixture.runner;
	auto original = fixture.agent.sessions[0];
	runner.host_.persistTaskPaused = (int, bool) {};
	fixture.task.memoryKillResumes = maxMemoryKillResumes;
	assert(runner.pauseTask(1) is null);
	fixture.exit();
	assert(fixture.task.paused && fixture.task.status == TaskStatus.active);
	assert(runner.sessionForTask(1) is original && fixture.diagnostics.length == 0 && fixture.heldReapSubjects == [heldReapNotice]);
	assert(fixture.terminalResults.length == 0);

	assert(runner.unpauseTask(1) is null);
	drainNextTicks();
	assert(!fixture.task.paused && fixture.task.status == TaskStatus.failed);
	assert(runner.sessionForTask(1) is null && fixture.agent.sessions.length == 1);
	assert(fixture.task.memoryKillResumes == maxMemoryKillResumes && fixture.nudges.length == 0);
	assert(fixture.terminalResults.length == 1);
	assert(fixture.diagnostics.length == 1 && fixture.diagnostics[0].canFind("resume limit"));
	assert(fixture.heldReapSubjects == [heldReapNotice]);
}

@("Kill releases a paused, already reaped session as a user kill")
unittest
{
	auto scratch = TestDir("kill-held-memory-exit");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto runner = fixture.runner;
	auto original = fixture.agent.sessions[0];
	bool[] persistedPause;
	runner.host_.persistTaskPaused = (int, bool paused) { persistedPause ~= paused; };
	assert(runner.pauseTask(1) is null);
	fixture.exit();
	assert(fixture.task.paused && original.frozen && !original.canKill);
	assert(runner.sessionForTask(1) is original && !fixture.task.ending && runner.taskCanKill(1));
	assert(fixture.heldReapSubjects == [heldReapNotice] && fixture.exitCodes.length == 0);

	runner.killTask(1, true);
	drainNextTicks();
	assert(!fixture.task.paused && !original.frozen && persistedPause == [true, false]);
	assert(fixture.task.wasKilledByUser && fixture.task.sessionKilled && fixture.task.status == TaskStatus.failed);
	assert(runner.sessionForTask(1) is null && fixture.agent.sessions.length == 1);
	assert(fixture.task.memoryKillResumes == 0 && fixture.nudges.length == 0
		&& fixture.diagnostics.length == 0 && fixture.heldReapSubjects == [heldReapNotice]);
	assert(fixture.terminalResults.length == 1 && fixture.exitCodes == [-9]);
}

@("Pause gates batch delivery until Unpause or Kill and refuses an already queued wake")
unittest
{
	import cydo.domain.tasks.lifecycle : TaskLifecycle;
	import cydo.domain.storage.persistence : PersistedBatch, QuestionRecord;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind;
	import cydo.mcp.payloads : TaskResult;
	import cydo.workflow.tools.backend : WorkflowToolsBackend, WorkflowToolsHost;
	import std.algorithm : canFind;

	enum Release { unpause, admittedFirst, kill }
	foreach (release; [Release.unpause, Release.admittedFirst, Release.kill])
	{
		auto parent = TaskData(1, "local", "");
		parent.status = TaskStatus.waiting;
		parent.firstSubmissionAccepted = true;
		auto child = TaskData(2, "local", "");
		child.status = TaskStatus.completed;
		auto session = new YieldGateTestSession;
		WorkflowToolsBackend backend;
		bool[] persisted;
		auto lifecycle = TaskLifecycle(
			getTask: (int tid) => &parent,
			persistStatus: (int tid, string status, string result, string failureText) {},

			onTaskTerminal: (int tid) { backend.onTaskTerminal(tid); },
		);
		auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int tid) => &parent,
			transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange change) {
				lifecycle.transitionTask(tid, from, to, change);
			},
			recordChildTerminal: (int tid) => backend.recordChildTerminal(tid),
			persistTaskPaused: (int tid, bool paused) { persisted ~= paused; },
			pauseUnavailableReason: () => "systemd user service required",
			catalogChanged: (int tid) {},
			hasOutstandingWork: (int tid) => backend.hasOutstandingWork(tid),
			pump: (int tid) => backend.pump(tid),
		));
		int starts;
		parent.installProcessQueue(new TaskProcessQueue((ProcessState state) {
			assert(state == ProcessState.Alive && !parent.paused);
			starts++;
			runner.mapTestSession(1, session, new ClaudeCodeAgent);
			return resolve(state);
		}));
		int diagnostics;
		int deliveries;
		int removals;
		enum report = "queued child report";
		backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: (int tid) => tid == 1 ? &parent : &child,
			sessionForTask: &runner.sessionForTask,
			loadTaskDeps: () => [PersistedBatch(1, 1, [2], [toJson(TaskResult(summary: report))])],
			loadQuestions: () => cast(QuestionRecord[]) null,
			shuttingDown: () => false,
			wakeSession: (int tid, TaskWakeWrite write) {
				return runner.wakeSession(tid, write);
			},
			appendAndBroadcastRecoveryDeliveryDiagnostic: (int tid, string subject, string error) {
				diagnostics++;
			},
			broadcastFocusHint: (int from, int to) {},
			persistRemoveTaskBatch: (ulong batchId) {
				assert(batchId == 1);
				removals++;
			},
			systemKeyword: () => "SYSTEM",
			buildKnownSystemMessageMeta: (KnownSystemMessageKind kind, string subject,
				string[string] vars, string bodyVar, int tid) => CydoMeta.init,
			sendPreparedKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim,
				const(ContentBlock)[] blocks, const(CydoMeta)[] meta, string nonce, void delegate(TaskData*) commit) {
				assert(tid == 1 && target is session);
				assert(blocks.length == 1 && nonce == "batch:1" && blocks[0].text.canFind(report));
				deliveries++;
				commit(&parent);
				parent.acceptTurn(claim);
				return resolve(SubmissionOutcome());
			},
		));
		if (release != Release.admittedFirst)
			assert(runner.pauseTask(1) is null && parent.paused);
		backend.rebuildWaits();
		assert(backend.hasOutstandingWork(1));
		if (release == Release.admittedFirst)
		{
			assert(backend.pump(1) && parent.processQueue.alivePending && starts == 0);
			assert(runner.pauseTask(1) == "Task is starting" && !parent.paused && persisted.length == 0);
			drainNextTicks();
			assert(starts == 1 && deliveries == 1 && diagnostics == 0 && removals == 1);
			continue;
		}
		assert(!backend.pump(1));
		drainNextTicks();
		assert(parent.turns.quiescent && starts == 0 && diagnostics == 0 && removals == 0);

		// Releasing the dormant gate must allow delivery without a new mailbox push.
		if (release == Release.kill)
		{
			assert(runner.killTask(1, true) is null);
			assert(parent.status == TaskStatus.failed && parent.resultText == "" && parent.failureText == "Killed by the user");
			assert(runner.sessionForTask(1) is null && starts == 0 && deliveries == 0 && removals == 0);
		}
		else
			assert(runner.unpauseTask(1) is null);
		assert(!parent.paused);
		assert(persisted == [true, false]);
		drainNextTicks();
		assert(starts == 1 && deliveries == 1 && diagnostics == 0 && removals == 1);
		assert(!backend.hasOutstandingWork(1) && runner.sessionForTask(1) is session);
	}
}

@("Independent probe: first-turn failure survives a successor or attributed memory exit")
unittest
{
	auto gitEnv = testGitEnvironment();
	string[] observations;
	foreach (mode; [FirstFailureProbe.control, FirstFailureProbe.openSuccessor, FirstFailureProbe.memoryExit])
		assertYieldGateRunnerCase(gitEnv, "first-failure-" ~ mode.to!string, true, true, false,
			0, false, false, false, firstFailure: mode, observations: &observations);
	assert(observations[0] == "failed:1 failed:1:first report 0", observations[0]);
	assert(observations[1] == observations[0] && observations[2] == observations[0],
		observations.to!string);
}

@("Unpause handles an unexpected held exit")
unittest
{
	auto scratch = TestDir("unpause-unexpected-exit");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto runner = fixture.runner;
	auto session = fixture.agent.sessions[0];
	runner.host_.persistTaskPaused = (int, bool) {};
	assert(runner.pauseTask(1) is null);
	fixture.exit(false);
	assert(fixture.task.paused && fixture.task.status == TaskStatus.active && !fixture.task.ending);
	assert(runner.sessionForTask(1) is session && !session.canKill);
	assert(fixture.diagnostics.length == 0 && fixture.heldReapSubjects == [heldReapNotice] && fixture.terminalResults.length == 0);

	assert(runner.unpauseTask(1) is null);
	assert(!fixture.task.paused && runner.sessionForTask(1) is session);
	drainNextTicks();
	assert(runner.sessionForTask(1) is null && fixture.agent.sessions.length == 1);
	assert(fixture.task.status == TaskStatus.failed
		&& fixture.terminalResults == [""] && fixture.terminalFailures == ["Process exited unexpectedly"]);
}

@("Shutdown releases held output without settling or clearing Pause")
unittest
{
	auto scratch = TestDir("shutdown-held-output");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto runner = fixture.runner;
	auto session = fixture.agent.sessions[0];
	bool[] persistedPause;
	string[] enteredResults;
	runner.outputEnteredForTest = (int tid, TranslatedEvent event) {
		assert(tid == 1);
		auto json = parseJSON(event.translated);
		if (json["type"].str == "turn/result")
			enteredResults ~= json["result"].str;
	};
	runner.host_.persistTaskPaused = (int, bool paused) { persistedPause ~= paused; };
	runner.host_.broadcastTask = (int, TranslatedEvent) {
		assert(false, "Held output must not be broadcast during shutdown");
	};

	assert(runner.pauseTask(1) is null);
	session.result(true, "held during shutdown");
	assert(enteredResults.length == 0);
	fixture.shuttingDown = true;
	runner.shutdownSessions();
	drainNextTicks();
	assert(enteredResults == ["held during shutdown"]);
	assert(session.endModes == [EndMode.terminate] && !session.frozen);
	session.exit(-15);
	drainNextTicks();

	assert(fixture.task.paused && persistedPause == [true]);
	assert(fixture.task.status == TaskStatus.active && !fixture.task.hadTurnResult);
	assert(fixture.terminalResults.length == 0 && runner.sessionForTask(1) is null);
}

@("Graceful shutdown publishes Kill as unavailable for a thawed session and preserves Pause")
unittest
{
	auto scratch = TestDir("shutdown-paused-kill-offer");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto runner = fixture.runner;
	auto session = fixture.agent.sessions[0];
	bool[] persistedPause;
	runner.host_.persistTaskPaused = (int tid, bool paused) {
		assert(tid == 1);
		persistedPause ~= paused;
	};
	assert(runner.pauseTask(1) is null && session.frozen);

	bool publishedBeforeUnmapping;
	runner.host_.catalogChanged = (int tid) {
		if (runner.sessionForTask(tid) is session && !session.frozen)
		{
			assert(fixture.task.ending && fixture.task.paused);
			auto plan = runner.killPlan(tid, true);
			assert(plan.action == TaskSessionRunner.KillAction.none && !plan.clearsPause);
			assert(!runner.taskCanKill(tid));
			publishedBeforeUnmapping = true;
		}
	};

	fixture.shuttingDown = true;
	runner.shutdownSessions();
	drainNextTicks();
	assert(session.endModes == [EndMode.terminate] && publishedBeforeUnmapping);
	session.exit(-15);
	drainNextTicks();
	assert(runner.sessionForTask(1) is null);
	assert(fixture.task.paused && persistedPause == [true]);
}

@("Unpause settles a local claim rejection before delivering held output")
unittest
{
	auto scratch = TestDir("unpause-idle-before-output");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto runner = fixture.runner;
	auto session = fixture.agent.sessions[0];
	runner.host_.persistTaskPaused = (int, bool) {};
	runner.host_.startJsonlWatch = (int) {};
	runner.host_.broadcastHistoryOperations = (int) {};
	bool idleSettled, receivedResult;
	runner.host_.persistYieldedOutcome = (int, string) { idleSettled = true; };
	runner.host_.broadcastTask = (int, TranslatedEvent event) {
		if (parseJSON(event.translated)["type"].str == "turn/result")
		{
			assert(idleSettled);
			receivedResult = true;
		}
	};

	assert(runner.pauseTask(1) is null);
	auto claim = runner.claimTurn(1, TurnPurpose.mainWork);
	runner.settleClaim(1, claim, SubmissionOutcome(new Exception("local rejection")));
	drainNextTicks();
	assert(fixture.task.turns.quiescent && !idleSettled && session.endModes.length == 0);
	session.result(false, "held until idle follow-up");

	assert(runner.unpauseTask(1) is null && idleSettled && !receivedResult);
	drainNextTicks();
	assert(receivedResult);
	fixture.shuttingDown = true;
	session.exit(0);
	drainNextTicks();
	assert(runner.sessionForTask(1) is null);
}

@("A turn result that bypasses the hold is rejected while paused")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto scratch = TestDir("paused-output-invariant");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.active);
	auto runner = fixture.runner;
	auto session = fixture.agent.sessions[0];
	runner.host_.persistTaskPaused = (int, bool) {};
	runner.host_.startJsonlWatch = (int) {};
	runner.host_.broadcastHistoryOperations = (int) {};
	assert(runner.pauseTask(1) is null);

	assertThrown!AssertError(session.bypassHold(
		TranslatedEvent(`{"type":"turn/result","result":"escaped the hold"}`, null)));
	assert(!fixture.task.hadTurnResult && fixture.terminalResults.length == 0);
	fixture.shuttingDown = true;
	runner.shutdownSessions();
	drainNextTicks();
	session.exit(-15);
	drainNextTicks();
}

private enum IdleWaitScenario
{
	endNow, kill, lost, exited, refusedUndo, memoryKill, pendingClaim, progress, reset,
}

private void testIdleWaitLifecycle(IdleWaitScenario scenario)
{
	import ae.sys.data : Data;
	import cydo.agent.contract : HistoryAccess;
	import cydo.agent.session : EndingCause;
	import cydo.domain.storage.persistence : PersistedBatch, QuestionRecord;
	import cydo.domain.tasks.model : Watermark;
	import cydo.domain.tasks.history_operations : NativeSessionState;
	import cydo.protocol : CarrierWait, CydoTaskWaitingEvent, ErrorMessage, TaskReloadReason, UndoPreviewMessage, WaitingBatch, WsMessage, WsRequestType;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
	import cydo.workflow.sessions.task_runner : HistoryOwner;
	import cydo.workflow.tasks.mutations : TaskMutationServiceHost, makeTestTaskMutationService;
	import cydo.workflow.tools.backend : WorkflowToolsHost;
	import std.file : write;

	auto scratch = TestDir("idle-wait");
	auto fixture = new MemoryExitFixture(scratch.path, TaskStatus.waiting);
	auto runner = fixture.runner;
	auto session = fixture.agent.sessions[0];
	foreach (tid; [2, 3])
		fixture.tasks[tid] = TaskData(tid, "local", scratch.path);
	auto task = fixture.task;
	auto initial = CydoTaskWaitingEvent(waiting: CarrierWait([WaitingBatch(1, [2, 3])]));
	auto progress = CydoTaskWaitingEvent(waiting: CarrierWait([WaitingBatch(1, [3], 1)]));
	enum cleared = CydoTaskWaitingEvent.init;
	CydoTaskWaitingEvent[] events;
	bool endingPublished;
	auto backend = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: (int tid) => tid in fixture.tasks,
		loadTaskDeps: () => [PersistedBatch(1, 1, [2, 3], [null, null])],
		loadQuestions: () => cast(QuestionRecord[]) null,
		shuttingDown: () => false,
		resettleIdle: &runner.resettleIdle,
		taskProducesCommitOutput: (string project, string type) => false,
		persistTaskDepResult: (ulong batchId, int tid, string) {
			assert(batchId == 1 && tid == 2);
		},
		appendTaskWaiting: (int tid, CydoTaskWaitingEvent event) {
			assert(tid == 1);
			events ~= event;
		},
	));
	runner.host_.hasLiveBatchOwner = (int tid) => false;
	runner.host_.hasOutstandingWork = &backend.hasOutstandingWork;
	runner.host_.pump = &backend.pump;
	runner.host_.unparkMailbox = &backend.unparkMailbox;
	runner.host_.catalogChanged = (int tid) {
		assert(tid == 1);
		if (task.ending && !endingPublished)
		{
			assert(events == [initial, cleared], "The wait must clear before publishing ending");
			endingPublished = true;
		}
	};
	task.observeIdleWaitChanges(() => backend.publishTaskWaiting(1));
	task.history.onHistoryReset = () => backend.publishTaskWaiting(1, true);
	backend.rebuildWaits();
	runner.resettleIdle(1);
	drainNextTicks();
	assert(task.turns.idleWaitingOnCydo && events == [initial]);

	void assertRetired()
	{
		assert(!task.turns.idleWaitingOnCydo && events == [initial, cleared]);
	}

	void firstEnd()
	{
		runner.requestTaskEnd(1);
		drainNextTicks();
		assert(task.turns.endRequested && task.turns.idleWaitingOnCydo);
		assert(!runner.sessionEnding(1) && events == [initial]);
	}

	final switch (scenario)
	{
	case IdleWaitScenario.endNow:
		firstEnd();
		runner.requestTaskEnd(1);
		assert(runner.sessionEnding(1));
		assertRetired();
		drainNextTicks();
		assert(endingPublished && runner.sessionForTask(1) is session);
		session.exit(0);
		break;
	case IdleWaitScenario.kill:
		session.killable = true;
		runner.killTask(1, true);
		assert(runner.sessionEnding(1) && runner.sessionForTask(1) is session);
		assertRetired();
		session.beginEnding(EndingCause.exited);
		assert(endingPublished);
		session.exit(-9);
		break;
	case IdleWaitScenario.lost:
	case IdleWaitScenario.exited:
		session.beginEnding(scenario == IdleWaitScenario.lost ? EndingCause.lost : EndingCause.exited);
		assert(endingPublished && runner.sessionForTask(1) is session);
		assertRetired();
		session.exit(1);
		break;
	case IdleWaitScenario.refusedUndo:
		auto path = buildPath(scratch.path, "history.jsonl");
		enum first = `{"type":"user","uuid":"first","message":{"role":"user","content":"first turn"}}` ~ "\n";
		enum removed = `{"type":"user","uuid":"removed","message":{"role":"user","content":"undo me"}}` ~ "\n";
		write(path, first ~ removed);
		auto access = HistoryAccess(fixture.agent, task.launch.nativeHistoryProfile, task.agentSessionId, path);
		int reloads;
		string[] replies;
		auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: (int tid) => tid in fixture.tasks,
		));
		auto service = makeTestTaskMutationService(TaskMutationServiceHost(
			getTask: (int tid) => tid in fixture.tasks,
			sessionForTask: &runner.sessionForTask,
			historyOwner: (int tid) => HistoryOwner.unbound,
			nativeSessionState: (int tid) => NativeSessionState.liveBusy,
			resolveTaskHistory: (int tid) => TaskHistoryResolution.access(access),
			invalidateJsonlLineage: (int tid) {},
			holdTaskDead: (int tid, Promise!void delegate() granted, EndMode mode) =>
				runner.requestDead(tid, granted, mode),
			readHistorySnapshot: &pipeline.readHistorySnapshot,
			emitTaskReload: (int tid, TaskReloadReason reason, string anchor) {
				assert(tid == 1 && reason == TaskReloadReason.undo && anchor is null);
				++reloads;
				assertRetired();
			},
		));
		auto reply = (Data data) { replies ~= cast(string) data.toGC(); };
		auto request = WsMessage(type: WsRequestType.undo_task, tid: 1, anchor: "removed",
			dry_run: true, revert_conversation: true);
		service.handleUndoTaskMsg(reply, request);
		assert(replies.length == 1);
		request.expected_scope = jsonParse!UndoPreviewMessage(replies[0]).scope_;
		assert(request.expected_scope.length);
		request.dry_run = false;
		replies = null;
		service.handleUndoTaskMsg(reply, request);
		assertRetired();
		drainNextTicks();
		assert(endingPublished && reloads == 0);
		auto generation = task.history.generation;
		write(path, first);
		session.exit(0);
		drainNextTicks();
		assert(reloads == 1 && task.history.generation > generation);
		assert(replies.length == 1 && jsonParse!ErrorMessage(replies[0]).message == "UUID not found in task history");
		assertRetired();
		return;
	case IdleWaitScenario.memoryKill:
	case IdleWaitScenario.pendingClaim:
		auto claim = scenario == IdleWaitScenario.pendingClaim
			? runner.claimTurn(1, TurnPurpose.userWork) : null;
		session.beginEnding(EndingCause.exited);
		assert(endingPublished);
		assertRetired();
		fixture.exit();
		assert(task.memoryKillResumes == 1 && fixture.agent.sessions.length == 2);
		if (claim is null)
			assert(task.turns.idleWaitingOnCydo && events == [initial, cleared, initial]);
		else
		{
			assert(!claim.accepted && task.turns.busy);
			assertRetired();
		}
		return;
	case IdleWaitScenario.progress:
		firstEnd();
		fixture.tasks[2].status = TaskStatus.completed;
		fixture.tasks[2].resultText = "finished";
		assert(backend.recordChildTerminal(2));
		drainNextTicks();
		assert(task.turns.idleWaitingOnCydo && task.turns.endRequested);
		assert(events == [initial, progress]);
		return;
	case IdleWaitScenario.reset:
		task.history.reset(Watermark.none());
		assert(task.turns.idleWaitingOnCydo && events == [initial, initial]);
		return;
	}

	drainNextTicks();
	assert(runner.sessionForTask(1) is null);
	task.history.reset(Watermark.none());
	assertRetired();
}

@("End now clears the idle wait before publishing ending or exiting")
unittest { testIdleWaitLifecycle(IdleWaitScenario.endNow); }

@("Kill clears the idle wait before the process exits")
unittest { testIdleWaitLifecycle(IdleWaitScenario.kill); }

@("Transport loss clears the idle wait before the process exits")
unittest { testIdleWaitLifecycle(IdleWaitScenario.lost); }

@("Independent session ending clears the idle wait before detach")
unittest { testIdleWaitLifecycle(IdleWaitScenario.exited); }

@("A refused fallback undo cannot restore the retired idle wait")
unittest { testIdleWaitLifecycle(IdleWaitScenario.refusedUndo); }

@("Memory recovery restores the idle wait for outstanding child results")
unittest { testIdleWaitLifecycle(IdleWaitScenario.memoryKill); }

@("Memory recovery with a pending claim does not restore an idle wait")
unittest { testIdleWaitLifecycle(IdleWaitScenario.pendingClaim); }

@("Held End and child progress publish no intermediate idle wait clear")
unittest { testIdleWaitLifecycle(IdleWaitScenario.progress); }

@("An in-place history reset re-emits the idle wait once")
unittest { testIdleWaitLifecycle(IdleWaitScenario.reset); }

@("Kill cancels a queued Alive wake before it creates a session")
unittest
{
	foreach (status; [TaskStatus.active, TaskStatus.waiting])
	{
		auto task = TaskData(1, "local", "");
		task.status = status;
		int terminalCalls;
		auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
			getTask: (int tid) => &task,
			shuttingDown: delegate bool() { assert(false, "A superseded wake must never start a session"); },
			transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange change) {
				assert(from.canFind(task.status));
				task.status = to;
			},
			catalogChanged: (int tid) {},
			recordChildTerminal: (int tid) {
				assert(tid == task.tid && task.status == TaskStatus.failed);
				++terminalCalls;
				return true;
			},
		));
		task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(task.tid)));
		Exception rejected;
		runner.wakeSession(task.tid, delegate Promise!void(AgentSession session) {
			assert(false, "The killed wake must never write");
		}).then(() { assert(false, "The killed wake must reject"); },
			(Exception error) { rejected = error; }).ignoreResult();

		assert(task.processQueue.alivePending && runner.sessionForTask(task.tid) is null);
		assert(runner.killPlan(task.tid, true).action == TaskSessionRunner.KillAction.failWithoutProcess);
		assert(runner.taskCanKill(task.tid));
		assert(runner.killTask(task.tid, true) is null);
		drainNextTicks();
		assert(cast(SessionSubmissionCancelled) rejected);
		assert(runner.sessionForTask(task.tid) is null && !task.processQueue.alivePending);
		assert(task.status == TaskStatus.failed && terminalCalls == 1);
		assert(!runner.taskCanKill(task.tid));
	}
}

@("Kill fails a session-less waiting task")
unittest
{
	auto task = TaskData(1, "local", "");
	task.status = TaskStatus.waiting;
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(
		getTask: (int tid) => &task,
		transitionTaskFrom: (int tid, TaskStatus[] from, TaskStatus to, TaskNotificationChange change) {
			assert(from.canFind(task.status));
			task.status = to;
		},
		recordChildTerminal: (int tid) => false,
		catalogChanged: (int tid) {},
	));
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(task.tid)));

	assert(runner.taskCanKill(task.tid));
	assert(runner.killTask(task.tid, true) is null);
	drainNextTicks();
	assert(task.status == TaskStatus.failed && task.resultText == "" && task.failureText == "Killed by the user");
	assert(!runner.taskCanKill(task.tid));
}

@("Kill is unavailable for session-less drafts, terminal tasks and virtual rows")
unittest
{
	import cydo.agent.contract : TaskResource;
	import cydo.protocol : TaskResourceKind;

	auto task = TaskData(1, "local", "");
	auto runner = makeTestTaskSessionRunner(TaskSessionRunnerHost(getTask: (int tid) => &task));
	foreach (status; [TaskStatus.pending, TaskStatus.completed, TaskStatus.failed, TaskStatus.importable])
	{
		task.status = status;
		assert(runner.killPlan(task.tid, true).action == TaskSessionRunner.KillAction.none);
		assert(!runner.taskCanKill(task.tid), status.to!string);
	}
	task.status = TaskStatus.pending;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(task.tid)));
	runner.resumeTask(task.tid).ignoreResult();
	assert(task.processQueue.alivePending && !runner.taskCanKill(task.tid));
	assert(runner.killPlan(task.tid, true).action == TaskSessionRunner.KillAction.none);
	runner.requestDead(task.tid).ignoreResult();
	drainNextTicks();

	task.status = TaskStatus.active;
	task.resource = TaskResource(TaskResourceKind.codex_thread, "native-child");
	assert(!runner.taskCanKill(task.tid));
}

@("Kill terminates a mapped startup and a zero exit still fails the task")
unittest
{
	foreach (status; [TaskStatus.active, TaskStatus.completed])
	foreach (hasBatchOwner; [false, true])
	{
		auto scratch = TestDir("kill-mapped-startup");
		auto fixture = new MemoryExitFixture(scratch.path, status);
		auto runner = fixture.runner;
		auto task = fixture.task;
		auto session = fixture.agent.sessions[0];
		runner.host_.hasLiveBatchOwner = (int tid) => hasBatchOwner;
		runner.host_.finalizeCompletedSubTask = delegate bool(int tid) {
			assert(false, "A killed child must never finalize as completed");
		};
		bool[] publishedKillCapabilities;
		runner.host_.catalogChanged = (int tid) { publishedKillCapabilities ~= runner.taskCanKill(tid); };

		assert(task.status == status);
		assert(!session.canKill && !session.inputClosed && runner.taskCanKill(task.tid));
		assert(runner.killTask(task.tid, true) is null);
		drainNextTicks();
		assert(session.endModes == [EndMode.terminate]);
		assert(runner.sessionForTask(task.tid) is session && !runner.taskCanKill(task.tid));
		assert(publishedKillCapabilities.length > 0 && !publishedKillCapabilities[$ - 1]);

		session.exit(0);
		drainNextTicks();
		assert(fixture.exitCodes == [0] && task.status == TaskStatus.failed);
		assert(fixture.terminalResults.length == 1 && runner.sessionForTask(task.tid) is null);
		assert(!runner.taskCanKill(task.tid));
	}
}
