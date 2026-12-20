module cydo.workflow.batch.registry;

import std.algorithm : canFind, sort;
import std.format : format;

import cydo.mcp : McpResult;

package(cydo):

struct BatchHandle
{
	int parentTid;
	ulong batchId;
}

enum SlotState { running, claimed, recorded }

struct BatchState
{
	int parentTid;
	int[] childTids;
	McpResult[] results;
	SlotState[] state;
	size_t completed;
	bool complete() const { return completed == childTids.length; }
}

struct BatchRegistry
{
private:
	BatchState[ulong] batches_;
	ulong[int] ownerByChild_;
	void delegate(int) onChanged_;

public:
	this(void delegate(int) onChanged) { onChanged_ = onChanged; }

	bool create(int parentTid, int[] childTids, out BatchHandle handle,
		out string error)
	{
		if (childTids.length == 0)
		{
			error = "Task batch must contain a child";
			return false;
		}
		bool[int] seen;
		foreach (childTid; childTids)
		{
			if (childTid <= 0)
			{
				error = format!"invalid child tid in batch: %d"(childTid);
				return false;
			}
			if (childTid in ownerByChild_)
			{
				error = format!"child tid=%d already owned by a batch"(childTid);
				return false;
			}
			if (childTid in seen)
			{
				error = format!"duplicate child tid in batch: %d"(childTid);
				return false;
			}
			seen[childTid] = true;
		}
		auto batchId = cast(ulong) childTids[0];
		handle = rebuild(parentTid, batchId, childTids);
		error = null;
		return true;
	}

	BatchHandle rebuild(int parentTid, ulong batchId, int[] childTids)
	{
		assert((batchId in batches_) is null, "duplicate batch ID");
		BatchState batch;
		batch.parentTid = parentTid;
		batch.childTids = childTids.dup;
		batch.results = new McpResult[childTids.length];
		batch.state = new SlotState[childTids.length];
		batches_[batchId] = batch;
		foreach (childTid; childTids)
			ownerByChild_[childTid] = batchId;
		onChanged_(parentTid);
		return BatchHandle(parentTid, batchId);
	}

	bool exists(BatchHandle handle) const
	{
		auto batch = handle.batchId in batches_;
		return batch !is null && batch.parentTid == handle.parentTid;
	}

	BatchHandle[] handlesOf(int parentTid) const
	{
		BatchHandle[] handles;
		foreach (id, ref batch; batches_)
			if (batch.parentTid == parentTid)
				handles ~= BatchHandle(parentTid, id);
		sort!((a, b) => a.batchId < b.batchId)(handles);
		return handles;
	}

	bool hasBatches(int parentTid) const
	{
		foreach (batch; batches_)
			if (batch.parentTid == parentTid)
				return true;
		return false;
	}

	/// Whether an incomplete batch has no running slots and will complete
	/// when its remaining claimed results commit.
	bool hasCommittingBatch(int parentTid) const
	{
		foreach (ref batch; batches_)
			if (batch.parentTid == parentTid && !batch.complete && !batch.state.canFind(SlotState.running))
				return true;
		return false;
	}

	bool findOwnerOfChild(int childTid, out BatchHandle handle, out size_t slot) const
	{
		return findChildInState(childTid, SlotState.running, handle, slot);
	}

	bool findClaimedChild(int childTid, out BatchHandle handle, out size_t slot) const
	{
		return findChildInState(childTid, SlotState.claimed, handle, slot);
	}

	private bool findChildInState(int childTid, SlotState state, out BatchHandle handle, out size_t slot) const
	{
		BatchHandle owner;
		size_t index;
		auto batch = findChildSlot(childTid, owner, index);
		if (batch is null || batch.state[index] != state)
			return false;
		handle = owner;
		slot = index;
		return true;
	}

	private const(BatchState)* findChildSlot(int childTid, out BatchHandle handle, out size_t slot) const
	{
		auto id = childTid in ownerByChild_;
		if (id is null)
			return null;
		auto batch = *id in batches_;
		assert(batch !is null);
		foreach (i, tid; batch.childTids)
			if (tid == childTid)
			{
				handle = BatchHandle(batch.parentTid, *id);
				slot = i;
				return batch;
			}
		assert(0, "batch owner has no child slot");
	}

	void claimChild(BatchHandle handle, size_t slot, int childTid)
	{
		auto batch = handle.batchId in batches_;
		assert(batch !is null && batch.parentTid == handle.parentTid);
		assert(slot < batch.childTids.length && batch.childTids[slot] == childTid);
		assert(batch.state[slot] == SlotState.running);
		batch.state[slot] = SlotState.claimed;
		onChanged_(handle.parentTid);
	}

	bool recordChildDone(BatchHandle handle, size_t slot, int childTid,
		McpResult result)
	{
		auto batch = handle.batchId in batches_;
		assert(batch !is null && batch.parentTid == handle.parentTid);
		assert(slot < batch.childTids.length && batch.childTids[slot] == childTid);
		assert(batch.state[slot] != SlotState.recorded);
		batch.results[slot] = result;
		batch.state[slot] = SlotState.recorded;
		batch.completed++;
		onChanged_(handle.parentTid);
		return batch.complete;
	}

	bool dropPendingChild(int childTid, out BatchHandle handle)
	{
		size_t slot;
		if (!findOwnerOfChild(childTid, handle, slot))
		{
			assert(!isFinished(childTid), "Deleted batch child cannot have finished");
			return false;
		}
		auto batch = &batches_[handle.batchId];
		batch.childTids = batch.childTids[0 .. slot] ~ batch.childTids[slot + 1 .. $];
		batch.results = batch.results[0 .. slot] ~ batch.results[slot + 1 .. $];
		batch.state = batch.state[0 .. slot] ~ batch.state[slot + 1 .. $];
		ownerByChild_.remove(childTid);
		onChanged_(handle.parentTid);
		return batch.complete;
	}

	bool hasChild(int childTid) const
	{
		return (childTid in ownerByChild_) !is null;
	}

	int parentOfChild(int childTid) const
	{
		auto id = childTid in ownerByChild_;
		return id is null ? 0 : batches_[*id].parentTid;
	}

	bool isFinished(int childTid) const
	{
		BatchHandle handle;
		size_t slot;
		auto batch = findChildSlot(childTid, handle, slot);
		return batch !is null && batch.state[slot] != SlotState.running;
	}

	int[] children(BatchHandle handle) const
	{
		auto batch = handle.batchId in batches_;
		assert(batch !is null && batch.parentTid == handle.parentTid);
		return batch.childTids.dup;
	}

	McpResult[] envelope(BatchHandle handle) const
	{
		auto batch = handle.batchId in batches_;
		assert(batch !is null && batch.parentTid == handle.parentTid);
		assert(batch.complete);
		return batch.results.dup;
	}

	bool complete(BatchHandle handle) const
	{
		auto batch = handle.batchId in batches_;
		assert(batch !is null && batch.parentTid == handle.parentTid);
		return batch.complete;
	}

	void replaceChild(int oldTid, int newTid)
	{
		BatchHandle handle;
		size_t slot;
		bool found = findOwnerOfChild(oldTid, handle, slot);
		if (!found)
			assert(false, "Replaced batch child has no owner");
		assert((newTid in ownerByChild_) is null);
		batches_[handle.batchId].childTids[slot] = newTid;
		ownerByChild_.remove(oldTid);
		ownerByChild_[newTid] = handle.batchId;
		onChanged_(handle.parentTid);
	}

	void remove(BatchHandle handle)
	{
		auto batch = handle.batchId in batches_;
		if (batch is null)
			return;
		assert(batch.parentTid == handle.parentTid);
		foreach (childTid; batch.childTids)
			ownerByChild_.remove(childTid);
		batches_.remove(handle.batchId);
		onChanged_(handle.parentTid);
	}
}

unittest
{
	auto registry = BatchRegistry((int) {});
	BatchHandle handle, owner;
	string error;
	size_t slot;
	assert(registry.create(1, [2, 3], handle, error));
	assert(handle.batchId == 2);
	assert(registry.hasBatches(1));
	assert(registry.findOwnerOfChild(2, owner, slot) && slot == 0);
	assert(!registry.recordChildDone(handle, 1, 3, McpResult("third", false)));
	assert(!registry.findOwnerOfChild(3, owner, slot));
	assert(registry.isFinished(3) && !registry.isFinished(2));
	assert(registry.recordChildDone(handle, 0, 2, McpResult("second", false)));
	assert(registry.envelope(handle)[0].text == "second");
	assert(registry.envelope(handle)[1].text == "third");
	registry.remove(handle);
	assert(!registry.isFinished(3));
	assert(!registry.hasBatches(1));
}

unittest
{
	auto registry = BatchRegistry((int) {});
	// A handoff can make the first child's tid differ from the batch id.
	auto handle = registry.rebuild(1, 2, [9, 3]);
	assert(handle.batchId == 2);
	assert(!registry.recordChildDone(handle, 0, 9, McpResult("A", false)));
	assert(!registry.complete(handle));

	BatchHandle owner;
	size_t slot;
	assert(registry.findOwnerOfChild(3, owner, slot));
	assert(owner == handle && slot == 1);
	assert(registry.recordChildDone(owner, slot, 3, McpResult("B", false)));

	auto results = registry.envelope(handle);
	assert(results.length == 2);
	assert(results[0].text == "A" && results[1].text == "B");
}

@("Batch handles belong to the requested parent and are sorted by ID")
unittest
{
	auto registry = BatchRegistry((int) {});
	auto newer = registry.rebuild(1, 8, [8]);
	registry.rebuild(2, 5, [5]);
	auto older = registry.rebuild(1, 3, [3, 4]);
	assert(registry.handlesOf(1) == [older, newer]);
	assert(registry.handlesOf(99).length == 0);
}


@("A claimed child is finished for its parent before its result is recorded")
unittest
{
	auto registry = BatchRegistry((int) {});
	auto handle = registry.rebuild(1, 2, [2]);
	registry.claimChild(handle, 0, 2);

	BatchHandle owner;
	size_t slot;
	assert(!registry.findOwnerOfChild(2, owner, slot));
	assert(registry.isFinished(2) && !registry.complete(handle));
	assert(registry.parentOfChild(2) == 1);
	assert(registry.recordChildDone(handle, 0, 2, McpResult("second", false)));
	assert(registry.envelope(handle)[0].text == "second");
}

@("A claimed child can be looked up after a pending sibling shifts its slot")
unittest
{
	auto registry = BatchRegistry((int) {});
	auto handle = registry.rebuild(1, 2, [2, 3]);
	registry.claimChild(handle, 1, 3);

	BatchHandle owner;
	size_t slot;
	assert(!registry.dropPendingChild(2, owner));
	assert(registry.findClaimedChild(3, owner, slot));
	assert(owner == handle && slot == 0);
	assert(registry.recordChildDone(owner, slot, 3, McpResult("third", false)));
	assert(registry.envelope(handle)[0].text == "third");
}

@("Removing a batch also removes its claims")
unittest
{
	auto registry = BatchRegistry((int) {});
	auto handle = registry.rebuild(1, 2, [2]);
	registry.claimChild(handle, 0, 2);
	registry.remove(handle);

	BatchHandle owner;
	size_t slot;
	assert(!registry.findClaimedChild(2, owner, slot));
}

@("A batch is committing once its remaining results are all claimed")
unittest
{
	auto registry = BatchRegistry((int) {});
	auto handle = registry.rebuild(1, 2, [2, 3, 4]);
	assert(!registry.hasCommittingBatch(1));
	registry.claimChild(handle, 0, 2);
	assert(!registry.hasCommittingBatch(1));
	assert(!registry.recordChildDone(handle, 0, 2, McpResult("second", false)));
	assert(!registry.hasCommittingBatch(1));
	registry.claimChild(handle, 2, 4);
	assert(!registry.hasCommittingBatch(1));

	BatchHandle owner;
	assert(!registry.dropPendingChild(3, owner));
	assert(owner == handle && registry.hasCommittingBatch(1));
	assert(!registry.hasCommittingBatch(99));
	assert(registry.recordChildDone(handle, 1, 4, McpResult("fourth", false)));
	assert(!registry.hasCommittingBatch(1));
}
