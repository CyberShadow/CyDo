module cydo.workflow.workspace.worktree_allocator;


version (unittest) import std.path : buildPath;

version (unittest) import cydo.foundation.testing : initTestRepo, checkedTestGit, testGitEnvironment, ScopedEnv, TestDir;

import std.file : exists, mkdirRecurse;
import std.format : format;
import std.logger : errorf, infof;
import std.string : strip;
import std.typecons : Nullable, nullable;

import ae.utils.promise : Promise, resolve;
import ae.utils.promise.await : async, await;
import ae.utils.promise.concurrency : threadAsync;

import cydo.foundation.host_process : executeDetached;
import cydo.workflow.workspace.tree_turns : TreeTurns;

import cydo.domain.task_types.definition : TaskTypeDef, WorktreeMode, computeReachesRequiredWorktree;
import cydo.domain.tasks.model : TaskData, TaskTable, worktreePathForTaskDir;
import cydo.workflow.workspace.worktree : addWorktree, rollbackWorktree;
import cydo.workflow.workspace.worktree_dedup : automaticallyDedupWorktree;

package(cydo):

string createWorktreeUnavailableReason(const TaskData* td, bool isGitCheckout, const(TaskTypeDef)[] types)
{
	if (td.parentTid > 0)
		return "CreateWorktree is only available to top-level tasks";
	if (td.worktreeTid != 0)
		return "This task already has a worktree";
	if (!isGitCheckout)
		return "This task's project is not a Git checkout";
	if (!computeReachesRequiredWorktree(types).get(td.taskType, false))
		return "Task type '" ~ td.taskType ~ "' has no workflow that uses a worktree";
	return null;
}

struct WorktreeAllocatorHost
{
	TaskData* delegate(int tid) getTask;
	void delegate(int tid, int worktreeTid) persistWorktreeTid;
	int delegate(int tid) findRootTid;
	string delegate(int tid, string workspace, string projectPath) taskDirFor;
	string delegate(const TaskData* td) worktreePath;
	bool delegate() shuttingDown;
	void delegate(int tid, string message) preparationCleanupFailed;
	void delegate(int tid) reservationChanged;
}

final class WorktreePreparationFailure : Exception
{
	this(Exception cause)
	{
		super(cause.msg, __FILE__, __LINE__, cause);
	}
}

struct WorktreePlan
{
	int ownerTid;
	string path;
	string taskDir;
	string repoDir;
	WorktreeMode mode;
	bool create;
}

bool inheritsMainCheckout(const TaskData* parent, WorktreeMode mode) pure
{
	return mode == WorktreeMode.inherit && (parent is null || parent.worktreeTid == 0);
}

struct PreparedWorktree
{
	int ownerTid;
	string head;
	WorktreePreparationFailure failure;
	Exception headFailure;
}

enum PreparationCause { shutdown, stop, resume, hold, recall, invalid }

struct PreparationCancellation
{
	PreparationCause cause;
	string reason;
}

struct PreparationOutcome
{
	enum Kind { prepared, failed, cancelled }
	Kind kind;
	int ownerTid;
	WorktreePreparationFailure failure;
	PreparationCancellation cancellation;
	void delegate() declineCreatedWorktree;
}

struct PreparationRequest
{
	int childTid, parentTid;
	string workspace, projectPath;
	WorktreeMode mode;
}

final class PreparationAttempt
{
	immutable int tid;
	private Nullable!PreparationCancellation decided_;
	private Nullable!PreparationCancellation delegate() stale_;
	private bool delegate() shuttingDown_;
	private bool settled_;
	private void delegate(int) reservationChanged;

	this(int tid, Nullable!PreparationCancellation delegate() stale, bool delegate() shuttingDown, void delegate(int) changed = null)
	{
		this.tid = tid;
		stale_ = stale;
		shuttingDown_ = shuttingDown;
		reservationChanged = changed;
	}

	Nullable!PreparationCancellation check()
	{
		if (decided_.isNull)
		{
			decided_ = shuttingDown_()
				? nullable(PreparationCancellation(PreparationCause.shutdown, "CyDo is shutting down"))
				: stale_();
			if (!decided_.isNull && reservationChanged)
				reservationChanged(tid);
		}
		return decided_;
	}
}

class WorktreeAllocator
{
	alias HeadReader = string delegate(string path);
	alias Runner = Promise!PreparedWorktree delegate(PreparedWorktree delegate());
	alias RollbackRunner = Promise!Exception delegate(Exception delegate());

	private WorktreeAllocatorHost host_;
	private TreeTurns turns_;
	private Runner run_;
	private RollbackRunner rollBack_;
	private HeadReader readHead_;
	private PreparationAttempt[int] attempts_;

	this(WorktreeAllocatorHost host, TreeTurns turns, Runner run = null, HeadReader readHead = null,
		RollbackRunner rollBack = null)
	{
		host_ = host;
		version (unittest)
		{
			if (host_.shuttingDown is null)
				host_.shuttingDown = () => false;
		}
		readHead_ = readHead !is null ? readHead : (string path) => readWorktreeHead(path);
		turns_ = turns;
		run_ = run !is null ? run : (PreparedWorktree delegate() job) => threadAsync(job);
		rollBack_ = rollBack !is null ? rollBack : (Exception delegate() job) => threadAsync(job);
	}

	WorktreePlan plan(int parentTid, int childTid, string workspace, string projectPath, WorktreeMode mode)
	{
		auto parent = parentTid > 0 ? host_.getTask(parentTid) : null;
		if (inheritsMainCheckout(parent, mode))
			return WorktreePlan.init;
		final switch (mode)
		{
		case WorktreeMode.inherit:
			return WorktreePlan(parent.worktreeTid, host_.worktreePath(parent));
		case WorktreeMode.require:
			for (auto ancestor = parent; ancestor !is null;
				ancestor = ancestor.parentTid > 0 ? host_.getTask(ancestor.parentTid) : null)
				if (ancestor.worktreeTid > 0)
					return WorktreePlan(ancestor.worktreeTid, host_.worktreePath(ancestor));

			auto sourceTid = parentTid > 0 ? parentTid : childTid;
			auto rootTid = host_.findRootTid(sourceTid);
			if (rootTid != sourceTid)
			{
				auto root = host_.getTask(rootTid);
				assert(root !is null, "Required worktree needs an existing root task");
				workspace = root.workspace;
				projectPath = root.projectPath;
			}
			auto taskDir = host_.taskDirFor(rootTid, workspace, projectPath);
			auto path = worktreePathForTaskDir(taskDir);
			return WorktreePlan(rootTid, path, taskDir, projectPath, mode, !exists(path));
		case WorktreeMode.fork:
			auto taskDir = host_.taskDirFor(childTid, workspace, projectPath);
			auto repo = parent !is null && parent.worktreeTid > 0
				? host_.worktreePath(parent) : projectPath;
			return WorktreePlan(childTid, worktreePathForTaskDir(taskDir), taskDir, repo, mode, true);
		}
	}

	Promise!PreparedWorktree prepare(WorktreePlan plan, bool captureHead)
	{
		return prepareJob(plan, captureHead).then((PreparedWorktree result) {
			if (plan.create && result.failure is null)
				finishCreation(plan);
			return result;
		});
	}

	void assign(int childTid, int ownerTid)
	{
		if (ownerTid == 0)
			return;
		auto child = host_.getTask(childTid);
		assert(child !is null, "Worktree assignment requires an existing child");
		host_.persistWorktreeTid(childTid, ownerTid);
		child.worktreeTid = ownerTid;
	}

	PreparationAttempt reserve(int tid, Nullable!PreparationCancellation delegate() stale)
	{
		if (auto previous = tid in attempts_)
			if ((*previous).check().isNull)
				return null;
		auto attempt = new PreparationAttempt(tid, stale, host_.shuttingDown, host_.reservationChanged);
		attempts_[tid] = attempt;
		if (host_.reservationChanged)
			host_.reservationChanged(tid);
		return attempt;
	}

	bool reserved(int tid)
	{
		auto attempt = tid in attempts_;
		return attempt !is null && (*attempt).decided_.isNull;
	}

	Promise!void prepareAttempt(PreparationAttempt attempt, lazy PreparationRequest makeRequest,
		void delegate(PreparationOutcome) settle)
	{
		void settleOnce(PreparationOutcome outcome)
		{
			assert(!attempt.settled_, "Worktree preparation settled twice");
			attempt.settled_ = true;
			if (auto current = attempt.tid in attempts_)
				if (*current is attempt)
				{
					attempts_.remove(attempt.tid);
					if (host_.reservationChanged)
						host_.reservationChanged(attempt.tid);
				}
			settle(outcome);
		}

		void rollback(WorktreePlan planned)
		{
			if (auto failure = rollBack_(makeRollbackJob(planned)).await())
			{
				errorf("Failed to remove a prepared worktree for task %d: %s", attempt.tid, failure.msg);
				host_.preparationCleanupFailed(attempt.tid, failure.msg);
			}
		}

		alias Kind = PreparationOutcome.Kind;
		return async({
			auto rootTid = host_.findRootTid(attempt.tid);
			turns_.acquire(rootTid).await();
			scope (exit) turns_.release(rootTid);

			auto cancellation = attempt.check();
			if (!cancellation.isNull)
			{
				settleOnce(PreparationOutcome(Kind.cancelled, cancellation: cancellation.get));
				return;
			}

			auto request = makeRequest;
			WorktreePlan planned;
			try
				planned = plan(request.parentTid, request.childTid, request.workspace, request.projectPath, request.mode);
			catch (Exception failure)
			{
				settleOnce(PreparationOutcome(Kind.failed, failure: new WorktreePreparationFailure(failure)));
				return;
			}
			auto prepared = prepareJob(planned, false).await();
			cancellation = attempt.check();
			if (!cancellation.isNull)
			{
				settleOnce(PreparationOutcome(Kind.cancelled, cancellation: cancellation.get));
				if (planned.create && prepared.failure is null)
					rollback(planned);
				return;
			}
			if (prepared.failure !is null)
			{
				settleOnce(PreparationOutcome(Kind.failed, failure: prepared.failure));
				return;
			}
			auto outcome = PreparationOutcome(Kind.prepared, prepared.ownerTid);
			bool declined;
			if (planned.create)
				outcome.declineCreatedWorktree = {
					auto child = host_.getTask(request.childTid);
					assert(!declined && child !is null && child.worktreeTid == prepared.ownerTid);
					host_.persistWorktreeTid(request.childTid, 0);
					child.worktreeTid = 0;
					declined = true;
				};
			settleOnce(outcome);
			if (declined)
				rollback(planned);
			else if (planned.create)
				finishCreation(planned);
		});
	}

private:
	Promise!PreparedWorktree prepareJob(WorktreePlan plan, bool captureHead)
	{
		if (!plan.create && (!captureHead || plan.ownerTid == 0))
			return resolve(PreparedWorktree(plan.ownerTid));
		return run_(makeJob(plan, captureHead, readHead_));
	}

	static Exception delegate() makeRollbackJob(WorktreePlan plan)
	{
		return () {
			try
				rollbackWorktree(plan.repoDir, plan.ownerTid, plan.path);
			catch (Exception failure)
				return failure;
			return null;
		};
	}

	static PreparedWorktree delegate() makeJob(WorktreePlan plan, bool captureHead, HeadReader readHead)
	{
		return () {
			auto result = PreparedWorktree(plan.ownerTid);
			try
			{
				if (plan.create)
					createWorktree(plan);
			}
			catch (Exception e)
			{
				result.failure = new WorktreePreparationFailure(e);
				return result;
			}

			if (captureHead && plan.ownerTid > 0)
			{
				try
					result.head = readHead(plan.path);
				catch (Exception e)
					result.headFailure = e;
			}
			return result;
		};
	}

	static string readWorktreeHead(string path)
	{
		auto head = executeDetached(["git", "-C", path, "rev-parse", "HEAD"]);
		auto output = head.output.strip;
		if (head.status != 0 || output.length == 0)
			throw new Exception(format!"Failed to capture task start HEAD in %s (status %d): %s"(
				path, head.status, output));
		return output;
	}

	static void createWorktree(WorktreePlan plan)
	{
		mkdirRecurse(plan.taskDir);
		try
			addWorktree(plan.repoDir, plan.ownerTid, plan.path);
		catch (Exception e)
		{
			auto message = plan.mode == WorktreeMode.require
				? format!"Failed to create required worktree for root task %d: %s"(plan.ownerTid, e.msg)
				: format!"Failed to create fork worktree for task %d: %s"(plan.ownerTid, e.msg);
			throw new Exception(message, __FILE__, __LINE__, e);
		}
	}

	static void finishCreation(WorktreePlan plan)
	{
		if (plan.mode == WorktreeMode.require)
			infof("Created shared worktree at root task %d: %s", plan.ownerTid, plan.path);
		else
			infof("Created fork worktree for task %d: %s", plan.ownerTid, plan.path);
		automaticallyDedupWorktree(plan.repoDir, plan.path, true);
	}
}

version(unittest)
{
	private int findRootTid(ref TaskTable tasks, int tid)
	{
		int current = tid;
		while (true)
		{
			auto td = current in tasks;
			if (td is null || td.parentTid <= 0)
				return current;
			current = td.parentTid;
		}
	}

	private string setupWorktreeAllocatorTestRepo(scope ref const(ScopedEnv) gitEnv, string repoDir)
	{
		import std.file : exists, mkdirRecurse, rmdirRecurse, write;
		import std.path : buildPath;
		import std.process : execute;

		mkdirRecurse(repoDir);
		initTestRepo(gitEnv, repoDir);

		write(buildPath(repoDir, "README.md"), "initial\n");
		checkedTestGit(["-C", repoDir, "add", "."]);
		checkedTestGit(["-C", repoDir, "commit", "-qm", "init"]);
		return repoDir;
	}

	private TaskData* getTaskFromMap(TaskTable* tasks, int tid)
	{
		auto td = tid in *tasks;
		return td is null ? null : &(*tasks)[tid];
	}
}

version (unittest) private void testRequiredRootWorktree(scope ref const(ScopedEnv) gitEnv, bool adopt)
{
	import std.file : exists, rmdirRecurse;
	import std.process : execute;
	import std.string : strip;
	import std.path : buildPath;

	TaskTable tasks;
	int[int] persisted;

	auto repoDirScratch = TestDir("wa");
	auto repoDir = setupWorktreeAllocatorTestRepo(gitEnv, buildPath(repoDirScratch.path, "repo"));
	scope(exit)
	{
		if (exists(repoDir))
			rmdirRecurse(repoDir);
	}

	auto scratchDir = buildPath(repoDirScratch.path, "tasks");
	scope(exit)
	{
		if (exists(scratchDir))
			rmdirRecurse(scratchDir);
	}
	if (exists(scratchDir))
		rmdirRecurse(scratchDir);

	tasks[1] = TaskData(1, "ws", repoDir);
	tasks[2] = TaskData(2, "ws", repoDir);
	tasks[2].parentTid = 1;

	auto allocator = new WorktreeAllocator(WorktreeAllocatorHost(
		getTask: (int tid) => getTaskFromMap(&tasks, tid),
		persistWorktreeTid: (int tid, int worktreeTid) {
			persisted[tid] = worktreeTid;
		},
		findRootTid: (int tid) => findRootTid(tasks, tid),
		taskDirFor: (int tid, string workspace, string projectPath) => buildPath(scratchDir, format!"task-%d"(tid)),
		worktreePath: (const TaskData* td) => buildPath(scratchDir, format!"task-%d"(td.tid), "worktree"),
	), new TreeTurns);

	auto worktree = buildPath(scratchDir, "task-1", "worktree");
	import ae.utils.promise.await : awaitSync;

	if (adopt)
	{
		auto attempt = allocator.reserve(2, () => Nullable!PreparationCancellation.init);
		allocator.prepareAttempt(attempt, PreparationRequest(2, 1, "ws", repoDir, WorktreeMode.require),
		(PreparationOutcome prepared) {
			if (prepared.failure !is null)
				throw prepared.failure;
			allocator.assign(2, prepared.ownerTid);
		}).awaitSync();
		assert(tasks[1].worktreeTid == 0);
		assert(tasks[2].worktreeTid == 1);
		assert(1 !in persisted);
		assert(persisted[2] == 1);
		assert(exists(worktree));
	}

	auto attempt = allocator.reserve(1, () => Nullable!PreparationCancellation.init);
	allocator.prepareAttempt(attempt, PreparationRequest(1, 0, "ws", repoDir, WorktreeMode.require),
		(PreparationOutcome prepared) {
			if (prepared.failure !is null)
				throw prepared.failure;
			allocator.assign(1, prepared.ownerTid);
		}).awaitSync();
	assert(tasks[1].worktreeTid == 1);
	assert(persisted[1] == 1);
	assert(exists(worktree));
	auto branch = checkedTestGit(["-C", worktree, "rev-parse", "--abbrev-ref", "HEAD"]);
	assert(branch.strip == "cydo/1");
}

unittest
{
	auto gitEnv = testGitEnvironment();

	testRequiredRootWorktree(gitEnv, true);
}

unittest
{
	auto gitEnv = testGitEnvironment();

	testRequiredRootWorktree(gitEnv, false);
}

unittest
{
	import cydo.domain.task_types.definition : CreatableTaskDef;
	import std.file : mkdir, rmdirRecurse;

	auto gitEnv = testGitEnvironment();

	auto repoScratch = TestDir("wa");
	auto repo = setupWorktreeAllocatorTestRepo(gitEnv, buildPath(repoScratch.path, "repo"));
	scope(exit) rmdirRecurse(repo);
	auto nonGit = repo ~ "-non-git";
	mkdir(nonGit);
	scope(exit) rmdirRecurse(nonGit);

	auto types = [
		TaskTypeDef(name: "root", creatable_tasks: [
			CreatableTaskDef("child", "child", WorktreeMode.require),
		]),
		TaskTypeDef(name: "child"),
	];
	auto task = TaskData(1, "local", repo);
	task.taskType = "root";
	assert(createWorktreeUnavailableReason(&task, true, types) is null);
	task.parentTid = 2;
	assert(createWorktreeUnavailableReason(&task, true, types)
		== "CreateWorktree is only available to top-level tasks");
	task.parentTid = 0;
	task.worktreeTid = 1;
	assert(createWorktreeUnavailableReason(&task, true, types) == "This task already has a worktree");
	task.worktreeTid = 0;
	task.projectPath = nonGit;
	assert(createWorktreeUnavailableReason(&task, false, types) == "This task's project is not a Git checkout");
	task.projectPath = repo;
	task.taskType = "child";
	assert(createWorktreeUnavailableReason(&task, true, types)
		== "Task type 'child' has no workflow that uses a worktree");
}

version (unittest) private final class WorktreeAllocatorFixture
{
	enum root = 1, child = 2;

	string repo;
	TreeTurns turns;
	TaskTable tasks;
	int[] persistedOwners;
	WorktreeAllocator allocator;
	Exception planFailure;
	string[] cleanupFailures;

	this(scope ref const(ScopedEnv) gitEnv, string scratch, WorktreeAllocator.Runner runner = null,
		WorktreeAllocator.HeadReader readHead = null, WorktreeAllocator.RollbackRunner rollback = null)
	{
		repo = setupWorktreeAllocatorTestRepo(gitEnv, buildPath(scratch, "repo"));
		tasks[root] = TaskData(root, "ws", repo);
		tasks[child] = TaskData(child, "ws", repo);
		tasks[child].parentTid = root;
		turns = new TreeTurns;
		allocator = new WorktreeAllocator(WorktreeAllocatorHost(
			getTask: (int tid) => getTaskFromMap(&tasks, tid),
			persistWorktreeTid: (int tid, int ownerTid) {
				assert(tid == child);
				persistedOwners ~= ownerTid;
			},
			findRootTid: (int tid) => findRootTid(tasks, tid),
			taskDirFor: (int tid, string workspace, string projectPath) {
				if (planFailure !is null)
					throw planFailure;
				return taskDir(tid);
			},
			worktreePath: (const TaskData* td) => worktreePath(td.worktreeTid),
			preparationCleanupFailed: (int tid, string message) {
				assert(tid == child);
				cleanupFailures ~= message;
			},
		), turns, runner, readHead, rollback);
	}

	string taskDir(int tid)
	{
		import std.path : dirName;

		return buildPath(repo.dirName, format!"task-%d"(tid));
	}

	string worktreePath(int tid)
	{
		return worktreePathForTaskDir(taskDir(tid));
	}
}

@("Child placement preflight agrees with the allocator for every edge mode")
unittest
{
	import std.traits : EnumMembers;

	alias Fixture = WorktreeAllocatorFixture;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("wa-placement");
	auto fixture = new Fixture(gitEnv, scratch.path);
	foreach (parentOwner; [0, Fixture.root])
	{
		fixture.tasks[Fixture.root].worktreeTid = parentOwner;
		auto parent = &fixture.tasks[Fixture.root];
		foreach (mode; [EnumMembers!WorktreeMode])
		{
			auto plan = fixture.allocator.plan(Fixture.root, Fixture.child, "ws", fixture.repo, mode);
			assert(inheritsMainCheckout(parent, mode) == (plan == WorktreePlan.init));
			final switch (mode)
			{
			case WorktreeMode.inherit:
				assert(plan.ownerTid == parentOwner);
				break;
			case WorktreeMode.require:
				assert(plan.ownerTid == Fixture.root);
				break;
			case WorktreeMode.fork:
				assert(plan.ownerTid == Fixture.child);
				break;
			}
		}
	}
}

@("Validated require and fork wait for the tree turn")
unittest
{
	import cydo.foundation.testing : drainNextTicks;
	import ae.utils.promise.await : awaitSync;

	alias Fixture = WorktreeAllocatorFixture;
	auto gitEnv = testGitEnvironment();
	foreach (mode; [WorktreeMode.require, WorktreeMode.fork])
	{
		auto scratch = TestDir("wa-held");
		auto fixture = new Fixture(gitEnv, scratch.path);
		auto owner = mode == WorktreeMode.require ? Fixture.root : Fixture.child;
		fixture.turns.acquire(Fixture.root);
		size_t validations;
		auto attempt = fixture.allocator.reserve(Fixture.child, {
			++validations;
			return Nullable!PreparationCancellation.init;
		});
		auto prepared = fixture.allocator.prepareAttempt(attempt,
			PreparationRequest(Fixture.child, Fixture.root, "ws", fixture.repo, mode), (PreparationOutcome result) {
				if (result.failure !is null)
					throw result.failure;
				fixture.allocator.assign(Fixture.child, result.ownerTid);
			});
		drainNextTicks();
		assert(validations == 0 && !exists(fixture.worktreePath(owner)));
		assert(fixture.tasks[Fixture.child].worktreeTid == 0);
		fixture.turns.release(Fixture.root);
		prepared.awaitSync();
		assert(validations == 2 && !fixture.turns.held(Fixture.root));
		assert(fixture.tasks[Fixture.child].worktreeTid == owner);
		assert(fixture.persistedOwners == [owner]);
		assert(checkedTestGit(["-C", fixture.worktreePath(owner), "branch", "--show-current"]).strip
			== format!"cydo/%d"(owner));
	}
}

@("Preparation reserves once and settles before rollback")
unittest
{
	import ae.utils.promise.await : awaitSync;
	import cydo.foundation.testing : drainNextTicks;

	alias Fixture = WorktreeAllocatorFixture;
	auto gitEnv = testGitEnvironment();
	foreach (beforeTurn; [true, false])
	{
		auto scratch = TestDir("wa-attempt");
		auto job = new Promise!PreparedWorktree;
		auto rollback = new Promise!Exception;
		string[] events;
		auto fixture = new Fixture(gitEnv, scratch.path, (PreparedWorktree delegate() run) {
			events ~= "prepare";
			return job;
		}, null, (Exception delegate() run) {
			events ~= "rollback";
			return rollback;
		});
		auto allocator = fixture.allocator;
		fixture.turns.acquire(Fixture.root);
		Nullable!PreparationCancellation stale;
		auto attempt = allocator.reserve(Fixture.child, () => stale);
		assert(allocator.reserve(Fixture.child, () => stale) is null);
		auto prepared = allocator.prepareAttempt(attempt, PreparationRequest(Fixture.child, Fixture.root,
			"ws", fixture.repo, WorktreeMode.fork), (PreparationOutcome result) {
				assert(result.kind == PreparationOutcome.Kind.cancelled);
				assert(result.cancellation == PreparationCancellation(PreparationCause.stop, "test stop"));
				assert(allocator.reserved(Fixture.child) != beforeTurn);
				events ~= "settle";
			});
		if (beforeTurn)
			stale = nullable(PreparationCancellation(PreparationCause.stop, "test stop"));
		fixture.turns.release(Fixture.root);
		drainNextTicks();
		if (beforeTurn)
			assert(events == ["settle"]);
		else
		{
			assert(events == ["prepare"]);
			stale = nullable(PreparationCancellation(PreparationCause.stop, "test stop"));
			auto replacement = allocator.reserve(Fixture.child, () => Nullable!PreparationCancellation.init);
			assert(replacement !is null && replacement !is attempt);
			stale.nullify();
			job.fulfill(PreparedWorktree(Fixture.child));
			drainNextTicks();
			assert(events == ["prepare", "settle", "rollback"] && fixture.turns.held(Fixture.root));
			rollback.fulfill(new Exception("cleanup failed"));
		}
		prepared.awaitSync();
		assert(!fixture.turns.held(Fixture.root));
		assert(fixture.cleanupFailures == (beforeTurn ? [] : ["cleanup failed"]));
	}
}

@("Preparation classifies worker results without catching runner or settlement exceptions")
unittest
{
	import ae.utils.promise.await : awaitSync;
	import std.exception : collectException;
	import std.traits : EnumMembers;

	alias Fixture = WorktreeAllocatorFixture;
	auto gitEnv = testGitEnvironment();
	enum Case { planFailure, workerFailure, runnerException, settlementException }
	foreach (scenario; [EnumMembers!Case])
	{
		auto scratch = TestDir("wa-outcome");
		auto fault = new Exception("injected attempt failure");
		size_t runs, settlements;
		auto fixture = new Fixture(gitEnv, scratch.path, (PreparedWorktree delegate() run) {
			++runs;
			if (scenario == Case.runnerException)
				throw fault;
			return resolve(PreparedWorktree(failure: new WorktreePreparationFailure(fault)));
		});
		if (scenario == Case.planFailure)
			fixture.planFailure = fault;
		auto attempt = fixture.allocator.reserve(Fixture.child, () => Nullable!PreparationCancellation.init);
		auto prepared = fixture.allocator.prepareAttempt(attempt, PreparationRequest(Fixture.child, Fixture.root,
			"ws", fixture.repo, WorktreeMode.fork), (PreparationOutcome result) {
				++settlements;
				assert(result.kind == PreparationOutcome.Kind.failed && result.failure.next is fault);
				if (scenario == Case.settlementException)
					throw fault;
			});
		auto escaped = collectException(prepared.awaitSync());
		assert(escaped is (scenario == Case.runnerException || scenario == Case.settlementException ? fault : null));
		assert(runs == (scenario == Case.planFailure ? 0 : 1));
		assert(settlements == (scenario == Case.runnerException ? 0 : 1));
		assert(!fixture.turns.held(Fixture.root));
	}
}

unittest // An outstanding creation leaves the event loop free to run other callbacks.
{
	import ae.net.asockets : onNextTick, socketManager;
	import cydo.foundation.testing : drainNextTicks;

	alias Fixture = WorktreeAllocatorFixture;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("wa-gated-prepare");
	auto gate = new Promise!void;
	auto fixture = new Fixture(gitEnv, scratch.path,
		(PreparedWorktree delegate() job) => gate.then(() => job()));
	auto plan = fixture.allocator.plan(Fixture.root, Fixture.child, "ws", fixture.repo, WorktreeMode.fork);
	bool completed;
	fixture.allocator.prepare(plan, false).then((PreparedWorktree prepared) {
		assert(prepared.failure is null);
		completed = true;
	});
	bool tickRan;
	onNextTick(socketManager, { tickRan = true; });
	drainNextTicks();
	assert(tickRan);
	assert(!completed);
	assert(!exists(fixture.worktreePath(Fixture.child)));

	gate.fulfill();
	socketManager.loop();
	assert(completed);
	assert(exists(fixture.worktreePath(Fixture.child)));
}

unittest // The default runner prepares a real checkout and its continuation assigns it.
{
	import core.thread : Thread;
	import ae.net.asockets : socketManager;

	alias Fixture = WorktreeAllocatorFixture;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("wa-threaded-prepare");
	auto mainThread = Thread.getThis();
	Thread workerThread;
	auto fixture = new Fixture(gitEnv, scratch.path, null, (string path) {
		workerThread = Thread.getThis();
		return WorktreeAllocator.readWorktreeHead(path);
	});
	auto plan = fixture.allocator.plan(Fixture.root, Fixture.child, "ws", fixture.repo, WorktreeMode.fork);
	string head;
	fixture.allocator.prepare(plan, true).then((PreparedWorktree prepared) {
		assert(prepared.failure is null);
		head = prepared.head;
		fixture.allocator.assign(Fixture.child, prepared.ownerTid);
	});
	assert(fixture.tasks[Fixture.child].worktreeTid == 0);
	assert(fixture.persistedOwners.length == 0);
	socketManager.loop();
	assert(workerThread !is null && workerThread !is mainThread,
		"Default worktree runner must execute the job off the event-loop thread");

	auto path = fixture.worktreePath(Fixture.child);
	assert(checkedTestGit(["-C", path, "branch", "--show-current"]).strip == "cydo/2");
	assert(head == checkedTestGit(["-C", path, "rev-parse", "HEAD"]).strip);
	assert(fixture.tasks[Fixture.child].worktreeTid == Fixture.child);
	assert(fixture.persistedOwners == [Fixture.child]);
}

unittest // Shipped steward type is CreateWorktree-eligible.
{
	import cydo.domain.task_types.definition : loadTaskTypes, packagedTaskTypesPath;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("wa-steward");
	initTestRepo(gitEnv, scratch.path);

	auto shipped = loadTaskTypes(packagedTaskTypesPath());
	auto td = TaskData(10, "local", scratch.path);
	td.taskType = "steward";
	assert(createWorktreeUnavailableReason(&td, true, shipped.types) is null);
}
