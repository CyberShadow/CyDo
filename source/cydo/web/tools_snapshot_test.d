module cydo.web.tools_snapshot_test;

version (unittest):

import core.time : Duration;

import ae.utils.promise : Promise, resolve;

import cydo.agent.session : AgentSession, SubmissionOutcome;
import cydo.domain.storage.persistence : QuestionRecord, QuestionState;
import cydo.domain.tasks.model : ProcessState, TaskData, TaskProcessQueue, TaskStatus, TaskWakeWrite, TurnClaim, TurnPurpose;
import cydo.foundation.system.known_messages : KnownSystemMessageKind;
import cydo.foundation.testing : TestDir, drainNextTicks;
import cydo.mcp : McpResult;
import cydo.protocol : ContentBlock, TaskCapabilities;
import cydo.workflow.batch.registry : BatchHandle;
import cydo.workflow.mailbox : MailboxEvent;
import cydo.workflow.sessions.task_runner : TaskSessionRunnerHost;
import cydo.workflow.tools.backend : BatchInvariantFixture, PermissionQueueTest, RestartRoutingTestRunner;

@("the processing dot follows pending and accepted work through a permission prompt")
unittest
{
	import cydo.web.snapshots : buildTaskEntry;

	auto test = new PermissionQueueTest(Duration.zero, false);
	bool processing() { return buildTaskEntry(test.task, 0, true, false, test.task.projectPath, null, null, false, 0, TaskCapabilities.init).isProcessing; }

	assert(!processing());
	auto claim = test.task.turns.claim(TurnPurpose.mainWork);
	assert(processing());
	test.task.turns.accept(claim);
	test.request("first");
	drainNextTicks();
	assert(test.shown == ["first"] && !processing());

	test.respond("first");
	drainNextTicks();
	assert("first" in test.decisions && processing());
	test.task.turns.closeTurnForTest();
	assert(!processing());
}

unittest
{
		import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;
	import cydo.web.snapshots : buildTaskEntry;

	foreach (kind; ["wake", "same session", "replacement", "failure"])
	{
		auto batchScratch = TestDir("bi");
		auto f = new BatchInvariantFixture(batchScratch.path);
		auto task = &f.tasks[1];
		task.status = TaskStatus.active;
		auto backend = f.makeBackend();
		MailboxEvent event;
		BatchHandle batch;
		if (kind == "replacement")
		{
			string error;
			assert(backend.batchRegistry_.create(1, [2], batch, error), error);
			assert(backend.batchRegistry_.recordChildDone(batch, 0, 2, McpResult("child result")));
			event = MailboxEvent(MailboxEvent.Kind.batch, batch.batchId);
		}
		else
		{
			backend.questions_[1] = QuestionRecord(1, 1, 2, "asked", "answered", QuestionState.answered);
			event = MailboxEvent(MailboxEvent.Kind.answer, 0, 1);
		}
		backend.mailbox(1).push(event);
		void delegate(int) replyThenExit;
		auto original = makeCodexSubmissionSessionForTest(1, replyThenExit);
		auto replacement = makeCodexSubmissionSessionForTest(1, replyThenExit);
		auto bound = cast(AgentSession) original;
		auto sendGate = new Promise!SubmissionOutcome;
		AgentSession[] sends;
		backend.host_.wakeSession = (int tid, TaskWakeWrite write) => resolve().then(() => write(bound));
		backend.host_.sendPreparedKnownSystemMessage =
			(int tid, AgentSession target, TurnClaim claim, const(ContentBlock)[] blocks, string meta, string nonce, void delegate(TaskData*) commit) {
				sends ~= target;
				if (kind != "wake" && target is original)
					return sendGate;
				if (commit !is null) commit(task);
				task.turns.accept(claim);
				return resolve(SubmissionOutcome());
			};
		auto launch = new Promise!ProcessState;
		if (kind == "wake")
		{
			auto runner = new RestartRoutingTestRunner(TaskSessionRunnerHost(getTask: (int tid) => task));
			task.processQueue = new TaskProcessQueue(
				(ProcessState goal) => goal == ProcessState.Alive ? launch : resolve(goal),
				ProcessState.Dead);
			backend.host_.wakeSession = (int tid, TaskWakeWrite write) => runner.wakeSession(tid, write);
		}

		assert(backend.pump(1) && task.turns.busy && !task.turns.turnOpen);
		assert(buildTaskEntry(*task, 0, true, false, task.projectPath, null, null, false, 0, TaskCapabilities.init).isProcessing);
		drainNextTicks();
		if (kind == "wake")
		{
			int initialFailures;
			backend.submitInitialTaskMessage(1, KnownSystemMessageKind.taskPrompt, "prompt", null,
				null, (Exception) { ++initialFailures; });
			task.processQueue.requestDead().ignoreResult();
			launch.fulfill(ProcessState.Alive);
			drainNextTicks();
			assert(initialFailures == 0 && f.sendCalls == 0);
		}
		else
		{
			assert(sends == [original] && backend.mailbox(1).empty);
			if (kind == "replacement")
			{
				bound = replacement;
				backend.onTaskTerminal(1);
				assert(task.turns.busy && !task.turns.turnOpen && sends == [original]);
			}
			else if (kind == "same session")
			{
				task.turns.observeTurn();
			}
			if (kind == "failure")
				sendGate.fulfill(SubmissionOutcome(new Exception("send failed")));
			else
			{
				auto queue = new TaskProcessQueue((ProcessState state) => resolve(state));
				queue.requestAlive(() => resolve()).then(
					() { assert(false, "superseded wake should reject"); },
					(Exception e) { sendGate.fulfill(SubmissionOutcome(e)); }).ignoreResult();
				queue.requestDead().ignoreResult();
			}
		}
		drainNextTicks();

		assert(task.turns.turnOpen == (kind != "failure"));
		assert(buildTaskEntry(*task, 0, true, false, task.projectPath, null, null, false, 0, TaskCapabilities.init).isProcessing == task.processing);
		assert(f.recoveryDiagnosticTids.length == (kind == "failure" ? 1 : 0));
		if (kind == "replacement")
			assert(sends == [original, replacement] && backend.mailbox(1).empty
				&& !backend.batchRegistry_.exists(batch));
		else if (kind == "wake")
			assert(sends.length == 1 && backend.mailbox(1).empty);
		else
			assert(backend.mailbox(1).events == [event]);
	}
}

@("A held End remains in the snapshot through the outstanding result's delivery")
unittest
{
	import cydo.domain.tasks.model : TaskData, TaskStatus;
	import cydo.web.snapshots : buildTaskEntry;
	import cydo.workflow.tools.backend : testHeldEndWhileWaiting;

	TaskStatus[] statuses;
	testHeldEndWhileWaiting((ref TaskData task) {
		auto entry = buildTaskEntry(task, 0, true, false, task.projectPath, null, null, false, 0, TaskCapabilities.init);
		assert(entry.end_requested);
		statuses ~= task.status;
	});
	assert(statuses == [TaskStatus.waiting, TaskStatus.active]);
}

@("Worktree archive ancestry is transparent through virtual task rows")
unittest
{
	import std.algorithm.iteration : map;
	import std.file : exists;
	import std.format : format;
	import ae.net.asockets : socketManager;
	import cydo.domain.tasks.model : ArchiveState, taskArchiveState, worktreePathForTaskDir;
	import cydo.foundation.testing : testGitEnvironment;
	import cydo.workflow.workspace.archive_manager : ArchiveQueueFixture;
	import cydo.workflow.workspace.worktree : hasArchiveRef;
	import std.algorithm.searching : canFind;
	import std.algorithm.sorting : sort;
	import std.array : array, join;
	import std.typecons : tuple;
	import cydo.domain.tasks.model : TaskListEntry;
	import cydo.protocol : TaskResourceKind;
	import cydo.web.snapshots : partitionTaskListEntries;

	enum owner = 1;
	enum preUndo = 2;
	enum codexChild = 3;
	enum preUndoFork = 4;
	enum codexChildFork = 5;
	enum forkDescendant = 6;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("am");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(owner);
	fixture.addTask(preUndo, owner, true);
	fixture.addTask(codexChild, owner, true);
	fixture.addTask(preUndoFork, preUndo);
	fixture.addTask(codexChildFork, codexChild);
	fixture.addTask(forkDescendant, codexChildFork);

	string[] mismatches;
	void transition(int tid, bool archived, int[] expectedOps)
	{
		auto previousCount = fixture.plans.length;
		fixture.request(tid, archived);
		socketManager.loop();
		assert(fixture.errors.length == 0);
		assert(fixture.plans.length == previousCount + 1);
		assert(fixture.tasks[tid].archived == archived && !fixture.tasks[tid].archiving);
		assert(fixture.writes[$ - 1] == tuple(tid, archived));

		auto plan = fixture.lastPlan;
		assert(plan.goal == (archived ? ArchiveState.Archived : ArchiveState.Unarchived));
		auto actualOps = plan.ops.map!(op => op.tid).array;
		actualOps.sort();
		if (actualOps != expectedOps)
			mismatches ~= format!"task %d, archived=%s, owner archived=%s, virtual parents archived=[%s, %s]: expected ops %s, got %s"(
				tid, archived, fixture.tasks[owner].archived, fixture.tasks[preUndo].archived, fixture.tasks[codexChild].archived,
				expectedOps, actualOps);
		if (fixture.tasks[tid].virtualResource)
			assert(plan.cleanupTmpPath.length == 0);
		foreach (id, taskDir; fixture.taskDirs)
		{
			auto task = fixture.tasks[id];
			const archived = taskArchiveState(task.archived, task.virtualResource,
				fixture.manager.isEffectivelyArchivedByAncestor(fixture.tasks, id)).effective;
			assert(hasArchiveRef(fixture.repoDir, id) == archived, format!"archive ref for %d"(id));
			assert(exists(worktreePathForTaskDir(taskDir)) != archived, format!"worktree for %d"(id));
		}
		TaskListEntry[] entries;
		foreach (id, task; fixture.tasks)
		{
			auto entry = TaskListEntry(tid: id, parent_tid: task.parentTid, archived: task.archived);
			if (id == preUndo)
				entry.resource_kind = cast(string) TaskResourceKind.claude_pre_undo;
			if (id == codexChild)
				entry.resource_kind = cast(string) TaskResourceKind.codex_thread;
			entries ~= entry;
		}
		foreach (bucket, listed; partitionTaskListEntries(entries))
			foreach (entry; listed)
				if (!fixture.tasks[entry.tid].virtualResource && (bucket == 3) != hasArchiveRef(fixture.repoDir, entry.tid))
					mismatches ~= format!"snapshot and worktree archive state differ for task %d after transitioning task %d to archived=%s"(
						entry.tid, tid, archived);
	}

	auto ownerOps = [owner, preUndoFork, codexChildFork, forkDescendant];
	transition(owner, true, ownerOps);
	foreach (forkTid; [preUndoFork, codexChildFork])
	{
		assert(fixture.manager.isEffectivelyArchivedByAncestor(fixture.tasks, forkTid));
		transition(forkTid, true, []);
		transition(forkTid, false, []);
	}
	transition(owner, false, ownerOps);

	foreach (virtualTid, forkTid; [preUndo: preUndoFork, codexChild: codexChildFork])
	{
		fixture.tasks[forkTid].running = true;
		fixture.pendingBatchParents[forkTid] = owner;
		fixture.pendingResultLookups = null;
		transition(virtualTid, true, []);
		assert(!fixture.pendingResultLookups.canFind(forkTid));
		assert(!fixture.tasks[forkTid].archived);

		auto previousCount = fixture.plans.length;
		fixture.request(owner, true);
		socketManager.loop();
		assert(fixture.errors == [tuple(owner, format!"Cannot archive: task %d is still running"(forkTid))]);
		fixture.errors = null;

		fixture.tasks[forkTid].running = false;
		fixture.request(owner, true);
		socketManager.loop();
		assert(fixture.errors == [
			tuple(owner, format!"Task %d cannot be archived yet: its parent task %d has not received its result."(
				forkTid, owner)),
		]);
		assert(fixture.plans.length == previousCount);
		assert(!fixture.tasks[owner].archived && !fixture.tasks[owner].archiving);
		fixture.errors = null;
		fixture.pendingBatchParents.remove(forkTid);
	}
	foreach (forkTid; [preUndoFork, codexChildFork, forkDescendant])
		assert(!fixture.manager.isEffectivelyArchivedByAncestor(fixture.tasks, forkTid));
	transition(preUndoFork, true, [preUndoFork]);
	transition(preUndoFork, false, [preUndoFork]);
	transition(codexChildFork, true, [codexChildFork, forkDescendant]);
	transition(codexChildFork, false, [codexChildFork, forkDescendant]);
	transition(owner, true, ownerOps);
	transition(owner, false, ownerOps);

	transition(preUndo, false, []);
	transition(codexChild, false, []);

	assert(mismatches.length == 0, mismatches.join("\n"));
}
