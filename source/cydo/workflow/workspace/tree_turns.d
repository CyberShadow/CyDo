module cydo.workflow.workspace.tree_turns;

import ae.utils.promise : Promise, resolve;
import ae.utils.vec : Vec;

package(cydo):

/// FIFO mutual exclusion for worktree operations keyed by task tree root.
final class TreeTurns
{
	private Vec!(Promise!void)[int] waiting_;

	bool held(int rootTid)
	{
		return (rootTid in waiting_) !is null;
	}

	Promise!void acquire(int rootTid)
	{
		if (auto queue = rootTid in waiting_)
		{
			auto waiter = new Promise!void;
			*queue ~= waiter;
			return waiter;
		}
		waiting_[rootTid] = Vec!(Promise!void).init;
		return resolve();
	}

	void release(int rootTid)
	{
		auto queue = rootTid in waiting_;
		assert(queue !is null, "Cannot release a free tree turn");
		if (queue.length == 0)
			waiting_.remove(rootTid);
		else
		{
			auto next = queue.front;
			queue.popFront();
			next.fulfill();
		}
	}
}

unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.foundation.testing : drainNextTicks;

	auto turns = new TreeTurns;
	int[] acquired;
	void enqueue(int root, int ordinal)
	{
		turns.acquire(root).then(() { acquired ~= ordinal; });
	}
	foreach (ordinal, root; [1, 1, 1, 1, 2])
		enqueue(root, cast(int) ordinal);

	drainNextTicks();
	assert(acquired == [0, 4]);
	assert(turns.held(1) && turns.held(2));
	turns.release(2);
	assert(!turns.held(2));
	foreach (count; 3 .. 6)
	{
		turns.release(1);
		drainNextTicks();
		assert(turns.held(1));
		assert(acquired == [0, 4, 1, 2, 3][0 .. count]);
	}
	turns.release(1);
	assert(!turns.held(1));
	assertThrown!AssertError(turns.release(1));
}
