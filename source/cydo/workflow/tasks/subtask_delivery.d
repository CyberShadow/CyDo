module cydo.workflow.tasks.subtask_delivery;

import cydo.workflow.workspace.project_repos : ProjectRepoResolution;

import cydo.protocol : TaskStatus;

version (unittest) import cydo.foundation.testing : initTestRepo, checkedTestGit, testGitEnvironment, TestDir;

import std.array : join;
import std.conv : to;
import std.exception : enforce;
import std.file : exists;
import std.path : buildPath;
import std.logger : warningf;
import cydo.foundation.host_process : executeDetached;
import std.range : retro;
import std.string : splitLines, strip;

import ae.utils.promise : Promise, resolve;
import ae.utils.promise.concurrency : threadAsync;

import cydo.agent.session : AgentSession, EndMode, SessionSubmissionCancelled, SubmissionOutcome;
import cydo.domain.tasks.model : TaskData, TaskTable, TurnClaim, TurnLedger, TurnPurpose;
import cydo.domain.tasks.lifecycle : TaskNotificationChange;
import cydo.foundation.system.known_messages : KnownSystemMessageKind;
import cydo.foundation.text.template_functions : PromptConfigException;
import cydo.mcp.payloads : TaskResult;
import cydo.workflow.workspace.worktree : worktreeBranchName, worktreeBranchTip;

package(cydo):

string renderBatchResults(const(char)[][] resultJsons)
{
	auto resultsArray = "[" ~ resultJsons.join(",") ~ "]";
	return ("A Task batch completed. Its results are below.\n\n"
		~ "<task_results>\n" ~ resultsArray ~ "\n</task_results>\n\n"
		~ "Continue your work using these results, as you would with a Task tool result.").idup;
}

version (unittest) TaskResult[] parseRecoveredBatchResults(string message)
{
	import cydo.foundation.json : jsonParse;
	import std.algorithm.searching : findSplit;

	auto opening = message.findSplit("<task_results>\n");
	assert(opening[1].length > 0, message);
	auto closing = opening[2].findSplit("\n</task_results>");
	assert(closing[1].length > 0, message);
	return closing[0].jsonParse!(TaskResult[]);
}

private string[] parseFailedChildCommitList(string output)
{
	import std.algorithm : all, splitter;
	import std.string : representation;

	if (output.length == 0)
		return null;
	if (output[$ - 1] == '\n')
		output = output[0 .. $ - 1];

	string[] commits;
	foreach (id; output.representation.splitter(cast(ubyte) '\n'))
	{
		if ((id.length != 40 && id.length != 64)
			|| !id.all!(c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')))
			return null;
		commits ~= cast(string) id;
	}
	return commits;
}

@("Failed child commit lists reject all output if any line is not a full object ID")
unittest
{
	auto sha1 = "9a7a5a3a190b8b6b4b2b0c9c7c5c3c1c90d8d6d4";
	auto sha256 = sha1 ~ "1e2e3e4e5e6e7e8e9e0ef0f1";
	assert(parseFailedChildCommitList(sha1 ~ "\n" ~ sha256 ~ "\n") == [sha1, sha256]);
	assert(parseFailedChildCommitList(sha1 ~ "\nUnexpected signature text\n" ~ sha256 ~ "\n") is null);
	foreach (id; [sha1, sha256])
	{
		auto malformed = "\xFF" ~ id[1 .. $];
		assert(malformed.length == id.length);
		assert(parseFailedChildCommitList(sha1 ~ "\n" ~ malformed ~ "\n") is null);
	}
}

struct SubtaskResultInputs
{
	int tid;
	bool failed;
	string summary;
	string error;
	string resultNote;
	string outputPath;
	string worktree;
	bool hasWorktree;
	string repoPath;
	int worktreeTid;
	string taskStartHead;
	bool producesCommits;
}

struct SubtaskResultFacts
{
	bool hasOutput;
	bool worktreeIncluded;
	string branch;
	string[] commits;
}

struct SubtaskResultDeliveryHost
{
	ProjectRepoResolution delegate(string projectPath) projectRepo;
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
	Promise!SubtaskResultFacts delegate(SubtaskResultFacts delegate()) runProbe;
}

class SubtaskResultDelivery
{
private:
	SubtaskResultDeliveryHost host_;

public:
	this(SubtaskResultDeliveryHost host)
	{
		host_ = host;
		if (host_.runProbe is null)
		{
			version (unittest)
				host_.runProbe = job => resolve(job());
			else
				host_.runProbe = job => threadAsync(job);
		}
	}

	Promise!SubmissionOutcome sendSystemRestartNudge(int tid, AgentSession target, TurnClaim claim, bool retryToolCall)
	{
		auto nudgeBody = "Your session was interrupted by a harness restart. "
				~ "Continue from where you left off. "
				~ (retryToolCall
					? "If you had a tool call in progress (Task, Handoff, SwitchMode, or any other tool), retry it. "
					: "Sub-tasks, questions and answers you created through CyDo are recorded and still in progress. "
					~ "Do not create or send them again. Their outcomes arrive as messages, several at once when "
					~ "several are ready. Handle each one. ")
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

	Promise!TaskResult taskResult(int tid)
	{
		auto inputs = snapshot(requireTask(tid, "Task must exist when building sub-task result"));
		return host_.runProbe(makeProbeJob(cast(immutable) inputs))
			.then((SubtaskResultFacts facts) => assemble(inputs, facts));
	}

	private static SubtaskResultFacts delegate() makeProbeJob(immutable SubtaskResultInputs inputs)
	{
		return () => probe(inputs);
	}

	version (unittest) TaskResult taskResultNow(int tid)
	{
		auto inputs = snapshot(requireTask(tid, "Task must exist when building sub-task result"));
		return assemble(inputs, probe(cast(immutable) inputs));
	}

	void recoveryDeliveryFailed(int tid, Exception error)
	{
		handleRecoveryDeliveryFailure(tid, error);
	}

private:
	SubtaskResultInputs snapshot(const TaskData* td)
	{
		string artifactPath(string delegate(const TaskData*) resolvePath)
		{
			try
				return resolvePath(td);
			catch (PromptConfigException)
				return null;
		}

		auto failed = td.status == TaskStatus.failed;
		auto output = failed ? artifactPath(host_.outputPath) : host_.outputPath(td);
		string worktree;
		if (td.hasWorktree)
			worktree = failed ? artifactPath(host_.worktreePath) : host_.worktreePath(td);
		return SubtaskResultInputs(
			tid: td.tid,
			failed: failed,
			summary: failed && td.resultText is null ? "" : td.resultText,
			error: failed ? td.failureText : null,
			resultNote: td.resultNote,
			outputPath: output,
			worktree: worktree,
			hasWorktree: td.hasWorktree,
			repoPath: host_.projectRepo(td.projectPath).repoPath,
			worktreeTid: td.worktreeTid,
			taskStartHead: td.taskStartHead,
			producesCommits: td.hasWorktree && (!failed || worktree.length > 0 && td.taskStartHead.length > 0)
				&& host_.taskProducesCommitOutput(td.projectPath, td.taskType),
		);
	}

	static SubtaskResultFacts probe(immutable SubtaskResultInputs inputs)
	{
		SubtaskResultFacts facts;
		if (inputs.failed)
		{
			import core.sys.posix.sys.stat : S_ISDIR, S_ISREG, stat, stat_t;
			import std.process : Config;
			import std.string : toStringz;

			stat_t metadata;
			auto output = inputs.outputPath;
			facts.hasOutput = output.length > 0 && stat(output.toStringz, &metadata) == 0
				&& S_ISREG(metadata.st_mode);
			if (inputs.worktree.length == 0)
				return facts;
			auto gitPath = buildPath(inputs.worktree, ".git");
			if (stat(gitPath.toStringz, &metadata) != 0
				|| !(S_ISDIR(metadata.st_mode) || S_ISREG(metadata.st_mode)))
				return facts;

			facts.worktreeIncluded = true;
			auto branch = worktreeBranchName(inputs.worktreeTid);
			// A failed child may have left a partial or modified checkout.
			auto gitArgs = ["git", "-C", inputs.worktree, "--git-dir", gitPath];
			auto head = executeDetached(gitArgs ~ ["symbolic-ref", "--quiet", "HEAD"],
				config: Config.stderrPassThrough);
			if (head.status == 0 && head.output == "refs/heads/" ~ branch ~ "\n")
				facts.branch = branch;

			if (inputs.producesCommits)
			{
				auto log = executeDetached(gitArgs ~ ["log", "--format=%H", inputs.taskStartHead ~ "..HEAD"],
					config: Config.stderrPassThrough);
				if (log.status == 0)
					facts.commits = parseFailedChildCommitList(log.output);
			}
			return facts;
		}

		facts.hasOutput = inputs.outputPath.length > 0 && exists(inputs.outputPath);
		facts.worktreeIncluded = inputs.hasWorktree;
		if (inputs.hasWorktree)
		{
			auto branchTip = worktreeBranchTip(inputs.repoPath, inputs.worktreeTid);
			if (branchTip !is null)
			{
				facts.branch = worktreeBranchName(inputs.worktreeTid);
				if (exists(inputs.worktree))
				{
					auto head = executeDetached(["git", "-C", inputs.worktree, "rev-parse", "--verify", "--quiet", "HEAD"]);
					enforce(head.status == 0 || head.status == 1,
						"Failed to resolve worktree HEAD for task " ~ inputs.tid.to!string ~ ": " ~ head.output.strip);
					if (head.status != 0 || head.output.strip != branchTip)
						facts.branch = null;
				}
			}
		}

		if (inputs.producesCommits && inputs.taskStartHead.length > 0)
		{
			auto log = executeDetached(["git", "-C", inputs.worktree,
				"log", "--format=%H", inputs.taskStartHead ~ "..HEAD"]);
			enforce(log.status == 0,
				"Failed to collect commits for task " ~ inputs.tid.to!string
				~ " (git status " ~ log.status.to!string ~ "): " ~ log.output.strip);
			auto commits = log.output.strip;
			facts.commits = commits.length > 0 ? commits.splitLines : null;
		}
		return facts;
	}

	static TaskResult assemble(in SubtaskResultInputs inputs, in SubtaskResultFacts facts)
	{
		auto branch = facts.branch;
		auto result = TaskResult(
			tid: inputs.tid,
			summary: inputs.summary,
			error: inputs.error,
			output_file: facts.hasOutput ? inputs.outputPath : null,
			worktree: facts.worktreeIncluded ? inputs.worktree : null,
			commits: facts.commits.dup,
			status: inputs.failed ? "error" : "success",
		);
		if (inputs.failed)
		{
			if (facts.hasOutput)
				result.note = "Read the output file.";
			if (facts.worktreeIncluded)
			{
				if (facts.hasOutput)
					result.note ~= " ";
				result.note ~= "The worktree is included";
				result.note ~= branch is null ? "." : ", on branch `" ~ branch ~ "`.";
				if (result.commits.length > 0)
					result.note ~= " To cherry-pick the commits: git cherry-pick " ~ result.commits.retro.join(" ") ~ ".";
			}
			return result;
		}

		auto talkNote = " Use mcp__cydo__Ask(question, " ~ inputs.tid.to!string ~ ") to ask follow-up questions.";
		string note;
		if (facts.hasOutput && facts.worktreeIncluded)
			note = "Read the output file for full findings. The worktree path is included for adopting changes"
				~ (branch is null ? "." : "; its work is on branch `" ~ branch ~ "`.")
				~ talkNote;
		else if (facts.hasOutput)
			note = "Read the output file for full findings." ~ talkNote;
		else if (facts.worktreeIncluded)
			note = "The worktree contains the implementation"
				~ (branch is null ? "." : ", on branch `" ~ branch ~ "`.")
				~ talkNote;

		if (inputs.producesCommits)
		{
			if (inputs.taskStartHead.length == 0)
			{
				warningf("Task %d has no task start HEAD; commit list is unavailable for pre-upgrade task", inputs.tid);
				result.commits = ["(not available - check git log)"];
				note = "The commit list is unavailable for this pre-upgrade task. Check git log in the worktree." ~ talkNote;
			}
			else if (result.commits.length > 0)
				note = (branch is null ? "Cherry-pick commits from the worktree: git cherry-pick "
					: "The commits are on branch `" ~ branch ~ "` in the worktree. To cherry-pick them: git cherry-pick ")
					~ result.commits.retro.join(" ") ~ talkNote;
		}

		result.note = note.length > 0 ? note : inputs.resultNote;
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
			|| parent.status == TaskStatus.alive || parent.status == TaskStatus.sleeping,
			"Recovered delivery failed outside waiting, active, alive, or sleeping parent state");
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
	import std.algorithm : canFind;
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

	TaskTable tasks;
	tasks[2] = TaskData(2, "local", repo);
	tasks[2].taskType = "implementation";
	tasks[2].worktreeTid = 2;
	tasks[2].taskStartHead = reloadedTaskStartHead;

	auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		getTask: (int tid) {
			auto td = tid in tasks;
			return td is null ? null : td;
		},
		outputPath: (const TaskData* td) => "",
		worktreePath: (const TaskData* td) => repo,
		taskProducesCommitOutput: (string projectPath, string taskType) => true,
	));

	auto result = delivery.taskResultNow(2);
	auto cherryPick = "git cherry-pick " ~ firstCommit ~ " " ~ secondCommit;
	auto talkNote = " Use mcp__cydo__Ask(question, 2) to ask follow-up questions.";
	assert(result.commits == [secondCommit, firstCommit]);
	assert(result.note == "Cherry-pick commits from the worktree: " ~ cherryPick ~ talkNote);

	checkedTestGit(["-C", repo, "branch", "cydo/2"]);
	result = delivery.taskResultNow(2);
	assert(result.commits == [secondCommit, firstCommit]);
	assert(result.note == "The commits are on branch `cydo/2` in the worktree. To cherry-pick them: "
		~ cherryPick ~ talkNote);

	checkedTestGit(["-C", repo, "switch", "--detach"]);
	checkedTestGit(["-C", repo, "commit", "--allow-empty", "-qm", "detached work"]);
	auto detachedCommit = checkedTestGit(["-C", repo, "rev-parse", "HEAD"]).strip;

	result = delivery.taskResultNow(2);
	assert(result.commits == [detachedCommit, secondCommit, firstCommit]);
	assert(result.note == "Cherry-pick commits from the worktree: "
		~ cherryPick ~ " " ~ detachedCommit ~ talkNote);

	checkedTestGit(["-C", repo, "update-ref", "refs/heads/HEAD", detachedCommit]);
	auto warnedLog = executeDetached(["git", "-C", repo, "log", "--format=%H", taskStartHead ~ "..HEAD"]);
	assert(warnedLog.status == 0 && warnedLog.output.canFind("refname 'HEAD' is ambiguous"));
	tasks[2].status = TaskStatus.failed;
	result = delivery.taskResultNow(2);
	assert(result.commits == [detachedCommit, secondCommit, firstCommit]);
	assert(result.note == "The worktree is included. To cherry-pick the commits: "
		~ cherryPick ~ " " ~ detachedCommit ~ ".");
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
		projectRepo: path => ProjectRepoResolution(path, false),
		getTask: (int tid) => tid == task.tid ? &task : null,
		outputPath: (const TaskData* td) => output,
		worktreePath: (const TaskData* td) => repo,
		taskProducesCommitOutput: (string projectPath, string taskType) => false,
	));

	auto note = "Read the output file for full findings. The worktree path is included for adopting changes";
	auto talkNote = " Use mcp__cydo__Ask(question, 2) to ask follow-up questions.";
	assert(delivery.taskResultNow(2).note == note ~ "." ~ talkNote);

	checkedTestGit(["-C", repo, "branch", "cydo/2"]);
	assert(delivery.taskResultNow(2).note == note ~ "; its work is on branch `cydo/2`." ~ talkNote);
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
	TaskTable tasks;
	tasks[2] = TaskData(2, "local", repo);
	tasks[2].taskType = "implementation";
	tasks[2].worktreeTid = 2;
	tasks[2].resultText = "legacy summary";
	tasks[2].status = TaskStatus.completed;

	auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		getTask: (int tid) {
			auto td = tid in tasks;
			return td is null ? null : td;
		},
		outputPath: (const TaskData* td) => output,
		worktreePath: (const TaskData* td) => repo,
		taskProducesCommitOutput: (string projectPath, string taskType) => true,
	));

	auto result = delivery.taskResultNow(2);
	assert(result.commits == ["(not available - check git log)"]);
	assert(result.note.canFind("pre-upgrade task"));
	assert(!result.note.canFind("git cherry-pick"));
	assert(result.summary == "legacy summary");
	assert(result.output_file == output);
	assert(result.worktree == repo);

	tasks[2].status = TaskStatus.failed;
	result = delivery.taskResultNow(2);
	assert(result.commits.length == 0);
	assert(result.note == "Read the output file. The worktree is included.");

	import cydo.foundation.json : toJson;
	assert(result.summary == "legacy summary" && !result.error.length);
	assert(!toJson(result).canFind(`"error":`));

	tasks[2].resultText = null;
	tasks[2].recordFailure("Agent failed before producing output", "Task failed");
	result = delivery.taskResultNow(2);
	assert(result.summary == "" && result.error == tasks[2].failureText);
	assert(toJson(result).canFind(`"summary":""`));
}

@("Failed results follow artifact symlinks and omit dangling links")
unittest
{
	import std.file : remove, symlink, write;

	auto scratch = TestDir("failed-result-links");
	auto output = buildPath(scratch.path, "output.md");
	auto target = buildPath(scratch.path, "target.md");
	symlink(target, output);
	symlink(buildPath(scratch.path, "missing-git"), buildPath(scratch.path, ".git"));

	auto task = TaskData(2, "local", scratch.path);
	task.status = TaskStatus.failed;
	task.worktreeTid = 2;
	task.resultText = "Partial report";
	task.recordFailure("Failed", "Task failed");
	auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		getTask: (int tid) => &task,
		outputPath: (const TaskData*) => output,
		worktreePath: (const TaskData*) => scratch.path,
	));
	auto expected = TaskResult(tid: 2, summary: "Partial report", error: "Failed", status: "error");
	assert(delivery.taskResultNow(2) == expected);

	write(target, "partial output");
	expected.output_file = output;
	expected.note = "Read the output file.";
	assert(delivery.taskResultNow(2) == expected);

	remove(output);
	symlink(scratch.path, output);
	expected.output_file = null;
	expected.note = null;
	assert(delivery.taskResultNow(2) == expected);

	auto gitPath = buildPath(scratch.path, ".git");
	auto linkedRepo = TestDir("failed-result-linked-repo");
	auto gitEnv = testGitEnvironment();
	initTestRepo(gitEnv, linkedRepo.path);
	checkedTestGit(["-C", linkedRepo.path, "switch", "-c", "cydo/2"]);
	remove(gitPath);
	symlink(buildPath(linkedRepo.path, ".git"), gitPath);
	expected.worktree = scratch.path;
	expected.note = "The worktree is included, on branch `cydo/2`.";
	assert(delivery.taskResultNow(2) == expected);
}

@("Failed results survive malformed Git metadata and an unborn HEAD")
unittest
{
	import std.file : remove, write;

	auto scratch = TestDir("failed-result-git");
	auto gitPath = buildPath(scratch.path, ".git");
	auto output = buildPath(scratch.path, "output.md");
	write(gitPath, "invalid gitfile");
	write(output, "partial output");

	auto task = TaskData(2, "local", scratch.path);
	task.status = TaskStatus.failed;
	task.worktreeTid = 2;
	task.resultText = "Partial report";
	task.recordFailure("Failed", "Task failed");
	auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		getTask: (int tid) => &task,
		outputPath: (const TaskData*) => output,
		worktreePath: (const TaskData*) => scratch.path,
		taskProducesCommitOutput: (string projectPath, string taskType) => true,
	));
	auto expected = TaskResult(tid: 2, summary: "Partial report", error: "Failed", status: "error",
		output_file: output, worktree: scratch.path, note: "Read the output file. The worktree is included.");
	assert(delivery.taskResultNow(2) == expected);

	remove(gitPath);
	auto gitEnv = testGitEnvironment();
	initTestRepo(gitEnv, scratch.path);
	checkedTestGit(["-C", scratch.path, "commit", "--allow-empty", "-qm", "base"]);
	task.taskStartHead = checkedTestGit(["-C", scratch.path, "rev-parse", "HEAD"]).strip;
	checkedTestGit(["-C", scratch.path, "switch", "--orphan", "cydo/2"]);
	expected.note = "Read the output file. The worktree is included, on branch `cydo/2`.";
	assert(delivery.taskResultNow(2) == expected);
}

@("Successful results retain assigned checkout paths and legacy guidance")
unittest
{
	import std.path : buildPath;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("absent-checkout-result");
	auto repo = scratch.path;
	initTestRepo(gitEnv, repo);
	checkedTestGit(["-C", repo, "commit", "--allow-empty", "-qm", "base"]);
	checkedTestGit(["-C", repo, "branch", "cydo/2"]);
	auto worktree = buildPath(repo, "absent-checkout");
	auto task = TaskData(2, "local", repo);
	task.status = TaskStatus.completed;
	task.worktreeTid = 2;
	task.resultText = "Finished";
	auto talkNote = " Use mcp__cydo__Ask(question, 2) to ask follow-up questions.";
	foreach (commitOutput; [false, true])
	{
		auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
			projectRepo: path => ProjectRepoResolution(path, false),
			getTask: (int tid) => &task,
			outputPath: (const TaskData*) => cast(string) null,
			worktreePath: (const TaskData*) => worktree,
			taskProducesCommitOutput: (string projectPath, string taskType) => commitOutput,
		));
		auto note = commitOutput
			? "The commit list is unavailable for this pre-upgrade task. Check git log in the worktree."
			: "The worktree contains the implementation, on branch `cydo/2`.";
		assert(delivery.taskResultNow(2) == TaskResult(tid: 2, summary: "Finished",
			worktree: worktree, note: note ~ talkNote, status: "success",
			commits: commitOutput ? ["(not available - check git log)"] : null));
	}
}

@("Restart nudge distinguishes interrupted calls from restored CyDo work")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	string[] bodies;
	auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		taskAlive: (int tid) => true,
		canWrite: (int tid, AgentSession target) => true,
		onNextTick: (void delegate() callback) { callback(); },
		sendKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind, string body) {
			assert(kind == KnownSystemMessageKind.restartNudge);
			bodies ~= body;
			return resolve(SubmissionOutcome());
		},
	));
	foreach (retryToolCall; [true, false])
		delivery.sendSystemRestartNudge(1, null, TurnClaim.init, retryToolCall).ignoreResult();
	drainNextTicks();
	assert(bodies == [
		"Your session was interrupted by a harness restart. Continue from where you left off. "
		~ "If you had a tool call in progress (Task, Handoff, SwitchMode, or any other tool), retry it. "
		~ "Background commands and monitors you had started are gone and will not report: start again the ones you still need.",
		"Your session was interrupted by a harness restart. Continue from where you left off. "
		~ "Sub-tasks, questions and answers you created through CyDo are recorded and still in progress. "
		~ "Do not create or send them again. Their outcomes arrive as messages, several at once when several are ready. Handle each one. "
		~ "Background commands and monitors you had started are gone and will not report: start again the ones you still need.",
	]);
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
		projectRepo: path => ProjectRepoResolution(path, false),
		getTask: (int tid) => &task,
		taskAlive: (int tid) => mapped.alive,
		canWrite: (int tid, AgentSession target) => target is mapped && !target.inputClosed,
		onNextTick: (void delegate() callback) { tick = callback; },
		sendKnownSystemMessage: (int tid, AgentSession target, TurnClaim claim, KnownSystemMessageKind kind, string body) {
			++sends;
			return resolve(SubmissionOutcome());
		},
	));
	auto claim = task.claimTurn(TurnPurpose.mainWork);
	bool settled;
	delivery.sendSystemRestartNudge(1, old, claim, true).then((SubmissionOutcome outcome) {
		assert(outcome.rejection is null);
		settled = task.releaseTurn(claim);
	}).ignoreResult();
	old.end(EndMode.finishTurn);
	mapped = replacement;
	tick();
	drainNextTicks();
	assert(settled && task.turns.quiescent && !task.turns.turnOpen);
	assert(sends == 0 && task.status == TaskStatus.active);
}


@("Sub-task result probing and assembly use a value snapshot")
unittest
{
	auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		outputPath: (const TaskData*) => "",
	));
	auto child = TaskData(2, "local", "/repo");
	child.resultText = "terminal summary";
	immutable inputs = cast(immutable) delivery.snapshot(&child);
	child.resultText = "later summary";
	auto result = delivery.assemble(inputs, delivery.probe(inputs));
	assert(result.summary == "terminal summary");
}


@("The sub-task result worker settles through the event loop and rejects a failed Git log")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.testing : drainNextTicks;
	import std.file : write;
	import std.string : startsWith;

	auto gitEnv = testGitEnvironment();
	auto repo = TestDir("subtask-probe");
	initTestRepo(gitEnv, repo.path);
	auto work = buildPath(repo.path, "work.txt");
	write(work, "base");
	checkedTestGit(["-C", repo.path, "add", "work.txt"]);
	checkedTestGit(["-C", repo.path, "commit", "-qm", "base"]);
	auto start = checkedTestGit(["-C", repo.path, "rev-parse", "HEAD"]).strip;
	write(work, "child");
	checkedTestGit(["-C", repo.path, "commit", "-qam", "child"]);

	auto child = TaskData(2, "local", repo.path);
	child.worktreeTid = 2;
	child.taskStartHead = start;
	child.resultText = "Finished";
	auto delivery = new SubtaskResultDelivery(SubtaskResultDeliveryHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		getTask: (int) => &child,
		outputPath: (const TaskData*) => "",
		worktreePath: (const TaskData*) => repo.path,
		taskProducesCommitOutput: (string project, string taskType) => true,
		runProbe: job => threadAsync(job),
	));

	auto expected = delivery.taskResultNow(2);
	assert(expected.commits.length == 1);
	bool settled;
	TaskResult actual;
	Exception failure;
	delivery.taskResult(2).then((TaskResult result) {
		actual = result;
		settled = true;
	}).except((Exception error) { failure = error; }).ignoreResult();
	drainNextTicks();
	assert(!settled && failure is null);
	socketManager.loop();
	assert(settled && actual == expected && failure is null);

	child.taskStartHead = "missing-start-object";
	settled = false;
	delivery.taskResult(2).then((TaskResult) { settled = true; })
		.except((Exception error) { failure = error; }).ignoreResult();
	socketManager.loop();
	assert(!settled && failure !is null);
	assert(failure.msg.startsWith("Failed to collect commits for task 2 (git status 128): "));
}
