module cydo.workflow.sessions.daily_disk_cleanup;

import core.time : Duration, days;
import std.datetime.date : Date, DateTime, TimeOfDay;
import std.datetime.systime : Clock, SysTime;
import std.datetime.timezone : TimeZone, UTC;
import std.algorithm : min, max, sort;

import ae.sys.timing : setTimeout;

struct DailyDiskCleanupClock
{
	alias Cancel = void delegate();
	SysTime delegate() now;
	Cancel delegate(Duration, void delegate()) arm;

	static DailyDiskCleanupClock local()
	{
		return DailyDiskCleanupClock(() => Clock.currTime, (delay, callback) {
			auto timer = setTimeout(callback, delay);
			timer.daemon = true;
			return () { if (timer.isWaiting()) timer.cancel(); };
		});
	}
}

private SysTime occurrence(Date day, TimeOfDay time, immutable TimeZone zone)
{
	const local = SysTime(DateTime(day, time), UTC()).stdTime;
	const candidate = zone.tzToUTC(local);
	// Get the offsets on either side of a transition near the requested
	// wall time. Both offsets can map back to it in a fold.
	const before = candidate - 1.days.total!"hnsecs";
	const after = candidate + 1.days.total!"hnsecs";
	const usingEarlierOffset = local - (zone.utcToTZ(before) - before);
	const usingLaterOffset = local - (zone.utcToTZ(after) - after);
	long low = min(usingEarlierOffset, usingLaterOffset);
	long high = max(usingEarlierOffset, usingLaterOffset);
	if (zone.utcToTZ(low) == local)
		return SysTime(low, zone);
	if (zone.utcToTZ(high) == local)
		return SysTime(high, zone);

	// Neither mapping can represent the requested wall time. Find the
	// exact forward transition, even if it ends on the next local date.
	assert(zone.utcToTZ(low) < local && zone.utcToTZ(high) > local);
	while (high - low > 1)
	{
		auto middle = low + (high - low) / 2;
		if (zone.utcToTZ(middle) < local)
			low = middle;
		else
			high = middle;
	}
	return SysTime(high, zone);
}

private SysTime nextOccurrence(SysTime after, string time)
{
	auto requested = TimeOfDay.fromISOExtString(time ~ ":00");
	auto day = Date(after.year, after.month, after.day) - 1.days;
	for (;; day += 1.days)
	{
		auto next = occurrence(day, requested, after.timezone);
		if (next > after)
			return next;
	}
}

final class DailyDiskCleanup
{
	private DailyDiskCleanupClock clock_;
	private DailyDiskCleanupClock.Cancel cancel_;
	private string[] times_;
	private SysTime lastProcessed_;
	private void delegate(string[]) due_;

	this(DailyDiskCleanupClock clock, void delegate(string[]) due)
	{
		clock_ = clock;
		due_ = due;
		lastProcessed_ = clock.now();
	}

	void refresh(string[] times, void delegate(string[]) due = null)
	{
		stop();
		auto now = clock_.now();
		processElapsed(now);
		times_ = times;
		if (due !is null)
			due_ = due;
		armNext(now);
	}

	void stop()
	{
		if (cancel_ !is null)
		{
			cancel_();
			cancel_ = null;
		}
	}

	private SysTime processedThrough(SysTime now)
	{
		// If the wall clock moved back, do not replay intervals.
		return max(now, lastProcessed_).toOtherTZ(now.timezone);
	}

	private void processElapsed(SysTime now)
	{
		auto through = processedThrough(now);
		string[][long] groups;
		foreach (time; times_)
		{
			auto deadline = nextOccurrence(lastProcessed_.toOtherTZ(now.timezone), time);
			while (deadline <= through)
			{
				groups[deadline.stdTime] ~= time;
				deadline = nextOccurrence(deadline, time);
			}
		}
		lastProcessed_ = through;
		foreach (instant; groups.keys.sort)
			due_(groups[instant]);
	}

	private void armNext(SysTime now)
	{
		if (!times_.length)
			return;
		auto through = processedThrough(now);
		auto next = nextOccurrence(through, times_[0]);
		foreach (time; times_[1 .. $])
			next = min(next, nextOccurrence(through, time));
		cancel_ = clock_.arm(next - now, {
			cancel_ = null;
			auto firedAt = clock_.now();
			processElapsed(firedAt);
			armNext(firedAt);
		});
	}
}
