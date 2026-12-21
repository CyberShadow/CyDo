module cydo.workflow.sessions.disk_inspection;

import ae.net.asockets : onNextTick, socketManager;
import ae.utils.promise : Promise, Result, toResult;

import cydo.workflow.sessions.disk_usage : DiskEvaluation;

final class DiskInspections
{
	private alias Scan = Promise!DiskEvaluation;

	private final class Pending
	{
		Scan queued;
	}

	private Scan delegate(int tid) scan_;
	private Pending[int] pending_;

	this(Scan delegate(int tid) scan)
	{
		scan_ = scan;
	}

	/// A promise for a scan that starts at or after this call.
	Scan fresh(int tid)
	{
		auto pending = tid in pending_;
		if (pending is null)
		{
			auto state = new Pending;
			state.queued = new Scan;
			pending_[tid] = state;
			onNextTick(socketManager, { start(tid, state); });
			return state.queued;
		}
		if ((*pending).queued is null)
			(*pending).queued = new Scan;
		return (*pending).queued;
	}

	void forget(int tid)
	{
		if (auto pending = tid in pending_)
		{
			auto state = *pending;
			pending_.remove(tid);
			if (state.queued !is null)
			{
				state.queued.reject(new Exception("Task not found"));
				state.queued = null;
			}
		}
	}

	private void start(int tid, Pending state)
	{
		auto reply = state.queued;
		if (reply is null)
			return; // The task was deleted before this scan started.
		state.queued = null;
		void settle(Result!DiskEvaluation result)
		{
			if (state.queued !is null)
				start(tid, state);
			else if (auto pending = tid in pending_)
				if (*pending is state)
					pending_.remove(tid);
			reply.resolve(result);
		}
		toResult(scan_(tid)).then(&settle).ignoreResult();
	}
}
