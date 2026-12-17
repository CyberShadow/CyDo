module cydo.workflow.workspace.worktree_allocator;


version (unittest) import std.path : buildPath;

version (unittest) import cydo.foundation.testing : initTestRepo, checkedTestGit, testGitEnvironment, ScopedEnv, TestDir;

import std.file : exists, mkdirRecurse;
import std.format : format;
import std.logger : infof;
import std.string : strip;

import ae.utils.promise : Promise, resolve;
import ae.utils.promise.concurrency : threadAsync;

import cydo.foundation.process : executeDetached;
import cydo.workflow.workspace.tree_turns : TreeTurns;

import cydo.domain.task_types.definition : TaskTypeDef, WorktreeMode, computeReachesRequiredWorktree;
import cydo.domain.tasks.model : TaskData, TaskTable, worktreePathForTaskDir;
import cydo.workflow.workspace.worktree : addWorktree;
import cydo.workflow.workspace.worktree_dedup : automaticallyDedupWorktree;

package(cydo):

string createWorktreeUnavailableReason(const TaskData* td, const(TaskTypeDef)[] types)
{
	if (td.parentTid > 0)
		return "CreateWorktree is only available to top-level tasks";
	if (td.worktreeTid != 0)
		return "This task already has a worktree";
	if (!td.isGitCheckout)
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

struct PreparedWorktree
{
	int ownerTid;
	string head;
	WorktreePreparationFailure failure;
	Exception headFailure;
}

class WorktreeAllocator
{
	alias HeadReader = string delegate(string path);
	alias Runner = Promise!PreparedWorktree delegate(PreparedWorktree delegate());

	private WorktreeAllocatorHost host_;
	private TreeTurns turns_;
	private Runner run_;
	private HeadReader readHead_;

	this(WorktreeAllocatorHost host, TreeTurns turns, Runner run = null, HeadReader readHead = null)
	{
		host_ = host;
		readHead_ = readHead !is null ? readHead : (string path) => readWorktreeHead(path);
		turns_ = turns;
		run_ = run !is null ? run : (PreparedWorktree delegate() job) => threadAsync(job);
	}

	WorktreePlan plan(int parentTid, int childTid, string workspace, string projectPath, WorktreeMode mode)
	{
		auto parent = parentTid > 0 ? host_.getTask(parentTid) : null;
		final switch (mode)
		{
		case WorktreeMode.inherit:
			if (parent is null || parent.worktreeTid == 0)
				return WorktreePlan.init;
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
		if (!plan.create && (!captureHead || plan.ownerTid == 0))
			return resolve(PreparedWorktree(plan.ownerTid));

		return run_(makeJob(plan, captureHead, readHead_)).then((PreparedWorktree result) {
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

	void setupForEdge(int childTid, int parentTid, WorktreeMode mode)
	{
		auto child = host_.getTask(childTid);
		assert(child !is null, "Worktree setup requires an existing child");
		if (mode == WorktreeMode.fork && child.worktreeTid > 0)
			return;

		WorktreePlan planned;
		try
		{
			auto source = mode == WorktreeMode.require && parentTid > 0
				? host_.getTask(parentTid) : child;
			assert(source !is null, "Required worktree needs an existing parent task");
			planned = plan(parentTid, childTid, source.workspace, source.projectPath, mode);
			if (mode == WorktreeMode.require)
			{
				auto root = host_.findRootTid(parentTid > 0 ? parentTid : childTid);
				if (planned.ownerTid == root && turns_.held(root))
					throw new Exception(format!"Worktrees of task tree %d are being changed; try again"(root));
			}
			if (planned.create)
			{
				createWorktree(planned);
				finishCreation(planned);
			}
		}
		catch (Exception e)
			throw new WorktreePreparationFailure(e);

		assign(childTid, planned.ownerTid);
	}

private:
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
	if (adopt)
	{
		allocator.setupForEdge(2, 1, WorktreeMode.require);
		assert(tasks[1].worktreeTid == 0);
		assert(tasks[2].worktreeTid == 1);
		assert(1 !in persisted);
		assert(persisted[2] == 1);
		assert(exists(worktree));
	}

	allocator.setupForEdge(1, 0, WorktreeMode.require);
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
	assert(createWorktreeUnavailableReason(&task, types) is null);
	task.parentTid = 2;
	assert(createWorktreeUnavailableReason(&task, types)
		== "CreateWorktree is only available to top-level tasks");
	task.parentTid = 0;
	task.worktreeTid = 1;
	assert(createWorktreeUnavailableReason(&task, types) == "This task already has a worktree");
	task.worktreeTid = 0;
	task.projectPath = nonGit;
	assert(createWorktreeUnavailableReason(&task, types) == "This task's project is not a Git checkout");
	task.projectPath = repo;
	task.taskType = "child";
	assert(createWorktreeUnavailableReason(&task, types)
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

	this(scope ref const(ScopedEnv) gitEnv, string scratch, WorktreeAllocator.Runner runner = null,
		WorktreeAllocator.HeadReader readHead = null)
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
			taskDirFor: (int tid, string workspace, string projectPath) => taskDir(tid),
			worktreePath: (const TaskData* td) => worktreePath(td.worktreeTid),
		), turns, runner, readHead);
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

unittest // Synchronous require refuses to create the root worktree while its turn is held.
{
	import std.algorithm.searching : canFind;
	import std.exception : collectException;

	alias Fixture = WorktreeAllocatorFixture;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("wa-held-require");
	auto fixture = new Fixture(gitEnv, scratch.path);
	fixture.turns.acquire(Fixture.root);
	scope(exit) fixture.turns.release(Fixture.root);

	auto failure = collectException!WorktreePreparationFailure(
		fixture.allocator.setupForEdge(Fixture.child, Fixture.root, WorktreeMode.require));
	assert(failure !is null);
	assert(failure.msg.canFind("Worktrees of task tree 1 are being changed; try again"));
	assert(!exists(fixture.worktreePath(Fixture.root)));
	assert(checkedTestGit(["-C", fixture.repo, "branch", "--list", "cydo/1"]).strip.length == 0);
	assert(fixture.tasks[Fixture.child].worktreeTid == 0);
	assert(fixture.persistedOwners.length == 0);
}

unittest // A synchronous fork can run during a held turn and repeating it is a no-op.
{
	import ae.net.asockets : socketManager;

	alias Fixture = WorktreeAllocatorFixture;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("wa-held-fork");
	auto fixture = new Fixture(gitEnv, scratch.path);
	fixture.turns.acquire(Fixture.root);
	scope(exit) fixture.turns.release(Fixture.root);

	fixture.allocator.setupForEdge(Fixture.child, Fixture.root, WorktreeMode.fork);
	socketManager.loop();
	auto path = fixture.worktreePath(Fixture.child);
	assert(checkedTestGit(["-C", path, "branch", "--show-current"]).strip == "cydo/2");
	assert(fixture.tasks[Fixture.child].worktreeTid == Fixture.child);
	assert(fixture.persistedOwners == [Fixture.child]);

	fixture.allocator.setupForEdge(Fixture.child, Fixture.root, WorktreeMode.fork);
	assert(fixture.tasks[Fixture.child].worktreeTid == Fixture.child);
	assert(fixture.persistedOwners == [Fixture.child]);
	assert(checkedTestGit(["-C", path, "branch", "--show-current"]).strip == "cydo/2");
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
	assert(createWorktreeUnavailableReason(&td, shipped.types) is null);
}
