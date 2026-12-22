module cydo.domain.tasks.catalog_mutators_test;

version (unittest):

import cydo.domain.tasks.model : HistoryStore, ResourceRunTail, TaskData;

@("Published task state cannot be written through backing fields")
unittest
{
	static foreach (name; ["conditionWait", "pendingContinuation", "sessionKilled", "treeKilled",
		"treeKillGeneration", "processQueue",
		"historyOperations", "nativeUndoState", "undoStopInProgress"])
	{
		static assert(__traits(compiles, (ref TaskData task) {
			auto value = __traits(getMember, task, name);
		}), name);
		static assert(!__traits(compiles, (ref TaskData task) {
			mixin("task." ~ name ~ "_ = task." ~ name ~ "_;");
		}), name);
	}

	static assert(!__traits(compiles, (ref TaskData task) {
		task.conditionWait.nullify();
	}));
	static assert(!__traits(compiles, (ref TaskData task) {
		task.conditionWait.get().checkingSince = 1;
	}));
	static assert(!__traits(compiles, (ref TaskData task) {
		task.pendingContinuation.wait.intervalSeconds = 60;
	}));
	static assert(!__traits(compiles, (ref TaskData task) {
		task.resource.kind = task.resource.kind;
	}));
	static assert(!__traits(compiles, (ref TaskData task) {
		task.resourceNativeRun.running = false;
	}));
	static assert(!__traits(compiles, (ref TaskData task) {
		task.resourceDirectInput.nullify();
	}));
	static assert(!__traits(compiles, (ref TaskData task) {
		task.treeKillGeneration = 1;
	}));
	static assert(!__traits(compiles, (ref TaskData task) {
		task.processQueue = null;
	}));

	static assert(__traits(compiles, (ref TaskData task) {
		ref HistoryStore history() { return task.history; }
	}));
	static assert(!__traits(compiles, (ref TaskData task) {
		task.history_ = HistoryStore.init;
	}));
	static assert(!__traits(compiles, (ref TaskData task) {
		task.history = HistoryStore.init;
	}));
	static assert(!__traits(compiles, (ref TaskData task) {
		task.history.resourceTail = ResourceRunTail.init;
	}));
	static assert(!__traits(compiles, (ref TaskData task) {
		task.history.resourceTail.release();
	}));
}
