module cydo.server.idle_history_release;

import core.time : MonoTime, minutes;
import ae.sys.timing : mainTimer, Timer, TimerTask;

final class IdleHistoryRelease
{
	private enum gracePeriod = 5.minutes;
	private TimerTask[int] pending;
	private bool closed;
	private bool delegate(int tid) hasSubscribers;
	private void delegate(int tid) release;

	version (unittest) package(cydo.server) Timer testTimer;

	this(bool delegate(int tid) hasSubscribers, void delegate(int tid) release)
	{
		this.hasSubscribers = hasSubscribers;
		this.release = release;
	}

	void schedule(int tid)
	{
		if (closed || hasSubscribers(tid) || tid in pending)
			return;
		auto timer = mainTimer;
		version (unittest)
			if (testTimer !is null)
				timer = testTimer;
		auto expiry = new TimerTask((Timer, TimerTask) {
			pending.remove(tid);
			release(tid);
		});
		expiry.daemon = true;
		pending[tid] = expiry;
		timer.add(expiry, MonoTime.currTime + gracePeriod);
	}

	void cancel(int tid)
	{
		if (auto expiry = tid in pending)
		{
			(*expiry).cancel();
			pending.remove(tid);
		}
	}

	void close()
	{
		closed = true;
		foreach (tid; pending.keys)
			cancel(tid);
	}

	version (unittest) package(cydo.server) TimerTask pendingTimer(int tid)
	{
		return pending.get(tid, null);
	}
}
