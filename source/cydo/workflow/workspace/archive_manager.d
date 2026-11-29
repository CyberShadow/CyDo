module cydo.workflow.workspace.archive_manager;

version (unittest) import cydo.foundation.testing : drainNextTicks, TestDir, initTestRepo, checkedTestGit, testGitEnvironment, ScopedEnv;

import std.conv : to;
import std.file : exists, isDir;
import std.format : format;
import std.logger : errorf, infof, warningf;
import std.path : buildPath;

import ae.net.asockets : onNextTick, socketManager;
import ae.net.http.websocket : WebSocketAdapter;
import ae.utils.promise : Promise, resolve;
import ae.utils.promise.concurrency : threadAsync;

import cydo.runtime.launch.sandbox : sharedTmpBaseDir, sharedTmpBasePath;
import cydo.domain.tasks.model : ArchiveState, taskArchiveState;
import cydo.domain.tasks.model : worktreePathForTaskDir;
import cydo.workflow.workspace.tree_turns : TreeTurns;
import cydo.workflow.workspace.worktree : archiveWorktree, hasArchiveRef, unarchiveWorktree;

package(cydo):

struct ArchiveTaskSnapshot
{
	int tid;
	int parentTid;
	bool archived;
	bool archiving;
	bool running;
	string workspace;
	string projectPath;
	bool virtualResource;
	int worktreeTid;
}

struct ArchiveManagerHost
{
	string sharedTmpBase;
	bool delegate(int tid, out ArchiveTaskSnapshot task) tryGetTask;
	ArchiveTaskSnapshot[int] delegate() snapshotTasks;
	string delegate(int tid, string workspace, string projectPath) tryTaskDir;
	bool delegate(int tid, bool archived, bool archiving) updateTaskState;
	void delegate(int tid, bool archived) persistArchived;
	void delegate(int tid) broadcastTaskUpdate;
	void delegate(WebSocketAdapter ws, int tid, string message) sendError;
	void delegate(int tid, bool archived) markArchiveQueued;
	int delegate(int childTid) pendingBatchParent;
}

struct WorktreeOp
{
	int tid;
	string worktreePath;
	string projectPath;
	string workspace;
	string taskDir;
}

enum ArchiveResourceKind { worktree, sharedTmp }

struct ArchiveResource
{
	ArchiveResourceKind kind;
	int tid;
}

struct ArchiveExecutionPlan
{
	int transitionTid;
	int rootTid;
	ArchiveState goal;
	WorktreeOp[] ops;
	string cleanupTmpPath;

	ArchiveResource[] resources() const
	{
		static assert(ArchiveExecutionPlan.tupleof.length == 5,
			"Map every filesystem effect to its archive resource");
		ArchiveResource[] touched;
		foreach (op; ops)
			touched ~= ArchiveResource(ArchiveResourceKind.worktree, op.tid);
		if (cleanupTmpPath.length)
			touched ~= ArchiveResource(ArchiveResourceKind.sharedTmp, rootTid);
		return touched;
	}
}

private struct ArchivePlanning
{
	ArchiveExecutionPlan plan;
	ArchiveTaskSnapshot[] stateRows;
	ArchiveTaskSnapshot[] pendingRows;
}

class ArchiveManager
{
	private struct ArchiveRequest
	{
		WebSocketAdapter ws;
		int tid;
		ArchiveState goal;
	}

	private TreeTurns turns_;
	private ArchiveManagerHost host_;
	private Promise!ArchiveState delegate(ArchiveExecutionPlan) runPlan_;

	this(ArchiveManagerHost host, TreeTurns turns,
		Promise!ArchiveState delegate(ArchiveExecutionPlan) runPlan = null)
	{
		host_ = host;
		turns_ = turns;
		runPlan_ = runPlan !is null ? runPlan : &executeTransitionPlan;
	}

	bool isTransitioning(int tid)
	{
		ArchiveTaskSnapshot task;
		return host_.tryGetTask(tid, task) && task.archiving;
	}

	void handleSetArchived(WebSocketAdapter ws, int tid, bool archived)
	{
		ArchiveTaskSnapshot task;
		if (!host_.tryGetTask(tid, task))
			return;

		infof("archive request: requestedTid=%d goal=%s archived=%s archiving=%s workspace='%s' projectPath='%s'",
			tid,
			archived ? "archived" : "unarchived",
			task.archived ? "true" : "false",
			task.archiving ? "true" : "false",
			task.workspace,
			task.projectPath);
		if (task.archiving)
		{
			host_.sendError(ws, tid, "Archive operation already in progress");
			return;
		}

		if (task.archived == archived)
			return;

		auto rootTid = findRootTid(tid);
		auto request = ArchiveRequest(ws, tid, cast(ArchiveState) archived);
		bool queued = turns_.held(rootTid);
		auto turn = turns_.acquire(rootTid);
		host_.markArchiveQueued(tid, archived);
		host_.broadcastTaskUpdate(tid);
		if (queued)
			infof("archive request queued: requestedTid=%d rootTid=%d goal=%s",
				tid, rootTid, request.goal);

		turn.then(() => runRequest(request))
			.then(() => turns_.release(rootTid))
			.except(&failFast);
	}

	private void failFast(Exception e)
	{
		onNextTick(socketManager, { throw e; });
	}

	private Promise!void runRequest(ArchiveRequest request)
	{
		auto tid = request.tid;
		auto archived = request.goal == ArchiveState.Archived;
		auto ws = request.ws;
		ArchiveTaskSnapshot task;
		if (!host_.tryGetTask(tid, task))
		{
			infof("archive request dropped: task missing: requestedTid=%d", tid);
			return resolve();
		}
		assert(task.archived != archived);

		Promise!void refuse(string message)
		{
			if (task.archiving && host_.updateTaskState(tid, task.archived, false))
				host_.broadcastTaskUpdate(tid);
			host_.sendError(ws, tid, message);
			return resolve();
		}

		auto tasks = host_.snapshotTasks();
		ArchivePlanning planning;
		try
			planning = planArchive(tasks, tid, request.goal);
		catch (Exception e)
		{
			errorf("Archive planning failed for tid=%d: %s", tid, e.msg);
			return refuse(format!"Archive operation failed: %s"(e.msg));
		}

		auto verb = archived ? "archive" : "unarchive";
		if (archived)
			foreach (candidate; planning.stateRows)
				if (candidate.running)
					return refuse(format!"Cannot %s: task %d is still running"(verb, candidate.tid));
		foreach (resource; planning.plan.resources())
			foreach (userTid; resourceUsers(tasks, resource))
				if (tasks[userTid].running)
					return refuse(format!"Cannot %s: task %d is still running"(verb, userTid));
		if (archived)
			foreach (candidate; planning.pendingRows)
				if (auto parentTid = host_.pendingBatchParent(candidate.tid))
					return refuse(format!"Task %d cannot be archived yet: its parent task %d has not received its result."
						(candidate.tid, parentTid));

		if (!host_.updateTaskState(tid, archived, true))
			return resolve();
		host_.persistArchived(tid, archived);
		host_.broadcastTaskUpdate(tid);

		return runPlan_(planning.plan).then((ArchiveState _) {
			if (host_.updateTaskState(tid, archived, false))
			{
				infof("archive transition completed: requestedTid=%d goal=%s archived=%s archiving=false",
					tid, archived ? "archived" : "unarchived",
					archived ? "true" : "false");
				host_.broadcastTaskUpdate(tid);
			}
		}, (Exception e) {
			errorf("Archive transition failed for tid=%d: %s", tid, e.msg);
			if (host_.updateTaskState(tid, !archived, false))
			{
				host_.persistArchived(tid, !archived);
				errorf("archive transition rolled back: requestedTid=%d revertedArchived=%s archiving=false",
					tid, !archived ? "true" : "false");
				host_.broadcastTaskUpdate(tid);
			}
			host_.sendError(ws, tid, format!"Archive operation failed: %s"(e.msg));
		});
	}

	int findRootTid(int tid)
	{
		return findRootTid(host_.snapshotTasks(), tid);
	}

private:
	ArchivePlanning planArchive(const ArchiveTaskSnapshot[int] tasks, int tid, ArchiveState goal)
	{
		auto task = tasks[tid];
		auto rootTid = findRootTid(tasks, tid);
		auto planning = ArchivePlanning(ArchiveExecutionPlan(tid, rootTid, goal), [task], [task]);
		if (task.virtualResource)
			return planning;

		void visitChildren(int parentTid, bool affected)
		{
			foreach (childTid, child; tasks)
				if (child.parentTid == parentTid)
				{
					planning.stateRows ~= child;
					auto archive = taskArchiveState(child.archived, child.virtualResource);
					if (affected && !archive.effective)
						planning.pendingRows ~= child;
					visitChildren(childTid, affected && !archive.inheritedByChildren);
				}
		}
		visitChildren(tid, true);
		if (isEffectivelyArchivedByAncestor(tasks, tid))
			return planning;

		foreach (candidate; planning.pendingRows)
		{
			if (candidate.virtualResource || (candidate.worktreeTid > 0 && candidate.worktreeTid != candidate.tid))
				continue;
			auto taskDir = host_.tryTaskDir(candidate.tid, candidate.workspace, candidate.projectPath);
			if (taskDir.length == 0)
				continue;
			auto wtPath = worktreePathForTaskDir(taskDir);
			if (goal == ArchiveState.Unarchived || (exists(wtPath) && isDir(wtPath)))
				planning.plan.ops ~= WorktreeOp(candidate.tid, wtPath, candidate.projectPath, candidate.workspace, taskDir);
		}
		if (tid == rootTid && goal == ArchiveState.Archived)
			planning.plan.cleanupTmpPath = buildPath(sharedTmpBasePath(host_.sharedTmpBase), "tmp-" ~ rootTid.to!string);

		infof("archive transition start: transitionTid=%d rootTid=%d goal=%s operationCount=%d",
			tid, rootTid, goal == ArchiveState.Archived ? "archived" : "unarchived",
			cast(int) planning.plan.ops.length);
		return planning;
	}

	int[] resourceUsers(const ArchiveTaskSnapshot[int] tasks, ArchiveResource resource)
	{
		int[] users;
		final switch (resource.kind)
		{
			case ArchiveResourceKind.sharedTmp:
				foreach (tid; tasks.byKey)
					if (findRootTid(tasks, tid) == resource.tid)
						users ~= tid;
				break;
			case ArchiveResourceKind.worktree:
				foreach (tid, task; tasks)
				{
					auto owner = &task;
					while (owner.virtualResource)
						owner = &tasks[owner.parentTid];
					if (tid == resource.tid || owner.worktreeTid == resource.tid)
						users ~= tid;
				}
				break;
		}
		return users;
	}

	package(cydo) Promise!ArchiveState executeTransitionPlan(ArchiveExecutionPlan plan)
	{
		return threadAsync({
			import std.file : exists, rmdirRecurse;

			try
			{
				if (plan.goal == ArchiveState.Archived)
				{
					if (plan.cleanupTmpPath.length)
						sharedTmpBaseDir(host_.sharedTmpBase);
					foreach (op; plan.ops)
					{
						auto archiveRef = format!"refs/cydo/worktree-archive/%d"(op.tid);
						infof("archive transition worktree op start: op=archive opTid=%d rootTid=%d workspace='%s' projectPath='%s' taskDir='%s' worktreePath='%s' archiveRef='%s'",
							op.tid, plan.rootTid, op.workspace, op.projectPath, op.taskDir, op.worktreePath, archiveRef);
						archiveWorktree(op.worktreePath, op.projectPath, op.tid);
						infof("archive transition worktree op success: op=archive opTid=%d rootTid=%d workspace='%s' projectPath='%s' taskDir='%s' worktreePath='%s' archiveRef='%s'",
							op.tid, plan.rootTid, op.workspace, op.projectPath, op.taskDir, op.worktreePath, archiveRef);
					}
					if (plan.cleanupTmpPath.length > 0 && exists(plan.cleanupTmpPath))
					{
						try
							rmdirRecurse(plan.cleanupTmpPath);
						catch (Exception e)
							warningf("archiveTransition: cleanup failed for tid=%d rootTid=%d path='%s': %s",
								plan.transitionTid, plan.rootTid, plan.cleanupTmpPath, e.msg);
					}
				}
				else
				{
					foreach (op; plan.ops)
					{
						auto archiveRef = format!"refs/cydo/worktree-archive/%d"(op.tid);
						if (!hasArchiveRef(op.projectPath, op.tid))
						{
							infof("archive transition worktree op skipped: op=unarchive opTid=%d rootTid=%d workspace='%s' projectPath='%s' taskDir='%s' worktreePath='%s' archiveRef='%s' reason='archive ref missing'",
								op.tid, plan.rootTid, op.workspace, op.projectPath, op.taskDir, op.worktreePath, archiveRef);
							continue;
						}
						infof("archive transition worktree op start: op=unarchive opTid=%d rootTid=%d workspace='%s' projectPath='%s' taskDir='%s' worktreePath='%s' archiveRef='%s'",
							op.tid, plan.rootTid, op.workspace, op.projectPath, op.taskDir, op.worktreePath, archiveRef);
						unarchiveWorktree(op.projectPath, op.tid, op.worktreePath);
						infof("archive transition worktree op success: op=unarchive opTid=%d rootTid=%d workspace='%s' projectPath='%s' taskDir='%s' worktreePath='%s' archiveRef='%s'",
							op.tid, plan.rootTid, op.workspace, op.projectPath, op.taskDir, op.worktreePath, archiveRef);
					}
				}
				infof("archive transition finish: transitionTid=%d rootTid=%d goal=%s operationCount=%d",
					plan.transitionTid, plan.rootTid,
					plan.goal == ArchiveState.Archived ? "archived" : "unarchived",
					cast(int) plan.ops.length);
				return plan.goal;
			}
			catch (Exception e)
			{
				errorf("archive transition error: transitionTid=%d rootTid=%d goal=%s operationCount=%d error=%s",
					plan.transitionTid, plan.rootTid,
					plan.goal == ArchiveState.Archived ? "archived" : "unarchived",
					cast(int) plan.ops.length, e.msg);
				throw e;
			}
		});
	}

	bool isEffectivelyArchivedByAncestor(const ArchiveTaskSnapshot[int] tasks, int tid)
	{
		int current = tid;
		for (;;)
		{
			auto task = current in tasks;
			if (task is null)
				return false;
			int parent = task.parentTid;
			if (parent <= 0 || parent == current)
				return false;
			auto parentTask = parent in tasks;
			if (parentTask is null)
				return false;
			if (taskArchiveState(parentTask.archived, parentTask.virtualResource).inheritedByChildren)
				return true;
			current = parent;
		}
	}

	int findRootTid(const ArchiveTaskSnapshot[int] tasks, int tid)
	{
		int current = tid;
		for (;;)
		{
			auto task = current in tasks;
			if (task is null)
				return current;
			if (task.parentTid <= 0 || task.parentTid == current)
				return current;
			current = task.parentTid;
		}
	}
}

unittest
{
	import std.file : mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import ae.utils.promise : reject, resolve;

	ArchiveTaskSnapshot[int] tasks;
	bool runnerCalled;
	ArchiveExecutionPlan capturedPlan;
	auto scratch = TestDir("am");
	auto scratchDir = scratch.path;

	auto sharedFixture = TestDir("st");
	auto host = ArchiveManagerHost(
		sharedTmpBase: sharedFixture.path,
		tryGetTask: (int tid, out ArchiveTaskSnapshot task) {
			auto taskPtr = tid in tasks;
			if (taskPtr is null)
				return false;
			task = *taskPtr;
			return true;
		},
		snapshotTasks: () => tasks.dup,
		tryTaskDir: (int tid, string workspace, string projectPath) {
			return buildPath(scratchDir, "task-" ~ tid.to!string);
		},
		updateTaskState: (int tid, bool archived, bool archiving) {
			auto taskPtr = tid in tasks;
			if (taskPtr is null)
				return false;
			taskPtr.archived = archived;
			taskPtr.archiving = archiving;
			return true;
		},
		persistArchived: (int tid, bool archived) {},
		broadcastTaskUpdate: (int tid) {},
		sendError: (WebSocketAdapter ws, int tid, string message) {},
		markArchiveQueued: (int tid, bool goal) { tasks[tid].archiving = true; },
		pendingBatchParent: (int childTid) => 0,
	);

	auto manager = new ArchiveManager(host, new TreeTurns, (ArchiveExecutionPlan plan) {
		runnerCalled = true;
		capturedPlan = plan;
		tasks = null;
		return resolve(plan.goal);
	});

	tasks[1] = ArchiveTaskSnapshot(1, 0, false, false, false, "ws", "/repo");
	tasks[2] = ArchiveTaskSnapshot(2, 1, false, false, false, "ws", "/repo");
	foreach (tid; [1, 2])
	{
		auto taskDir = host.tryTaskDir(tid, "ws", "/repo");
		mkdirRecurse(taskDir);
		mkdirRecurse(worktreePathForTaskDir(taskDir));
	}

	manager.handleSetArchived(null, 1, true);
	drainNextTicks();

	assert(runnerCalled);
	assert(capturedPlan.transitionTid == 1);
	assert(capturedPlan.rootTid == 1);
	assert(capturedPlan.goal == ArchiveState.Archived);
	assert(capturedPlan.ops.length == 2);
	assert(capturedPlan.ops[0].tid == 1);
	assert(capturedPlan.ops[1].tid == 2);
	assert(capturedPlan.cleanupTmpPath == buildPath(sharedTmpBaseDir(sharedFixture.path), "tmp-1"));
}

version(unittest)
{
	string setupArchiveManagerTestRepo(scope ref const(ScopedEnv) gitEnv, string repoDir)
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

}

unittest
{
	import ae.utils.promise : reject;

	ArchiveTaskSnapshot[int] tasks;
	bool runnerCalled;
	bool[] persistedStates;
	int[] broadcasts;
	string[] errors;

	auto sharedFixture = TestDir("st");
	auto host = ArchiveManagerHost(
		sharedTmpBase: sharedFixture.path,
		tryGetTask: (int tid, out ArchiveTaskSnapshot task) {
			auto taskPtr = tid in tasks;
			if (taskPtr is null)
				return false;
			task = *taskPtr;
			return true;
		},
		snapshotTasks: () => tasks.dup,
		tryTaskDir: (int tid, string workspace, string projectPath) => "",
		updateTaskState: (int tid, bool archived, bool archiving) {
			auto taskPtr = tid in tasks;
			if (taskPtr is null)
				return false;
			taskPtr.archived = archived;
			taskPtr.archiving = archiving;
			return true;
		},
		persistArchived: (int tid, bool archived) {
			assert(tid == 1);
			persistedStates ~= archived;
		},
		broadcastTaskUpdate: (int tid) {
			broadcasts ~= tid;
		},
		sendError: (WebSocketAdapter ws, int tid, string message) {
			errors ~= message;
		},
		markArchiveQueued: (int tid, bool goal) { tasks[tid].archiving = true; },
		pendingBatchParent: (int childTid) => 0,
	);

	auto manager = new ArchiveManager(host, new TreeTurns, (ArchiveExecutionPlan plan) {
		runnerCalled = true;
		return reject!ArchiveState(new Exception("boom"));
	});

	tasks[1] = ArchiveTaskSnapshot(1, 0, false, false, false, "ws", "/repo");
	manager.handleSetArchived(null, 1, true);
	drainNextTicks();

	assert(runnerCalled);
	assert(tasks[1].archived == false);
	assert(tasks[1].archiving == false);
	assert(persistedStates == [true, false]);
	assert(broadcasts == [1, 1, 1]);
	assert(errors.length == 1);
	assert(errors[0] == "Archive operation failed: boom");
}

unittest
{
	ArchiveTaskSnapshot[int] tasks;
	bool runnerCalled;
	int persistCalls;
	int broadcastCalls;
	string[] errors;

	auto sharedFixture = TestDir("st");
	auto host = ArchiveManagerHost(
		sharedTmpBase: sharedFixture.path,
		tryGetTask: (int tid, out ArchiveTaskSnapshot task) {
			auto taskPtr = tid in tasks;
			if (taskPtr is null)
				return false;
			task = *taskPtr;
			return true;
		},
		snapshotTasks: () => tasks.dup,
		tryTaskDir: (int tid, string workspace, string projectPath) => "",
		updateTaskState: (int tid, bool archived, bool archiving) {
			auto taskPtr = tid in tasks;
			if (taskPtr is null)
				return false;
			taskPtr.archived = archived;
			taskPtr.archiving = archiving;
			return true;
		},
		persistArchived: (int tid, bool archived) {
			persistCalls++;
		},
		broadcastTaskUpdate: (int tid) {
			broadcastCalls++;
		},
		sendError: (WebSocketAdapter ws, int tid, string message) {
			errors ~= message;
		},
		markArchiveQueued: (int tid, bool goal) { tasks[tid].archiving = true; },
		pendingBatchParent: (int childTid) => 0,
	);

	auto manager = new ArchiveManager(host, new TreeTurns, (ArchiveExecutionPlan plan) {
		runnerCalled = true;
		return resolve(plan.goal);
	});

	tasks[1] = ArchiveTaskSnapshot(1, 0, false, false, false, "ws", "/repo");
	tasks[2] = ArchiveTaskSnapshot(2, 1, false, false, true, "ws", "/repo");

	manager.handleSetArchived(null, 1, true);
	drainNextTicks();

	assert(!runnerCalled);
	assert(tasks[1].archived == false);
	assert(tasks[1].archiving == false);
	assert(persistCalls == 0);
	assert(broadcastCalls == 2);
	assert(errors.length == 1);
	assert(errors[0] == "Cannot archive: task 2 is still running");
}

unittest
{
	import std.algorithm.searching : canFind;
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import ae.utils.promise : reject, resolve;

	auto gitEnv = testGitEnvironment();

	ArchiveTaskSnapshot[int] tasks;
	string taskDir;
	bool[] persistedStates;
	int[] broadcasts;
	string[] errors;

	auto repoDirScratch = TestDir("am");
	auto repoDir = setupArchiveManagerTestRepo(gitEnv, buildPath(repoDirScratch.path, "repo"));
	scope(exit)
	{
		if (exists(repoDir))
			rmdirRecurse(repoDir);
	}

	auto scratch = TestDir("am");
	auto scratchDir = scratch.path;

	taskDir = buildPath(scratchDir, "task-1");
	mkdirRecurse(worktreePathForTaskDir(taskDir));

	auto sharedFixture = TestDir("st");
	auto host = ArchiveManagerHost(
		sharedTmpBase: sharedFixture.path,
		tryGetTask: (int tid, out ArchiveTaskSnapshot task) {
			auto taskPtr = tid in tasks;
			if (taskPtr is null)
				return false;
			task = *taskPtr;
			return true;
		},
		snapshotTasks: () => tasks.dup,
		tryTaskDir: (int tid, string workspace, string projectPath) => taskDir,
		updateTaskState: (int tid, bool archived, bool archiving) {
			auto taskPtr = tid in tasks;
			if (taskPtr is null)
				return false;
			taskPtr.archived = archived;
			taskPtr.archiving = archiving;
			return true;
		},
		persistArchived: (int tid, bool archived) {
			persistedStates ~= archived;
		},
		broadcastTaskUpdate: (int tid) {
			broadcasts ~= tid;
		},
		sendError: (WebSocketAdapter ws, int tid, string message) {
			errors ~= message;
		},
		markArchiveQueued: (int tid, bool goal) { tasks[tid].archiving = true; },
		pendingBatchParent: (int childTid) => 0,
	);

	auto manager = new ArchiveManager(host, new TreeTurns, (ArchiveExecutionPlan plan) {
		try
		{
			foreach (op; plan.ops)
				archiveWorktree(op.worktreePath, op.projectPath, op.tid);
			return resolve(plan.goal);
		}
		catch (Exception e)
			return reject!ArchiveState(e);
	});

	tasks[1] = ArchiveTaskSnapshot(1, 0, false, false, false, "ws", repoDir);

	manager.handleSetArchived(null, 1, true);
	drainNextTicks();

	assert(tasks[1].archived == false);
	assert(tasks[1].archiving == false);
	assert(persistedStates == [true, false]);
	assert(broadcasts == [1, 1, 1]);
	assert(errors.length == 1);
	assert(errors[0].canFind("Archive operation failed: archiveWorktree: rev-parse HEAD failed"));
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import std.process : execute;
	import ae.utils.promise : resolve;

	auto gitEnv = testGitEnvironment();

	ArchiveTaskSnapshot[int] tasks;
	string[int] taskDirs;

	auto repoDirScratch = TestDir("am");
	auto repoDir = setupArchiveManagerTestRepo(gitEnv, buildPath(repoDirScratch.path, "repo"));
	scope(exit)
	{
		if (exists(repoDir))
			rmdirRecurse(repoDir);
	}

	auto scratch = TestDir("am");
	auto scratchDir = scratch.path;

	taskDirs[1] = buildPath(scratchDir, "task-1");
	mkdirRecurse(taskDirs[1]);
	auto worktreePath = worktreePathForTaskDir(taskDirs[1]);
	checkedTestGit(["-C", repoDir, "worktree", "add", "--detach", worktreePath]);

	auto sharedFixture = TestDir("st");
	auto host = ArchiveManagerHost(
		sharedTmpBase: sharedFixture.path,
		tryGetTask: (int tid, out ArchiveTaskSnapshot task) {
			auto taskPtr = tid in tasks;
			if (taskPtr is null)
				return false;
			task = *taskPtr;
			return true;
		},
		snapshotTasks: () => tasks.dup,
		tryTaskDir: (int tid, string workspace, string projectPath) {
			auto taskDir = tid in taskDirs;
			return taskDir is null ? "" : *taskDir;
		},
		updateTaskState: (int tid, bool archived, bool archiving) => (tid in tasks) !is null,
		persistArchived: (int tid, bool archived) {},
		broadcastTaskUpdate: (int tid) {},
		sendError: (WebSocketAdapter ws, int tid, string message) {
			assert(false, message);
		},
		markArchiveQueued: (int tid, bool goal) { tasks[tid].archiving = true; },
		pendingBatchParent: (int childTid) => 0,
	);

	auto manager = new ArchiveManager(host, new TreeTurns, (ArchiveExecutionPlan plan) {
		tasks = null;
		taskDirs = null;
		foreach (op; plan.ops)
			archiveWorktree(op.worktreePath, op.projectPath, op.tid);
		return resolve(plan.goal);
	});

	tasks[1] = ArchiveTaskSnapshot(1, 0, false, false, false, "ws", repoDir);

	manager.handleSetArchived(null, 1, true);
	drainNextTicks();
	assert(!exists(worktreePath));
	assert(hasArchiveRef(repoDir, 1));
}

version (unittest)
private class ArchiveQueueFixture
{
	import std.typecons : Tuple, tuple;

	alias PlanCall = Tuple!(int, ArchiveState);
	string repoDir;
	ArchiveTaskSnapshot[int] tasks;
	string[int] taskDirs;
	PlanCall[] plans;
	int failingTaskDirTid;
	ArchiveExecutionPlan lastPlan;
	bool executePlans = true;
	int[int] pendingBatchParents;
	int[] pendingResultLookups;
	Tuple!(int, bool)[] writes;
	Tuple!(int, string)[] errors;
	bool[int] queuedGoals;
	TreeTurns turns;
	WorktreeOp[] latestPlanOps;
	ArchiveManager manager;
	PlanCall heldPlan;
	Promise!void gate;

	this(scope ref const(ScopedEnv) gitEnv, string path)
	{
		repoDir = setupArchiveManagerTestRepo(gitEnv, buildPath(path, "repo"));
		auto host = ArchiveManagerHost(
			sharedTmpBase: path,
			tryGetTask: (int tid, out ArchiveTaskSnapshot task) {
				auto current = tid in tasks;
				if (current is null)
					return false;
				task = *current;
				return true;
			},
			snapshotTasks: () => tasks.dup,
			tryTaskDir: (int tid, string workspace, string projectPath) {
				if (tid == failingTaskDirTid)
					throw new Exception("Cannot resolve task directory");
				return taskDirs.get(tid, "");
			},
			updateTaskState: (int tid, bool archived, bool archiving) {
				tasks[tid].archived = archived;
				tasks[tid].archiving = archiving;
				return true;
			},
			persistArchived: (int tid, bool archived) {
				assert(tid in tasks);
				writes ~= tuple(tid, archived);
			},
			broadcastTaskUpdate: (int tid) { assert(tid in tasks); },
			sendError: (WebSocketAdapter ws, int tid, string message) {
				errors ~= tuple(tid, message);
			},
			markArchiveQueued: (int tid, bool goal) {
				tasks[tid].archiving = true;
				queuedGoals[tid] = goal;
			},
			pendingBatchParent: (int tid) {
				assert(tid in tasks);
				pendingResultLookups ~= tid;
				return pendingBatchParents.get(tid, 0);
			},
		);
		turns = new TreeTurns;
		manager = new ArchiveManager(host, turns, (ArchiveExecutionPlan plan) {
			latestPlanOps = plan.ops;
			auto call = tuple(plan.transitionTid, plan.goal);
			plans ~= call;
			lastPlan = plan;
			if (!executePlans)
				return resolve(plan.goal);
			if (call == heldPlan)
				return gate.then(() => manager.executeTransitionPlan(plan));
			return manager.executeTransitionPlan(plan);
		});
	}

	void addTask(int tid, int parentTid = 0, bool virtualResource = false, int worktreeTid = 0)
	{
		import std.file : mkdirRecurse;
		import std.path : dirName;

		if (!virtualResource && worktreeTid == 0)
			worktreeTid = tid;
		tasks[tid] = ArchiveTaskSnapshot(tid, parentTid, false, false, false, "ws", repoDir, virtualResource, worktreeTid);
		if (virtualResource)
			return;
		taskDirs[tid] = buildPath(repoDir.dirName, "task-" ~ tid.to!string);
		mkdirRecurse(taskDirs[tid]);
		if (worktreeTid == tid)
			checkedTestGit(["-C", repoDir, "worktree", "add", "--detach", worktreePath(tid)]);
	}

	void addSharingTask(int tid, int parentTid, int worktreeTid)
	{
		addTask(tid, parentTid, false, worktreeTid);
	}

	string worktreePath(int tid)
	{
		return worktreePathForTaskDir(taskDirs[tid]);
	}

	bool registeredWorktree(int tid)
	{
		import std.algorithm.searching : canFind;

		auto worktrees = checkedTestGit(["-C", repoDir, "worktree", "list", "--porcelain"]);
		return worktrees.canFind("worktree " ~ worktreePath(tid) ~ "\n");
	}

	void request(int tid, bool archived)
	{
		manager.handleSetArchived(null, tid, archived);
	}

	void hold(int tid, ArchiveState goal)
	{
		heldPlan = tuple(tid, goal);
		gate = new Promise!void;
	}

	void release()
	{
		gate.fulfill();
		socketManager.loop();
	}

	void archiveOwner(int owner, int forkTid)
	{
		request(owner, true);
		socketManager.loop();
		assert(errors.length == 0);
		assert(tasks[owner].archived && !tasks[owner].archiving);
		assert(!tasks[forkTid].archived && !tasks[forkTid].archiving);
		assert(!exists(worktreePath(owner)) && hasArchiveRef(repoDir, owner));
		assert(!exists(worktreePath(forkTid)) && hasArchiveRef(repoDir, forkTid));
		plans = null;
		writes = null;
	}
}

unittest // A fork archive waits for the owner's in-flight restore.
{
	import std.typecons : tuple;

	enum owner = 1, forkTid = 2;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-owner-first");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(owner);
	fixture.addTask(forkTid, owner);
	fixture.archiveOwner(owner, forkTid);

	auto restore = tuple(owner, ArchiveState.Unarchived);
	auto archiveFork = tuple(forkTid, ArchiveState.Archived);
	fixture.hold(owner, ArchiveState.Unarchived);
	fixture.request(owner, false);
	fixture.request(forkTid, true);
	drainNextTicks();

	assert(fixture.plans == [restore]);
	assert(!fixture.tasks[forkTid].archived && fixture.tasks[forkTid].archiving);
	assert(fixture.writes == [tuple(owner, false)]);
	assert(fixture.queuedGoals[forkTid]);

	fixture.release();
	assert(fixture.errors.length == 0);
	assert(fixture.plans == [restore, archiveFork]);
	assert(fixture.writes == [tuple(owner, false), tuple(forkTid, true)]);
	assert(!fixture.tasks[owner].archived && !fixture.tasks[owner].archiving);
	assert(fixture.tasks[forkTid].archived && !fixture.tasks[forkTid].archiving);
	assert(exists(fixture.worktreePath(owner)));
	assert(!exists(fixture.worktreePath(forkTid)) && !fixture.registeredWorktree(forkTid));
	assert(hasArchiveRef(fixture.repoDir, forkTid));
}

unittest // A queued planning failure clears the pending state and advances to the next request.
{
	import std.typecons : tuple;

	enum owner = 1, forkTid = 2, sibling = 3;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-queued-plan-failure");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(owner);
	fixture.addTask(forkTid, owner);
	fixture.addTask(sibling, owner);
	fixture.archiveOwner(owner, forkTid);

	auto restore = tuple(owner, ArchiveState.Unarchived);
	fixture.hold(owner, ArchiveState.Unarchived);
	fixture.request(owner, false);
	fixture.request(forkTid, true);
	fixture.request(sibling, true);
	drainNextTicks();
	assert(fixture.plans == [restore]);
	assert(fixture.tasks[forkTid].archiving && fixture.tasks[sibling].archiving);

	fixture.failingTaskDirTid = forkTid;
	fixture.release();
	auto error = tuple(forkTid, "Archive operation failed: Cannot resolve task directory");
	assert(fixture.errors == [error]);
	auto archiveSibling = tuple(sibling, ArchiveState.Archived);
	assert(fixture.plans == [restore, archiveSibling]);
	assert(fixture.writes == [tuple(owner, false), tuple(sibling, true)]);
	assert(!fixture.tasks[forkTid].archived && !fixture.tasks[forkTid].archiving);
	assert(exists(fixture.worktreePath(forkTid)));
	assert(fixture.tasks[sibling].archived && !fixture.tasks[sibling].archiving);
	assert(!exists(fixture.worktreePath(sibling)) && hasArchiveRef(fixture.repoDir, sibling));
}

unittest // An owner restore waits for the fork archive and leaves the fork archived.
{
	import std.typecons : tuple;

	enum owner = 1, forkTid = 2;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-fork-first");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(owner);
	fixture.addTask(forkTid, owner);
	fixture.archiveOwner(owner, forkTid);

	auto archiveFork = tuple(forkTid, ArchiveState.Archived);
	fixture.hold(forkTid, ArchiveState.Archived);
	fixture.request(forkTid, true);
	fixture.request(owner, false);
	drainNextTicks();

	assert(fixture.plans == [archiveFork]);
	assert(fixture.tasks[owner].archived && fixture.tasks[owner].archiving);
	assert(fixture.writes == [tuple(forkTid, true)]);

	fixture.release();
	assert(fixture.errors.length == 0);
	assert(fixture.plans == [archiveFork, tuple(owner, ArchiveState.Unarchived)]);
	assert(!fixture.tasks[owner].archived && !fixture.tasks[owner].archiving);
	assert(exists(fixture.worktreePath(owner)) && fixture.registeredWorktree(owner));
	assert(fixture.tasks[forkTid].archived && !fixture.tasks[forkTid].archiving);
	assert(!exists(fixture.worktreePath(forkTid)) && !fixture.registeredWorktree(forkTid));
	assert(hasArchiveRef(fixture.repoDir, forkTid));
}

unittest // Independent roots can finish while another root's plan is held.
{
	import std.typecons : tuple;

	enum first = 1, second = 2;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-independent-roots");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(first);
	fixture.addTask(second);

	fixture.hold(first, ArchiveState.Archived);
	fixture.request(first, true);
	fixture.request(second, true);
	socketManager.loop();

	assert(fixture.plans == [tuple(first, ArchiveState.Archived), tuple(second, ArchiveState.Archived)]);
	assert(fixture.tasks[first].archiving && exists(fixture.worktreePath(first)));
	assert(fixture.tasks[second].archived && !fixture.tasks[second].archiving);
	assert(!exists(fixture.worktreePath(second)) && hasArchiveRef(fixture.repoDir, second));

	fixture.release();
	assert(fixture.errors.length == 0);
	assert(fixture.tasks[first].archived && !fixture.tasks[first].archiving);
}

unittest // A queued archive checks whether its subtree is running at the head.
{
	import std.typecons : tuple;

	enum root = 1, child = 2, descendant = 3;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-queued-admission");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);
	fixture.addTask(child, root);
	fixture.addTask(descendant, child);

	auto archiveRoot = tuple(root, ArchiveState.Archived);
	fixture.hold(root, ArchiveState.Archived);
	fixture.request(root, true);
	fixture.request(child, true);
	drainNextTicks();
	assert(fixture.errors.length == 0);
	assert(fixture.tasks[child].archiving);
	fixture.tasks[descendant].running = true;

	fixture.release();
	assert(fixture.errors == [tuple(child, "Cannot archive: task 3 is still running")]);
	assert(!fixture.tasks[child].archived && !fixture.tasks[child].archiving);
	assert(fixture.plans == [archiveRoot]);
	assert(fixture.writes == [tuple(root, true)]);

	fixture.tasks[descendant].running = false;
	fixture.request(root, false);
	socketManager.loop();
	assert(fixture.plans == [archiveRoot, tuple(root, ArchiveState.Unarchived)]);
	assert(!fixture.tasks[root].archived && !fixture.tasks[root].archiving);
	assert(exists(fixture.worktreePath(root)));
	assert(fixture.errors.length == 1);
}

unittest // A queued archive under an archived root checks running descendants behind virtual rows.
{
	import std.typecons : tuple;

	enum root = 1, child = 2, virtualTid = 3, descendant = 4;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-queued-virtual-admission");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);
	fixture.addTask(child, root);
	fixture.addTask(virtualTid, child, true);
	fixture.addTask(descendant, virtualTid);

	fixture.hold(root, ArchiveState.Archived);
	fixture.request(root, true);
	fixture.request(child, true);
	drainNextTicks();
	assert(fixture.errors.length == 0);
	assert(fixture.tasks[root].archived && fixture.tasks[root].archiving);
	assert(!fixture.tasks[child].archived && fixture.tasks[child].archiving);
	fixture.tasks[descendant].running = true;

	fixture.release();
	assert(fixture.tasks[root].archived && !fixture.tasks[root].archiving);
	assert(fixture.errors == [tuple(child, "Cannot archive: task 4 is still running")]);
	assert(!fixture.tasks[child].archived && !fixture.tasks[child].archiving);
	assert(fixture.plans == [tuple(root, ArchiveState.Archived)]);
	assert(fixture.writes == [tuple(root, true)]);
}

unittest // Either goal is rejected when a request for the task is already queued.
{
	import std.typecons : tuple;

	enum root = 1, child = 2;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-queued-duplicate");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);
	fixture.addTask(child, root);

	fixture.hold(root, ArchiveState.Archived);
	fixture.request(root, true);
	fixture.request(child, true);
	fixture.request(child, true);
	fixture.request(child, false);
	drainNextTicks();

	auto duplicate = tuple(child, "Archive operation already in progress");
	assert(fixture.errors == [duplicate, duplicate]);

	fixture.release();
	assert(fixture.errors == [duplicate, duplicate]);
	assert(fixture.plans == [tuple(root, ArchiveState.Archived), tuple(child, ArchiveState.Archived)]);
	assert(fixture.writes == [tuple(root, true), tuple(child, true)]);
	assert(fixture.tasks[child].archived && !fixture.tasks[child].archiving);
}

unittest // A removed task is skipped and the next request still runs.
{
	import std.typecons : tuple;

	enum root = 1, removed = 2, sibling = 3;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-queued-missing");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);
	fixture.addTask(removed, root);
	fixture.addTask(sibling, root);

	auto archiveRoot = tuple(root, ArchiveState.Archived);
	fixture.hold(root, ArchiveState.Archived);
	fixture.request(root, true);
	fixture.request(removed, true);
	fixture.request(sibling, true);
	drainNextTicks();
	assert(fixture.tasks[removed].archiving && fixture.tasks[sibling].archiving);
	assert(fixture.plans == [archiveRoot]);
	fixture.tasks.remove(removed);
	fixture.taskDirs.remove(removed);

	fixture.release();
	assert(fixture.errors.length == 0);
	assert(fixture.plans == [archiveRoot, tuple(sibling, ArchiveState.Archived)]);
	assert(fixture.writes == [tuple(root, true), tuple(sibling, true)]);
	assert(fixture.tasks[sibling].archived && !fixture.tasks[sibling].archiving);

	fixture.request(root, false);
	socketManager.loop();
	assert(fixture.plans == [archiveRoot, tuple(sibling, ArchiveState.Archived),
		tuple(root, ArchiveState.Unarchived)]);
	assert(!fixture.tasks[root].archived && !fixture.tasks[root].archiving);
	assert(fixture.errors.length == 0);
}

unittest // An archive waits for a worktree creator holding the root's turn.
{
	import std.file : mkdirRecurse;
	import std.typecons : tuple;
	import cydo.workflow.workspace.worktree : addWorktree;

	enum root = 1;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-after-worktree-creation");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	auto taskDir = buildPath(scratch.path, "task-1");
	fixture.tasks[root] = ArchiveTaskSnapshot(root, 0, false, false, false, "ws", fixture.repoDir);
	fixture.taskDirs[root] = taskDir;
	mkdirRecurse(taskDir);

	fixture.turns.acquire(root);
	drainNextTicks();
	auto checkout = fixture.worktreePath(root);
	addWorktree(fixture.repoDir, root, checkout);
	assert(fixture.registeredWorktree(root));

	fixture.request(root, true);
	drainNextTicks();
	assert(fixture.errors.length == 0);
	assert(!fixture.tasks[root].archived && fixture.tasks[root].archiving);
	assert(fixture.queuedGoals[root]);
	assert(fixture.plans.length == 0);
	assert(exists(checkout) && !hasArchiveRef(fixture.repoDir, root));

	fixture.turns.release(root);
	socketManager.loop();
	assert(fixture.errors.length == 0);
	assert(fixture.plans == [tuple(root, ArchiveState.Archived)]);
	assert(fixture.latestPlanOps == [WorktreeOp(root, checkout, fixture.repoDir, "ws", taskDir)]);
	assert(fixture.tasks[root].archived && !fixture.tasks[root].archiving);
	assert(hasArchiveRef(fixture.repoDir, root));
	assert(!exists(checkout) && !fixture.registeredWorktree(root));
}

unittest // A second archive request in the same tick is rejected on an initially free root.
{
	import std.typecons : tuple;

	enum root = 1;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-free-root-duplicate");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);

	fixture.request(root, true);
	fixture.request(root, true);
	assert(fixture.errors == [tuple(root, "Archive operation already in progress")]);

	socketManager.loop();
	assert(fixture.errors.length == 1);
	assert(fixture.plans == [tuple(root, ArchiveState.Archived)]);
	assert(fixture.writes == [tuple(root, true)]);
	assert(fixture.tasks[root].archived && !fixture.tasks[root].archiving);
}

@("Worktree archive ancestry is transparent through virtual task rows")
unittest
{
	import std.algorithm.iteration : map;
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

@("An archived ancestor suppresses filesystem changes during a queued child archive")
unittest
{
	import std.file : mkdirRecurse, write, readText;
	import std.typecons : tuple;

	enum root = 1, child = 2, virtualTid = 3, descendant = 4;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-probe");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);
	fixture.addTask(child, root);
	fixture.addTask(virtualTid, child, true);
	fixture.addTask(descendant, virtualTid);
	fixture.archiveOwner(root, child);

	auto sharedDir = buildPath(sharedTmpBaseDir(scratch.path), "tmp-1");
	mkdirRecurse(sharedDir);
	auto sentinel = buildPath(sharedDir, "sentinel");
	write(sentinel, "keep");

	fixture.hold(child, ArchiveState.Archived);
	fixture.request(child, true);
	fixture.request(root, false);
	drainNextTicks();
	assert(fixture.plans == [tuple(child, ArchiveState.Archived)]);
	assert(fixture.lastPlan.ops.length == 0);
	assert(fixture.lastPlan.cleanupTmpPath.length == 0);
	assert(fixture.lastPlan.resources().length == 0);
	assert(fixture.tasks[root].archiving && fixture.tasks[root].archived);
	fixture.release();

	assert(fixture.errors.length == 0);
	assert(fixture.plans == [tuple(child, ArchiveState.Archived), tuple(root, ArchiveState.Unarchived)]);
	assert(!fixture.tasks[root].archived && !fixture.tasks[root].archiving);
	assert(fixture.tasks[child].archived && !fixture.tasks[child].archiving);
	assert(fixture.registeredWorktree(root));
	assert(hasArchiveRef(fixture.repoDir, child) && hasArchiveRef(fixture.repoDir, descendant));
	assert(exists(sentinel), "Child archive deleted a sentinel from the archived root's shared temp directory");
	assert(readText(sentinel) == "keep");
}

@("A queued root archive leaves shared tmp intact while an archived branch is running")
unittest
{
	import std.file : mkdirRecurse, readText, write;
	import std.typecons : tuple;

	enum root = 1, branch = 2, descendant = 3, sibling = 4;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-running-branch");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);
	fixture.addTask(branch, root);
	fixture.addTask(descendant, branch);
	fixture.addTask(sibling, root);
	fixture.request(branch, true);
	socketManager.loop();
	assert(fixture.errors.length == 0);

	string branchRef(int tid)
	{
		return checkedTestGit(["-C", fixture.repoDir, "rev-parse",
			format!"refs/cydo/worktree-archive/%d"(tid)]);
	}
	auto branchCommit = branchRef(branch);
	auto descendantCommit = branchRef(descendant);
	auto tmp = buildPath(sharedTmpBaseDir(scratch.path), "tmp-1");
	mkdirRecurse(tmp);
	auto sentinel = buildPath(tmp, "sentinel");
	write(sentinel, "keep");

	fixture.hold(sibling, ArchiveState.Archived);
	fixture.request(sibling, true);
	fixture.request(root, true);
	drainNextTicks();
	assert(fixture.tasks[root].archiving && fixture.errors.length == 0);
	fixture.tasks[descendant].running = true;
	fixture.release();

	assert(fixture.errors == [tuple(root, "Cannot archive: task 3 is still running")]);
	assert(!fixture.tasks[root].archived && !fixture.tasks[root].archiving);
	assert(fixture.writes == [tuple(branch, true), tuple(sibling, true)]);
	assert(fixture.plans == [tuple(branch, ArchiveState.Archived), tuple(sibling, ArchiveState.Archived)]);
	assert(readText(sentinel) == "keep");
	assert(fixture.registeredWorktree(root));

	fixture.tasks[descendant].running = false;
	fixture.request(root, true);
	socketManager.loop();
	assert(fixture.errors.length == 1);
	assert(fixture.tasks[root].archived && !fixture.tasks[root].archiving);
	assert(!exists(sentinel) && !fixture.registeredWorktree(root));
	assert(fixture.lastPlan.ops.length == 1 && fixture.lastPlan.ops[0].tid == root);
	assert(branchRef(branch) == branchCommit && branchRef(descendant) == descendantCommit);
	assert(!exists(fixture.worktreePath(branch)) && !exists(fixture.worktreePath(descendant)));
}

@("A running archived virtual row blocks queued root tmp cleanup")
unittest
{
	import std.file : mkdirRecurse, readText, write;
	import std.typecons : tuple;

	enum root = 1, virtualTid = 2, sibling = 3;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-running-virtual");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);
	fixture.addTask(virtualTid, root, true);
	fixture.addTask(sibling, root);
	fixture.tasks[virtualTid].archived = true;

	auto tmp = buildPath(sharedTmpBaseDir(scratch.path), "tmp-1");
	mkdirRecurse(tmp);
	auto sentinel = buildPath(tmp, "sentinel");
	write(sentinel, "keep");

	fixture.hold(sibling, ArchiveState.Archived);
	fixture.request(sibling, true);
	fixture.request(root, true);
	drainNextTicks();
	assert(fixture.tasks[root].archiving && fixture.errors.length == 0);
	fixture.tasks[virtualTid].running = true;
	fixture.release();

	assert(fixture.errors == [tuple(root, "Cannot archive: task 2 is still running")]);
	assert(!fixture.tasks[root].archived && !fixture.tasks[root].archiving);
	assert(fixture.writes == [tuple(sibling, true)]);
	assert(fixture.plans == [tuple(sibling, ArchiveState.Archived)]);
	assert(readText(sentinel) == "keep");
	assert(fixture.registeredWorktree(root));
}

@("A running sibling sharing the target worktree blocks archive")
unittest
{
	import std.typecons : tuple;

	enum root = 1, owner = 2, sharer = 3;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-outside-sharer");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);
	fixture.addTask(owner, root);
	fixture.addSharingTask(sharer, root, owner);
	fixture.tasks[sharer].archived = true;
	fixture.tasks[sharer].running = true;

	fixture.request(owner, true);
	socketManager.loop();
	assert(fixture.errors == [tuple(owner, "Cannot archive: task 3 is still running")]);
	assert(fixture.plans.length == 0 && fixture.writes.length == 0);
	assert(fixture.registeredWorktree(owner));

	fixture.tasks[sharer].running = false;
	fixture.request(owner, true);
	socketManager.loop();
	assert(fixture.errors.length == 1);
	assert(fixture.tasks[owner].archived && !fixture.tasks[owner].archiving);
	assert(!fixture.registeredWorktree(owner) && hasArchiveRef(fixture.repoDir, owner));
	assert(fixture.lastPlan.ops.length == 1 && fixture.lastPlan.ops[0].tid == owner);
	assert(!hasArchiveRef(fixture.repoDir, sharer));
}

@("A running virtual row inherits an outside owner's shared worktree")
unittest
{
	import std.typecons : tuple;

	enum root = 1, owner = 2, sharer = 3, virtualTid = 4;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-outside-virtual-sharer");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);
	fixture.addTask(owner, root);
	fixture.addSharingTask(sharer, root, owner);
	fixture.addTask(virtualTid, sharer, true);
	fixture.tasks[virtualTid].archived = true;
	fixture.tasks[virtualTid].running = true;

	fixture.request(owner, true);
	socketManager.loop();
	assert(fixture.errors == [tuple(owner, "Cannot archive: task 4 is still running")]);
	assert(fixture.plans.length == 0 && fixture.writes.length == 0);
	assert(fixture.registeredWorktree(owner));
}

@("A running worktree sharer blocks restore")
unittest
{
	import std.typecons : tuple;

	enum root = 1, owner = 2, sharer = 3;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("restore-running-sharer");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);
	fixture.addTask(owner, root);
	fixture.addSharingTask(sharer, owner, owner);
	fixture.archiveOwner(root, owner);
	fixture.tasks[sharer].archived = true;
	fixture.tasks[sharer].running = true;

	fixture.request(root, false);
	socketManager.loop();
	assert(fixture.errors == [tuple(root, "Cannot unarchive: task 3 is still running")]);
	assert(fixture.plans.length == 0 && fixture.writes.length == 0);
	assert(fixture.tasks[root].archived && !fixture.tasks[root].archiving);
	assert(!fixture.registeredWorktree(owner) && hasArchiveRef(fixture.repoDir, owner));
}

@("Admission covers each target's archive subtree and planned resource users")
unittest
{
	import std.algorithm.searching : canFind;
	import std.typecons : tuple;

	enum root = 1, owner = 2, sharer = 3, branch = 4, leaf = 5,
		virtualTid = 6, archivedVirtual = 7, forkTid = 8, otherRoot = 9;
	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("archive-admission-matrix");
	auto fixture = new ArchiveQueueFixture(gitEnv, scratch.path);
	fixture.addTask(root);
	fixture.addTask(owner, root);
	fixture.addSharingTask(sharer, root, owner);
	fixture.addTask(branch, root);
	fixture.addTask(leaf, branch);
	fixture.addTask(virtualTid, sharer, true);
	fixture.addTask(archivedVirtual, owner, true);
	fixture.addTask(forkTid, virtualTid);
	fixture.addTask(otherRoot);
	fixture.tasks[branch].archived = true;
	fixture.tasks[archivedVirtual].archived = true;
	fixture.executePlans = false;

	// List expectations directly from this tree. Rejected requests never reach runPlan.
	const int[][int] archiveRows = [
		root: [root, owner, sharer, branch, leaf, virtualTid, archivedVirtual, forkTid],
		owner: [owner, archivedVirtual],
		sharer: [sharer, virtualTid, forkTid],
		branch: [branch, leaf],
		leaf: [leaf],
		virtualTid: [virtualTid],
		archivedVirtual: [archivedVirtual],
		forkTid: [forkTid],
		otherRoot: [otherRoot],
	];
	const int[][int] plannedWorktrees = [
		root: [root, owner, forkTid],
		owner: [owner],
		sharer: [forkTid],
		branch: [branch, leaf],
		leaf: [],
		virtualTid: [],
		archivedVirtual: [],
		forkTid: [forkTid],
		otherRoot: [otherRoot],
	];
	const int[][int] worktreeUsers = [
		root: [root],
		owner: [owner, sharer, virtualTid, archivedVirtual],
		branch: [branch],
		leaf: [leaf],
		forkTid: [forkTid],
		otherRoot: [otherRoot],
	];
	auto initialTasks = fixture.tasks.dup;
	foreach (target; initialTasks.byKey)
		foreach (bool archive; [true, false])
		{
			ArchiveResource[] expectedResources;
			foreach (worktreeTid; plannedWorktrees[target])
				expectedResources ~= ArchiveResource(ArchiveResourceKind.worktree, worktreeTid);
			bool cleansTmp = archive && (target == root || target == otherRoot);
			if (cleansTmp)
				expectedResources ~= ArchiveResource(ArchiveResourceKind.sharedTmp, target);

			// Include a quiescent request to observe the plan for every target and goal.
			foreach (runningTid; initialTasks.keys ~ 0)
			{
				fixture.tasks = initialTasks.dup;
				fixture.tasks[target].archived = !archive;
				if (runningTid)
					fixture.tasks[runningTid].running = true;
				fixture.errors = null;
				fixture.plans = null;
				fixture.writes = null;

				bool usesResource = cleansTmp && archiveRows[target].canFind(runningTid);
				foreach (worktreeTid; plannedWorktrees[target])
					usesResource |= worktreeUsers[worktreeTid].canFind(runningTid);
				bool rejected = usesResource || (archive && archiveRows[target].canFind(runningTid));
				auto context = format!"target=%d archive=%s running=%d"(target, archive, runningTid);
				fixture.request(target, archive);
				socketManager.loop();

				assert(!fixture.tasks[target].archiving, context);
				if (rejected)
				{
					auto verb = archive ? "archive" : "unarchive";
					assert(fixture.errors == [tuple(target,
						format!"Cannot %s: task %d is still running"(verb, runningTid))], context);
					assert(fixture.plans.length == 0 && fixture.writes.length == 0, context);
					assert(fixture.tasks[target].archived == !archive, context);
				}
				else
				{
					assert(fixture.errors.length == 0, context);
					assert(fixture.plans.length == 1 && fixture.writes == [tuple(target, archive)], context);
					assert(fixture.tasks[target].archived == archive, context);
					auto actual = fixture.lastPlan.resources();
					assert(actual.length == expectedResources.length, context);
					foreach (resource; expectedResources)
						assert(actual.canFind(resource), context);
				}
			}
		}
}
