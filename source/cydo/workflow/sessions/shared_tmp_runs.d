module cydo.workflow.sessions.shared_tmp_runs;

import std.algorithm.comparison : max;

enum SharedTmpExclusivity
{
	alone,
	withDescendants,
	withOthers,
}

struct SharedTmpRuns
{
	static final class Run
	{
		private string path;
		private int tid;
		private SharedTmpExclusivity exclusivity;
		private bool exited;

		SharedTmpExclusivity observedExclusivity() const
		{
			return exclusivity;
		}

		private this(string path, int tid)
		{
			this.path = path;
			this.tid = tid;
		}
	}

	private Run[int][string] runs_;

	Run start(string path, int tid, int delegate(int) parentOf)
	{
		bool isDescendant(int child, int ancestor)
		{
			for (auto parent = parentOf(child); parent != 0; parent = parentOf(parent))
				if (parent == ancestor)
					return true;
			return false;
		}

		auto run = new Run(path, tid);
		auto group = runs_.get(path, null);
		group.remove(tid);
		foreach (other; group)
		{
			auto overlap = isDescendant(tid, other.tid)
				? SharedTmpExclusivity.withDescendants : SharedTmpExclusivity.withOthers;
			other.exclusivity = max(other.exclusivity, overlap);
			if (!other.exited)
			{
				auto incomingOverlap = isDescendant(other.tid, tid)
					? SharedTmpExclusivity.withDescendants : SharedTmpExclusivity.withOthers;
				run.exclusivity = max(run.exclusivity, incomingOverlap);
			}
		}
		group[tid] = run;
		runs_[path] = group;
		return run;
	}

	void markExited(Run run)
	{
		run.exited = true;
	}

	SharedTmpExclusivity exclusivity(string path, int tid)
	{
		return runs_[path][tid].exclusivity;
	}

	Run current(string path, int tid)
	{
		return runs_[path][tid];
	}

	version (unittest) package(cydo) Run trackedRunForTest(string path, int tid)
	{
		return runs_.get(path, null).get(tid, null);
	}

	SharedTmpExclusivity finish(Run run)
	{
		if (auto group = run.path in runs_)
		{
			if ((*group).get(run.tid, null) is run)
			{
				(*group).remove(run.tid);
				if ((*group).length == 0)
					runs_.remove(run.path);
			}
		}
		return run.exclusivity;
	}
}
