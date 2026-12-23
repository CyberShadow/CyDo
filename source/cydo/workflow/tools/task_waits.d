/// Requests that are held until a task has ended.
module cydo.workflow.tools.task_waits;

import std.algorithm : remove;
import std.format : format;

import ae.net.asockets : onNextTick, socketManager;
import ae.utils.promise : Promise, resolve;

import cydo.domain.tasks.model : TaskData;
import cydo.mcp : McpResult, ToolCallCancellation;
import cydo.protocol : TaskStatus;

package(cydo):

final class TaskWaits
{
	private static final class Waiter
	{
		Promise!McpResult promise;
	}

	private TaskData* delegate(int) getTask;
	private Waiter[][int] waiters;
	private bool[int] evaluationScheduled;

	this(TaskData* delegate(int) getTask)
	{
		this.getTask = getTask;
	}

	/// Fulfilled with the task's status once it is `completed` or `failed`, or
	/// with an error if it cannot be waited for or is deleted. Never settled
	/// after `cancellation`.
	Promise!McpResult wait(int target, ToolCallCancellation cancellation)
	{
		auto task = getTask(target);
		if (task is null)
			return resolve(McpResult(format("Task %s not found", target), true));
		if (task.status == TaskStatus.importable)
			return resolve(McpResult(format("Task %s is importable and cannot be waited for", target), true));
		if (task.resource.isVirtual)
			return resolve(McpResult(format("Task %s is a native sub-agent and cannot be waited for", target), true));
		if (ended(*task))
			return resolve(endResult(*task));

		auto waiter = new Waiter;
		waiter.promise = new Promise!McpResult;
		waiters[target] ~= waiter;
		cancellation.onCancel({ drop(target, waiter); });
		return waiter.promise;
	}

	/// The task's status may have changed, or the task may be gone.
	void taskChanged(int tid)
	{
		if (tid !in waiters || tid in evaluationScheduled)
			return;
		evaluationScheduled[tid] = true;
		// Look on the next tick, when synchronous transitions have finished.
		onNextTick(socketManager, {
			evaluationScheduled.remove(tid);
			evaluate(tid);
		});
	}

	private static bool ended(ref const TaskData task)
	{
		return task.status == TaskStatus.completed || task.status == TaskStatus.failed;
	}

	private static McpResult endResult(ref const TaskData task)
	{
		return McpResult(cast(string) task.status);
	}

	private void evaluate(int tid)
	{
		auto held = tid in waiters;
		if (held is null)
			return;
		auto task = getTask(tid);
		if (task !is null && !ended(*task))
			return;
		auto result = task is null
			? McpResult(format("Task %s was deleted", tid), true) : endResult(*task);
		auto released = *held;
		waiters.remove(tid);
		foreach (waiter; released)
			waiter.promise.fulfill(result);
	}

	private void drop(int tid, Waiter waiter)
	{
		auto held = tid in waiters;
		if (held is null)
			return;
		*held = (*held).remove!(other => other is waiter);
		if (held.length == 0)
			waiters.remove(tid);
	}
}

version (unittest)
{
	import std.typecons : Nullable;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskResourceKind;

	private final class TaskWaitsFixture
	{
		TaskData*[int] tasks;
		TaskWaits waits;

		this()
		{
			waits = new TaskWaits((int tid) => tasks.get(tid, null));
		}

		void add(int tid, TaskStatus status)
		{
			tasks[tid] = new TaskData(tid, "local", "/project");
			tasks[tid].status = status;
		}

		/// Returns the slot that receives the result.
		Nullable!McpResult* wait(int tid, ToolCallCancellation cancellation = new ToolCallCancellation)
		{
			auto slot = new Nullable!McpResult;
			waits.wait(tid, cancellation).then((McpResult result) { *slot = result; }).ignoreResult();
			drainNextTicks();
			return slot;
		}

		void change(int tid, TaskStatus status)
		{
			tasks[tid].status = status;
			waits.taskChanged(tid);
			drainNextTicks();
		}
	}
}

@("A wait blocks on every unended status and returns at once on an ended one")
unittest
{
	static struct Row
	{
		TaskStatus status;
		bool archived;
		bool blocks;
	}

	// Interactive tasks between turns are `alive`, a task switching mode or
	// handing off stays `active`, and a resting singleton is `alive` or `sleeping`.
	foreach (row; [
		Row(TaskStatus.pending, false, true),
		Row(TaskStatus.active, false, true),
		Row(TaskStatus.alive, false, true),
		Row(TaskStatus.waiting, false, true),
		Row(TaskStatus.sleeping, false, true),
		Row(TaskStatus.alive, true, true),
		Row(TaskStatus.completed, false, false),
		Row(TaskStatus.failed, false, false),
		Row(TaskStatus.completed, true, false),
	])
	{
		auto f = new TaskWaitsFixture;
		f.add(1, row.status);
		f.tasks[1].archived = row.archived;
		auto result = f.wait(1);
		assert(result.isNull == row.blocks, cast(string) row.status);
		if (!row.blocks)
			assert(!result.get.isError && result.get.text == cast(string) row.status);
		f.waits.taskChanged(1);
		drainNextTicks();
		assert(result.isNull == row.blocks, cast(string) row.status);
	}
}

@("Every held wait is released when the task completes or fails")
unittest
{
	foreach (status; [TaskStatus.completed, TaskStatus.failed])
	{
		auto f = new TaskWaitsFixture;
		f.add(1, TaskStatus.active);
		auto first = f.wait(1);
		auto second = f.wait(1);
		f.change(1, TaskStatus.waiting);
		assert(first.isNull && second.isNull);
		f.change(1, status);
		foreach (result; [first, second])
			assert(!result.get.isError && result.get.text == cast(string) status);
		assert(f.waits.waiters.length == 0);
	}
}

@("A wait does not see a status that is replaced before the next tick")
unittest
{
	auto f = new TaskWaitsFixture;
	f.add(1, TaskStatus.active);
	auto result = f.wait(1);
	f.tasks[1].status = TaskStatus.completed;
	f.waits.taskChanged(1);
	f.tasks[1].status = TaskStatus.active;
	f.waits.taskChanged(1);
	drainNextTicks();
	assert(result.isNull);
}

@("Deleting a task releases its waits with an error")
unittest
{
	auto f = new TaskWaitsFixture;
	f.add(1, TaskStatus.sleeping);
	auto result = f.wait(1);
	f.tasks.remove(1);
	f.waits.taskChanged(1);
	drainNextTicks();
	assert(result.get.isError && result.get.text == "Task 1 was deleted");
	assert(f.waits.waiters.length == 0);
}

@("Unknown, importable and virtual tasks cannot be waited for")
unittest
{
	auto f = new TaskWaitsFixture;
	f.add(2, TaskStatus.importable);
	f.add(3, TaskStatus.completed);
	f.tasks[3].resource = typeof(TaskData.resource)(TaskResourceKind.claude_subagent, "child");
	foreach (tid; [1, 2, 3])
	{
		auto result = f.wait(tid);
		assert(result.get.isError, result.get.text);
	}
	assert(f.waits.waiters.length == 0);
}

@("Cancelling a wait leaves no waiter behind")
unittest
{
	auto f = new TaskWaitsFixture;
	f.add(1, TaskStatus.active);
	auto cancelled = new ToolCallCancellation;
	auto first = f.wait(1, cancelled);
	auto second = f.wait(1);
	cancelled.cancel();
	assert(f.waits.waiters[1].length == 1);
	f.change(1, TaskStatus.completed);
	assert(first.isNull && !second.isNull);

	f.add(2, TaskStatus.active);
	auto only = new ToolCallCancellation;
	f.wait(2, only);
	only.cancel();
	assert(f.waits.waiters.length == 0);
}
