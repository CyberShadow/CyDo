module cydo.workflow.tasks.subtask_delivery;

version (unittest) import cydo.foundation.testing : initTestRepo, checkedTestGit, testGitEnvironment, TestDir;

import std.array : join;
import std.conv : to;
import std.exception : enforce;
import std.file : exists;
import std.logger : warningf;
import cydo.foundation.process : executeDetached;
import std.range : retro;
import std.string : splitLines, strip;

import ae.utils.promise : Promise, resolve;

import cydo.agent.session : AgentSession, EndMode, SessionSubmissionCancelled, SubmissionOutcome;
import cydo.domain.tasks.model : TaskData, TaskStatus, TurnClaim, TurnPurpose;
import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.foundation.system.known_messages : KnownSystemMessageKind;
import cydo.mcp.payloads : TaskResult;
import cydo.workflow.workspace.worktree : worktreeBranchName, worktreeBranchTip;

package(cydo):

string renderBatchResults(string[] resultJsons)
{
	auto resultsArray = "[" ~ resultJsons.join(",") ~ "]";
	return "A Task batch completed. Its results are below.\n\n"
		~ "<task_results>\n" ~ resultsArray ~ "\n</task_results>\n\n"
		~ "Continue your work using these results, as you would with a Task tool result.";
}

version (unittest) TaskResult[] parseRecoveredBatchResults(string message)
{
	import ae.utils.json : jsonParse;
	import std.algorithm.searching : findSplit;

	auto opening = message.findSplit("<task_results>\n");
	assert(opening[1].length > 0, message);
	auto closing = opening[2].findSplit("\n</task_results>");
	assert(closing[1].length > 0, message);
	return closing[0].jsonParse!(TaskResult[]);
}

struct SubtaskResultDeliveryHost
{
	TaskData* delegate(int tid) getTask;
	string delegate(const TaskData* td) outputPath;
	string delegate(const TaskData* td) worktreePath;
	bool delegate(string projectPath, string taskTypeName) taskProducesCommitOutput;
	void delegate(int tid, TaskStatus expectedFrom, TaskStatus to,
		TaskNotificationChange notification) transitionTask;
	Promise!SubmissionOutcome delegate(int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind, string body) sendKnownSystemMessage;
	bool delegate(int tid) taskAlive;
	bool delegate(int tid, AgentSession target) canWrite;
	void delegate(void delegate() cb) onNextTick;
	void delegate(int tid, string subject, string body)
		appendAndBroadcastRecoveryDeliveryDiagnostic;
}

class SubtaskResultDelivery
{
private:
	SubtaskResultDeliveryHost host_;

public:
	this(SubtaskResultDeliveryHost host)
	{
		host_ = host;
	}

	Promise!SubmissionOutcome sendSystemRestartNudge(int tid, AgentSession target, TurnClaim claim, bool retryToolCall)
	{
		auto nudgeBody = "Your session was interrupted by a harness restart. "
				~ "Continue from where you left off. "
				~ (retryToolCall
					? "If you had a tool call in progress (Task, Handoff, SwitchMode, or any other tool), retry it. "
					: "Your recorded CyDo work is still in progress or awaiting delivery. ")
				~ "Background commands and monitors you had started are gone and will not report: "
				~ "start again the ones you still need.";
		return sendRecoveryMessage(tid, target, claim, KnownSystemMessageKind.restartNudge,
			"Failed to deliver restart nudge", () => nudgeBody);
	}

	Promise!SubmissionOutcome sendRecoveryMessage(int tid, AgentSession target, TurnClaim claim,
		KnownSystemMessageKind kind, string failureSubject, string delegate() render)
	{
		auto attempt = new Promise!SubmissionOutcome;
		host_.onNextTick(() {
			if (!host_.canWrite(tid, target) || !host_.taskAlive(tid))
			{
				attempt.fulfill(SubmissionOutcome());
				return;
			}

			void complete(SubmissionOutcome outcome)
			{
				if (outcome.rejection !is null && !outcome.cancelled)
					handleRecoveryDeliveryFailure(tid, outcome.rejection, failureSubject);
				attempt.fulfill(outcome);
			}

			string body;
			try
				body = render();
			catch (Exception e)
			{
				complete(SubmissionOutcome(e));
				return;
			}

			Promise!SubmissionOutcome submission;
			try
				submission = host_.sendKnownSystemMessage(tid, target, claim, kind, body);
			catch (Exception e)
			{
				attempt.reject(e);
				return;
			}
			submission.then(&complete).except(&attempt.reject).ignoreResult();
		});
		return attempt;
	}

	TaskResult taskResult(int tid)
	{
		return buildTaskResult(tid);
	}

	void recoveryDeliveryFailed(int tid, Exception error)
	{
		handleRecoveryDeliveryFailure(tid, error);
	}

private:
	// A failed child can only have produced artifacts after native session
	// initialization. A process that exits before init has no session ID.
	bool hasArtifactPaths(const TaskData* task)
	{
		return task.status != TaskStatus.failed || task.agentSessionId.length > 0;
	}

	TaskResult buildTaskResult(int tid)
	{
		auto td = requireTask(tid, "Task must exist when building sub-task result");
		if (!hasArtifactPaths(td))
			return TaskResult(tid: tid, summary: td.resultText, error: td.resultText,
				status: "error");

		auto tdOut = host_.outputPath(td);
		bool hasOutput = tdOut.length > 0 && exists(tdOut);
		bool hasWorktree = td.hasWorktree;
		auto worktree = hasWorktree ? host_.worktreePath(td) : null;
		string branch;
		if (hasWorktree)
		{
			auto branchTip = worktreeBranchTip(td.repoPath, td.worktreeTid);
			if (branchTip !is null)
			{
				branch = worktreeBranchName(td.worktreeTid);
				if (exists(worktree))
				{
					auto head = executeDetached(["git", "-C", worktree, "rev-parse", "--verify", "--quiet", "HEAD"]);
					enforce(head.status == 0 || head.status == 1,
						"Failed to resolve worktree HEAD for task " ~ to!string(tid) ~ ": " ~ head.output.strip);
					if (head.status != 0 || head.output.strip != branchTip)
						branch = null;
				}
			}
		}
		bool isFailed = td.status == "failed";
		auto summary = td.resultText;
		auto talkNote = " Use mcp__cydo__Ask(question, " ~ to!string(tid) ~ ") to ask follow-up questions.";
		string note;
		if (hasOutput && hasWorktree)
			note = "Read the output file for full findings. The worktree path is included for adopting changes"
				~ (branch is null ? "." : "; its work is on branch `" ~ branch ~ "`.")
				~ talkNote;
		else if (hasOutput)
			note = "Read the output file for full findings." ~ talkNote;
		else if (hasWorktree)
			note = "The worktree contains the implementation"
				~ (branch is null ? "." : ", on branch `" ~ branch ~ "`.")
				~ talkNote;

		auto result = TaskResult(
			summary: summary,
			output_file: hasOutput ? tdOut : null,
			worktree: worktree,
			note: note.length > 0 ? note : td.resultNote,
			error: isFailed ? summary : null,
			status: isFailed ? "error" : "success",
		);
		result.tid = tid;

		if (host_.taskProducesCommitOutput(td.projectPath, td.taskType) && td.hasWorktree)
		{
			if (td.taskStartHead.length == 0)
			{
				warningf("Task %d has no task start HEAD; commit list is unavailable for pre-upgrade task", tid);
				result.commits = ["(not available - check git log)"];
				note = "The commit list is unavailable for this pre-upgrade task. Check git log in the worktree." ~ talkNote;
			}
			else
			{
				auto logResult = executeDetached(["git", "-C", worktree,
					"log", "--format=%H", td.taskStartHead ~ "..HEAD"]);
				assert(logResult.status == 0,
					"Failed to collect commits for task " ~ to!string(tid)
					~ " (git status " ~ to!string(logResult.status) ~ "): "
					~ logResult.output.strip);
				if (logResult.output.strip.length > 0)
					result.commits = logResult.output.strip.splitLines;
				if (result.commits.length > 0)
					note = (branch is null ? "Cherry-pick commits from the worktree: git cherry-pick "
						: "The commits are on branch `" ~ branch ~ "` in the worktree. To cherry-pick them: git cherry-pick ")
						~ result.commits.retro.join(" ") ~ talkNote;
			}
			result.note = note.length > 0 ? note : td.resultNote;
		}

		return result;
	}

	void handleRecoveryDeliveryFailure(int parentTid, Exception error,
		string subject = "Failed to deliver recovered sub-task results")
	{
		auto parent = requireTask(parentTid,
			"Recovered delivery parent must exist when handling submission failure");
		assert(!cast(SessionSubmissionCancelled) error);
		if (parent.status == TaskStatus.failed)
			return;
		assert(parent.status == TaskStatus.waiting || parent.status == TaskStatus.active
			|| parent.status == TaskStatus.alive,
			"Recovered delivery failed outside waiting, active, or alive parent state");
		if (parent.status == TaskStatus.active)
			host_.transitionTask(parentTid, TaskStatus.active, TaskStatus.waiting,
				TaskNotificationChange.preserve);
		else if (parent.status == TaskStatus.alive)
			host_.transitionTask(parentTid, TaskStatus.alive, TaskStatus.waiting,
				TaskNotificationChange.preserve);
		host_.appendAndBroadcastRecoveryDeliveryDiagnostic(parentTid, subject, error.msg);
	}

	TaskData* requireTask(int tid, string message)
	{
		auto td = host_.getTask(tid);
		assert(td !is null, message);
		return td;
	}
}

unittest
{
	import std.file : exists, mkdirRecurse, remove, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.process : execute;
	import cydo.domain.storage.persistence : Durability, Persistence;

	auto gitEnv = testGitEnvironment();

	auto scratch = TestDir("sd");
	auto repo = buildPath(scratch.path, "cydo-subtask-delivery-commit-range");
	mkdirRecurse(repo);
	scope(exit) rmdirRecurse(repo);

	initTestRepo(gitEnv, repo);

	write(buildPath(repo, "work.txt"), "base\n");
	checkedTestGit(["-C", repo, "add", "work.txt"]);
	checkedTestGit(["-C", repo, "commit", "-qm", "base"]);
	auto taskStartHead = checkedTestGit(["-C", repo, "rev-parse", "HEAD"]).strip;
	auto dbPath = buildPath(scratch.path, "cydo-subtask-delivery-reload.sqlite");
	if (exists(dbPath)) remove(dbPath);
	scope(exit) if (exists(dbPath)) remove(dbPath);
	auto persistence = Persistence(dbPath, Durability.fast);
	auto persistedTid = persistence.createTask();
	persistence.setTaskStartHead(persistedTid, taskStartHead);
	auto reloadedTaskStartHead = persistence.loadTasks()[0].taskStartHead;
	write(buildPath(repo, "work.txt"), "first\n");
	checkedTestGit(["-C", repo, "commit", "-am", "first", "-q"]);
	auto firstCommit = checkedTestGit(["-C", repo, "rev-parse", "HEAD"]).strip;
	write(buildPath(repo, "work.txt"), "second\n");
	checkedTestGit(["-C", repo, "commit", "-am", "second", "-q"]);
	auto secondCommit = checkedTestGit(["-C", repo, "rev-parse", "HEAD"]).strip;

	TaskData[int] tasks;
	tasks[2] = TaskData(2, "local", repo);
	tasks[2].taskType = "implementation";
	tasks[2].worktreeTid = 2;
	tasks[2].taskStartHead = reloadedTaskStartHead;

	auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		getTask: (int tid) {
			auto td = tid in tasks;
			return td is null ? null : td;
		},
		outputPath: (const TaskData* td) => "",
		worktreePath: (const TaskData* td) => repo,
		taskProducesCommitOutput: (string projectPath, string taskType) => true,
	));

	auto result = delivery.buildTaskResult(2);
	auto cherryPick = "git cherry-pick " ~ firstCommit ~ " " ~ secondCommit;
	auto talkNote = " Use mcp__cydo__Ask(question, 2) to ask follow-up questions.";
	assert(result.commits == [secondCommit, firstCommit]);
	assert(result.note == "Cherry-pick commits from the worktree: " ~ cherryPick ~ talkNote);

	checkedTestGit(["-C", repo, "branch", "cydo/2"]);
	result = delivery.buildTaskResult(2);
	assert(result.commits == [secondCommit, firstCommit]);
	assert(result.note == "The commits are on branch `cydo/2` in the worktree. To cherry-pick them: "
		~ cherryPick ~ talkNote);

	checkedTestGit(["-C", repo, "switch", "--detach"]);
	checkedTestGit(["-C", repo, "commit", "--allow-empty", "-qm", "detached work"]);
	auto detachedCommit = checkedTestGit(["-C", repo, "rev-parse", "HEAD"]).strip;

	result = delivery.buildTaskResult(2);
	assert(result.commits == [detachedCommit, secondCommit, firstCommit]);
	assert(result.note == "Cherry-pick commits from the worktree: "
		~ cherryPick ~ " " ~ detachedCommit ~ talkNote);
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;

	auto gitEnv = testGitEnvironment();

	auto scratch = TestDir("sd");
	auto repo = buildPath(scratch.path, "cydo-subtask-delivery-report");
	mkdirRecurse(repo);
	scope(exit) rmdirRecurse(repo);

	initTestRepo(gitEnv, repo);
	checkedTestGit(["-C", repo, "commit", "--allow-empty", "-qm", "base"]);
	auto output = buildPath(repo, "report.md");
	write(output, "findings");

	auto task = TaskData(2, "local", repo);
	task.taskType = "report";
	task.worktreeTid = 2;
	auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		getTask: (int tid) => tid == task.tid ? &task : null,
		outputPath: (const TaskData* td) => output,
		worktreePath: (const TaskData* td) => repo,
		taskProducesCommitOutput: (string projectPath, string taskType) => false,
	));

	auto note = "Read the output file for full findings. The worktree path is included for adopting changes";
	auto talkNote = " Use mcp__cydo__Ask(question, 2) to ask follow-up questions.";
	assert(delivery.buildTaskResult(2).note == note ~ "." ~ talkNote);

	checkedTestGit(["-C", repo, "branch", "cydo/2"]);
	assert(delivery.buildTaskResult(2).note == note ~ "; its work is on branch `cydo/2`." ~ talkNote);
}

unittest
{
	import std.algorithm.searching : canFind;
	import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;

	auto gitEnv = testGitEnvironment();

	auto scratch = TestDir("sd");
	auto repo = buildPath(scratch.path, "cydo-legacy-subtask");
	mkdirRecurse(repo);
	scope(exit) rmdirRecurse(repo);
	initTestRepo(gitEnv, repo);

	auto output = buildPath(repo, "output.md");
	write(output, "legacy output");
	TaskData[int] tasks;
	tasks[2] = TaskData(2, "local", repo);
	tasks[2].taskType = "implementation";
	tasks[2].worktreeTid = 2;
	tasks[2].resultText = "legacy summary";
	tasks[2].status = TaskStatus.failed;
	tasks[2].agentSessionId = "initialized-session";

	auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		getTask: (int tid) {
			auto td = tid in tasks;
			return td is null ? null : td;
		},
		outputPath: (const TaskData* td) => output,
		worktreePath: (const TaskData* td) => repo,
		taskProducesCommitOutput: (string projectPath, string taskType) => true,
	));

	auto result = delivery.buildTaskResult(2);
	assert(result.commits == ["(not available - check git log)"]);
	assert(result.note.canFind("pre-upgrade task"));
	assert(!result.note.canFind("git cherry-pick"));
	assert(result.summary == "legacy summary");
	assert(result.output_file == output);
	assert(result.worktree == repo);
}

@("restart nudge skips the write when its target closes before the next tick")
unittest
{
	import cydo.agent.drivers.codex : makeCodexSubmissionSessionForTest;
	import cydo.foundation.testing : drainNextTicks;

	TaskData task = TaskData(1, "local", "/tmp");
	task.status = TaskStatus.active;
	void delegate(int) replyThenExit;
	auto old = makeCodexSubmissionSessionForTest(1, replyThenExit);
	auto replacement = makeCodexSubmissionSessionForTest(1, replyThenExit);
	AgentSession mapped = old;
	void delegate() tick;
	int sends;
	auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		getTask: (int tid) => &task,
		taskAlive: (int tid) => mapped.alive,
		canWrite: (int tid, AgentSession target) => target is mapped && !target.inputClosed,
		onNextTick: (void delegate() callback) { tick = callback; },
		sendKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind, string body) {
			++sends;
			return resolve(SubmissionOutcome());
		},
	));
	auto claim = task.turns.claim(TurnPurpose.mainWork);
	bool settled;
	delivery.sendSystemRestartNudge(1, old, claim, true).then((SubmissionOutcome outcome) {
		assert(outcome.rejection is null);
		settled = task.turns.release(claim);
	}).ignoreResult();
	old.end(EndMode.finishTurn);
	mapped = replacement;
	tick();
	drainNextTicks();
	assert(settled && task.turns.quiescent && !task.turns.turnOpen);
	assert(sends == 0 && task.status == TaskStatus.active);
}
