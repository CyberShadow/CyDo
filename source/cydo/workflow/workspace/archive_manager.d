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

import cydo.runtime.launch.sandbox : sharedTmpBaseDir;
import cydo.domain.tasks.model : ArchiveState;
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
	bool alive;
	string workspace;
	string projectPath;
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

struct ArchiveExecutionPlan
{
	int transitionTid;
	int rootTid;
	ArchiveState goal;
	WorktreeOp[] ops;
	string cleanupTmpPath;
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

		infof("archive request: requestedTid=%d goal=%s archived=%s archiving=%s workspace='%s' projectPath='%s' taskDir='%s'",
			tid,
			archived ? "archived" : "unarchived",
			task.archived ? "true" : "false",
			task.archiving ? "true" : "false",
			task.workspace,
			task.projectPath,
			host_.tryTaskDir(task.tid, task.workspace, task.projectPath));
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

		if (archived)
		{
			auto tasks = host_.snapshotTasks();
			auto aliveTid = findInSubtree(tasks, tid, task => task.alive);
			if (aliveTid >= 0)
			{
				if (task.archiving)
				{
					host_.updateTaskState(tid, task.archived, false);
					host_.broadcastTaskUpdate(tid);
				}
				host_.sendError(ws, tid, format!"Cannot archive: task %d is still running"(aliveTid));
				return resolve();
			}
			int parentTid;
			auto childTid = findInSubtree(tasks, tid, (ArchiveTaskSnapshot task) {
				parentTid = host_.pendingBatchParent(task.tid);
				return parentTid != 0;
			});
			if (childTid >= 0)
			{
				if (task.archiving)
				{
					host_.updateTaskState(tid, task.archived, false);
					host_.broadcastTaskUpdate(tid);
				}
				host_.sendError(ws, tid,
					format!"Task %d cannot be archived yet: its parent task %d has not received its result."
						(childTid, parentTid));
				return resolve();
			}
		}

		if (!host_.updateTaskState(tid, archived, true))
			return resolve();
		host_.persistArchived(tid, archived);
		host_.broadcastTaskUpdate(tid);

		auto plan = buildExecutionPlan(tid, request.goal);
		return runPlan_(plan).then((ArchiveState _) {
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
	ArchiveExecutionPlan buildExecutionPlan(int tid, ArchiveState goal)
	{
		auto tasks = host_.snapshotTasks();
		auto rootTid = findRootTid(tasks, tid);
		auto ops = goal == ArchiveState.Archived
			? collectArchiveOps(tasks, tid)
			: collectUnarchiveOps(tasks, tid);

		string cleanupTmpPath;
		if (goal == ArchiveState.Archived)
		{
			auto rootTask = rootTid in tasks;
			if (rootTask !is null && (rootTid == tid || rootTask.archived))
				cleanupTmpPath = buildPath(sharedTmpBaseDir(host_.sharedTmpBase), "tmp-" ~ rootTid.to!string);
		}

		infof("archive transition start: transitionTid=%d rootTid=%d goal=%s operationCount=%d",
			tid, rootTid, goal == ArchiveState.Archived ? "archived" : "unarchived",
			cast(int) ops.length);
		return ArchiveExecutionPlan(tid, rootTid, goal, ops, cleanupTmpPath);
	}

	package(cydo) Promise!ArchiveState executeTransitionPlan(ArchiveExecutionPlan plan)
	{
		return threadAsync({
			import std.file : exists, rmdirRecurse;

			try
			{
				if (plan.goal == ArchiveState.Archived)
				{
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

	int findInSubtree(ArchiveTaskSnapshot[int] tasks, int tid,
		bool delegate(ArchiveTaskSnapshot) matches)
	{
		auto task = tid in tasks;
		if (task is null)
			return -1;
		if (matches(*task))
			return tid;
		foreach (childTid, child; tasks)
			if (child.parentTid == tid)
			{
				auto found = findInSubtree(tasks, childTid, matches);
				if (found >= 0)
					return found;
			}
		return -1;
	}

	WorktreeOp[] collectArchiveOps(ArchiveTaskSnapshot[int] tasks, int tid)
	{
		WorktreeOp[] ops;
		if (!isEffectivelyArchivedByAncestor(tasks, tid))
			collectArchiveOpsDFS(tasks, tid, false, ops);
		return ops;
	}

	void collectArchiveOpsDFS(ArchiveTaskSnapshot[int] tasks, int tid,
		bool parentEffectivelyArchived, ref WorktreeOp[] ops)
	{
		auto task = tid in tasks;
		if (task is null)
			return;
		if (parentEffectivelyArchived && task.archived)
			return;

		auto taskDir = host_.tryTaskDir(task.tid, task.workspace, task.projectPath);
		if (taskDir.length > 0)
		{
			auto wtPath = worktreePathForTaskDir(taskDir);
			if (exists(wtPath) && isDir(wtPath))
				ops ~= WorktreeOp(tid, wtPath, task.projectPath, task.workspace, taskDir);
		}

		foreach (childTid, child; tasks)
			if (child.parentTid == tid)
			{
				bool follow = !child.archived;
				infof("archive transition recurse: op=archive parentTid=%d childTid=%d followed=%s childWorkspace='%s' childProjectPath='%s' childTaskDir='%s'",
					tid, childTid, follow ? "true" : "false",
					child.workspace, child.projectPath,
					host_.tryTaskDir(child.tid, child.workspace, child.projectPath));
				if (follow)
					collectArchiveOpsDFS(tasks, childTid, true, ops);
			}
	}

	WorktreeOp[] collectUnarchiveOps(ArchiveTaskSnapshot[int] tasks, int tid)
	{
		WorktreeOp[] ops;
		if (!isEffectivelyArchivedByAncestor(tasks, tid))
			collectUnarchiveOpsDFS(tasks, tid, false, ops);
		return ops;
	}

	void collectUnarchiveOpsDFS(ArchiveTaskSnapshot[int] tasks, int tid,
		bool parentEffectivelyArchived, ref WorktreeOp[] ops)
	{
		auto task = tid in tasks;
		if (task is null)
			return;
		if (parentEffectivelyArchived && task.archived)
			return;

		auto taskDir = host_.tryTaskDir(task.tid, task.workspace, task.projectPath);
		if (taskDir.length > 0)
			ops ~= WorktreeOp(tid, worktreePathForTaskDir(taskDir),
				task.projectPath, task.workspace, taskDir);

		foreach (childTid, child; tasks)
			if (child.parentTid == tid)
			{
				bool follow = !child.archived;
				infof("archive transition recurse: op=unarchive parentTid=%d childTid=%d followed=%s childWorkspace='%s' childProjectPath='%s' childTaskDir='%s'",
					tid, childTid, follow ? "true" : "false",
					child.workspace, child.projectPath,
					host_.tryTaskDir(child.tid, child.workspace, child.projectPath));
				if (follow)
					collectUnarchiveOpsDFS(tasks, childTid, true, ops);
			}
	}

	bool isEffectivelyArchivedByAncestor(ArchiveTaskSnapshot[int] tasks, int tid)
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
			if (parentTask.archived)
				return true;
			current = parent;
		}
	}

	int findRootTid(ArchiveTaskSnapshot[int] tasks, int tid)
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
			tryTaskDir: (int tid, string workspace, string projectPath) => taskDirs[tid],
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
				return 0;
			},
		);
		turns = new TreeTurns;
		manager = new ArchiveManager(host, turns, (ArchiveExecutionPlan plan) {
			latestPlanOps = plan.ops;
			auto call = tuple(plan.transitionTid, plan.goal);
			plans ~= call;
			if (call == heldPlan)
				return gate.then(() => manager.executeTransitionPlan(plan));
			return manager.executeTransitionPlan(plan);
		});
	}

	void addTask(int tid, int parentTid = 0)
	{
		import std.file : mkdirRecurse;
		import std.path : dirName;

		tasks[tid] = ArchiveTaskSnapshot(tid, parentTid, false, false, false, "ws", repoDir);
		taskDirs[tid] = buildPath(repoDir.dirName, "task-" ~ tid.to!string);
		mkdirRecurse(taskDirs[tid]);
		checkedTestGit(["-C", repoDir, "worktree", "add", "--detach", worktreePath(tid)]);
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
	fixture.tasks[descendant].alive = true;

	fixture.release();
	assert(fixture.errors == [tuple(child, "Cannot archive: task 3 is still running")]);
	assert(!fixture.tasks[child].archived && !fixture.tasks[child].archiving);
	assert(fixture.plans == [archiveRoot]);
	assert(fixture.writes == [tuple(root, true)]);

	fixture.request(root, false);
	socketManager.loop();
	assert(fixture.plans == [archiveRoot, tuple(root, ArchiveState.Unarchived)]);
	assert(!fixture.tasks[root].archived && !fixture.tasks[root].archiving);
	assert(exists(fixture.worktreePath(root)));
	assert(fixture.errors.length == 1);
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
