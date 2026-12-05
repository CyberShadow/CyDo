module cydo.workflow.sessions.shared_tmp_runs_test;

version (unittest) import cydo.workflow.sessions.shared_tmp_runs :
	SharedTmpExclusivity, SharedTmpRuns;

@("an isolated run owns shared temporary entries")
unittest
{
	SharedTmpRuns runs;
	auto run1 = runs.start("/tree", 1, (int) => 0);
	assert(runs.finish(run1) == SharedTmpExclusivity.alone);
}

@("a parent retains descendant attribution after its child exits")
unittest
{
	SharedTmpRuns runs;
	int[int] parents = [2: 1];
	auto parentOf = (int tid) => parents.get(tid, 0);
	auto run1 = runs.start("/tree", 1, parentOf);
	auto run2 = runs.start("/tree", 2, parentOf);
	assert(runs.finish(run2) == SharedTmpExclusivity.withOthers);
	assert(runs.finish(run1) == SharedTmpExclusivity.withDescendants);
}

@("an overlapping grandchild counts even when it starts before its grandparent")
unittest
{
	SharedTmpRuns runs;
	int[int] parents = [3: 2, 2: 1];
	auto parentOf = (int tid) => parents.get(tid, 0);
	auto run3 = runs.start("/tree", 3, parentOf);
	auto run1 = runs.start("/tree", 1, parentOf);
	assert(runs.finish(run1) == SharedTmpExclusivity.withDescendants);
	assert(runs.finish(run3) == SharedTmpExclusivity.withOthers);
}

@("overlapping siblings share attribution")
unittest
{
	SharedTmpRuns runs;
	int[int] parents = [2: 1, 3: 1];
	auto parentOf = (int tid) => parents.get(tid, 0);
	auto run2 = runs.start("/tree", 2, parentOf);
	auto run3 = runs.start("/tree", 3, parentOf);
	assert(runs.finish(run2) == SharedTmpExclusivity.withOthers);
	assert(runs.finish(run3) == SharedTmpExclusivity.withOthers);
}

@("a descendant cannot improve attribution after an unrelated overlap")
unittest
{
	SharedTmpRuns runs;
	int[int] parents = [3: 1];
	auto parentOf = (int tid) => parents.get(tid, 0);
	auto run1 = runs.start("/tree", 1, parentOf);
	auto run2 = runs.start("/tree", 2, parentOf);
	assert(runs.finish(run2) == SharedTmpExclusivity.withOthers);
	auto run3 = runs.start("/tree", 3, parentOf);
	assert(runs.finish(run3) == SharedTmpExclusivity.withOthers);
	assert(runs.finish(run1) == SharedTmpExclusivity.withOthers);
}

@("runs using different shared temporary directories remain independent")
unittest
{
	SharedTmpRuns runs;
	int delegate(int) parentOf = (int) => 0;
	auto run1 = runs.start("/first-tree", 1, parentOf);
	auto run2 = runs.start("/second-tree", 2, parentOf);
	assert(runs.finish(run1) == SharedTmpExclusivity.alone);
	assert(runs.finish(run2) == SharedTmpExclusivity.alone);
}

@("a relaunch starts with fresh shared temporary attribution")
unittest
{
	SharedTmpRuns runs;
	int delegate(int) parentOf = (int) => 0;
	auto run1 = runs.start("/tree", 1, parentOf);
	auto run2 = runs.start("/tree", 2, parentOf);
	assert(runs.finish(run2) == SharedTmpExclusivity.withOthers);
	auto replacement = runs.start("/tree", 1, parentOf);
	assert(runs.finish(run1) == SharedTmpExclusivity.withOthers);
	auto child = runs.start("/tree", 3, (int tid) => tid == 3 ? 1 : 0);
	assert(runs.finish(child) == SharedTmpExclusivity.withOthers);
	assert(runs.finish(replacement) == SharedTmpExclusivity.withDescendants);
	assert(runs.finish(runs.start("/tree", 1, parentOf)) == SharedTmpExclusivity.alone);
}

@("a descendant started after exit downgrades only the pending run")
unittest
{
	SharedTmpRuns runs;
	int[int] parents = [2: 1];
	auto parentOf = (int tid) => parents.get(tid, 0);
	auto parent = runs.start("/tree", 1, parentOf);
	runs.markExited(parent);

	auto child = runs.start("/tree", 2, parentOf);
	assert(runs.finish(child) == SharedTmpExclusivity.alone);
	assert(runs.finish(parent) == SharedTmpExclusivity.withDescendants);

	auto unrelated = runs.start("/tree", 3, parentOf);
	assert(runs.finish(parent) == SharedTmpExclusivity.withDescendants);
	assert(runs.finish(unrelated) == SharedTmpExclusivity.alone);
}
