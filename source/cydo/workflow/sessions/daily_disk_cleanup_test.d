module cydo.workflow.sessions.daily_disk_cleanup_test;

version (unittest):

import core.time : Duration, hours, minutes, seconds;
import std.datetime.date : DateTime;
import std.datetime.systime : SysTime;
import std.datetime.timezone : PosixTimeZone, SimpleTimeZone, TimeZone, UTC;
import std.process : environment;

import cydo.foundation.testing : externalTestsEnabled, PinKind, requiredPin;
import cydo.workflow.sessions.daily_disk_cleanup : DailyDiskCleanup, DailyDiskCleanupClock;

private SysTime utc(string dateTime)
{
	return SysTime(DateTime.fromISOExtString(dateTime), UTC());
}

// Use explicit transitions so these tests work without a host time-zone database.
private final class TransitionZone : TimeZone
{
	private long transition;
	private bool spring;
	private enum hour = 36_000_000_000L;

	this(SysTime at, bool spring) immutable
	{
		super("Daily cleanup test zone", "STD", "DST");
		this.transition = at.stdTime;
		this.spring = spring;
	}

	override @property bool hasDST() @safe const nothrow { return true; }
	override bool dstInEffect(long instant) @safe const scope nothrow
	{
		return (instant >= transition) == spring;
	}

	override long utcToTZ(long instant) @safe const scope nothrow
	{
		return instant + (dstInEffect(instant) ? hour : 0);
	}

	override long tzToUTC(long local) @safe const scope nothrow
	{
		return local - (dstInEffect(local - hour) ? hour : 0);
	}
}

private final class ScheduleFixture
{
	SysTime now;
	SysTime deadline;
	void delegate() callback;
	string[][] calls;
	DailyDiskCleanup scheduler;

	this(SysTime now)
	{
		this.now = now;
		scheduler = new DailyDiskCleanup(DailyDiskCleanupClock(() => this.now,
			(Duration delay, void delegate() fire) {
				assert(callback is null && delay > Duration.zero);
				deadline = this.now + delay;
				callback = fire;
				return () { callback = null; };
			}), (string[] times) { calls ~= times.dup; });
	}

	void fireAt(SysTime instant)
	{
		assert(callback !is null && deadline <= instant);
		now = now + (instant - now);
		auto fire = callback;
		callback = null;
		fire();
	}
}

@("Daily disk cleanup starts with the next occurrence and repeats the next day")
unittest
{
	auto fixture = new ScheduleFixture(utc("2026-03-20T09:00:00"));
	fixture.scheduler.refresh(["08:00"]);
	assert(fixture.calls.length == 0);
	assert(fixture.deadline == utc("2026-03-21T08:00:00"));
	fixture.fireAt(utc("2026-03-21T08:00:00"));
	assert(fixture.calls == [["08:00"]]);
	assert(fixture.deadline == utc("2026-03-22T08:00:00"));
	fixture.fireAt(utc("2026-03-22T08:00:00"));
	assert(fixture.calls == [["08:00"], ["08:00"]]);
}

@("Daily disk cleanup runs at the first valid minute after a spring gap")
unittest
{
	auto jump = utc("2026-03-29T02:00:00");
	auto zone = new immutable TransitionZone(jump, true);
	auto fixture = new ScheduleFixture((jump - 30.minutes).toOtherTZ(zone));
	fixture.scheduler.refresh(["02:30"]);
	assert(fixture.deadline == jump);
	fixture.fireAt(jump);
	assert(fixture.calls == [["02:30"]]);
	assert(fixture.deadline == utc("2026-03-30T01:30:00"));
}

@("Daily disk cleanup uses the first occurrence of a repeated fall minute")
unittest
{
	auto jump = utc("2026-10-25T02:00:00");
	auto zone = new immutable TransitionZone(jump, false);
	auto fixture = new ScheduleFixture((jump - 1.hours).toOtherTZ(zone));
	fixture.scheduler.refresh(["02:30"]);
	assert(fixture.deadline == jump - 30.minutes);
	fixture.fireAt(jump - 30.minutes);
	assert(fixture.calls == [["02:30"]]);
	assert(fixture.deadline == utc("2026-10-26T02:30:00"));

	auto restarted = new ScheduleFixture((jump + 10.minutes).toOtherTZ(zone));
	restarted.scheduler.refresh(["02:30"]);
	assert(restarted.calls.length == 0);
	assert(restarted.deadline == utc("2026-10-26T02:30:00"));
}

@("Daily disk cleanup delivers both elapsed deadlines in order after a delayed callback")
unittest
{
	auto fixture = new ScheduleFixture(utc("2026-03-20T07:59:00"));
	fixture.scheduler.refresh(["08:01", "08:00"]);
	assert(fixture.deadline == utc("2026-03-20T08:00:00"));
	fixture.fireAt(utc("2026-03-20T08:02:00"));
	assert(fixture.calls == [["08:00"], ["08:01"]]);
	assert(fixture.deadline == utc("2026-03-21T08:00:00"));
}

@("Daily disk cleanup refresh delivers a missed unchanged schedule once")
unittest
{
	auto fixture = new ScheduleFixture(utc("2026-03-20T07:59:00"));
	fixture.scheduler.refresh(["08:00"]);
	fixture.now = utc("2026-03-20T08:02:00");
	fixture.scheduler.refresh(["08:00"]);
	assert(fixture.calls == [["08:00"]]);
	fixture.scheduler.refresh(["08:00"]);
	assert(fixture.calls == [["08:00"]]);
	assert(fixture.deadline == utc("2026-03-21T08:00:00"));
	fixture.fireAt(fixture.deadline);
	assert(fixture.calls == [["08:00"], ["08:00"]]);
}

private bool pinnedZonesAvailable()
{
	return "CYDO_TEST_ZONEINFO" in environment
		|| externalTestsEnabled("daily cleanup with pinned time-zone data");
}

private auto pinnedZone(string name)
{
	return PosixTimeZone.getTimeZone(name, requiredPin("CYDO_TEST_ZONEINFO", PinKind.directory));
}

@("Daily disk cleanup runs at Nuuk's transition across local midnight")
unittest
{
	if (!pinnedZonesAvailable())
		return;
	auto zone = pinnedZone("America/Nuuk");
	auto fixture = new ScheduleFixture(utc("2026-03-29T00:29:00").toOtherTZ(zone));
	fixture.scheduler.refresh(["23:30"]);
	auto transition = utc("2026-03-29T01:00:00");
	assert(fixture.deadline == transition);
	fixture.fireAt(transition);
	assert(fixture.calls == [["23:30"]]);
}

@("Daily disk cleanup runs at the first valid instant of New York's spring gap")
unittest
{
	if (!pinnedZonesAvailable())
		return;
	auto zone = pinnedZone("America/New_York");
	auto fixture = new ScheduleFixture(utc("2026-03-08T06:59:00").toOtherTZ(zone));
	fixture.scheduler.refresh(["02:30"]);
	auto transition = utc("2026-03-08T07:00:00");
	assert(fixture.deadline == transition);
	fixture.fireAt(transition);
	assert(fixture.calls == [["02:30"]]);
}

@("Daily disk cleanup uses New York's first fall occurrence and skips the repeated one")
unittest
{
	if (!pinnedZonesAvailable())
		return;
	auto zone = pinnedZone("America/New_York");
	auto fixture = new ScheduleFixture(utc("2026-11-01T05:29:00").toOtherTZ(zone));
	fixture.scheduler.refresh(["01:30"]);
	auto first = utc("2026-11-01T05:30:00");
	auto nextDay = utc("2026-11-02T06:30:00");
	assert(fixture.deadline == first);
	fixture.fireAt(first);
	assert(fixture.calls == [["01:30"]]);
	assert(fixture.deadline == nextDay);

	auto restarted = new ScheduleFixture(utc("2026-11-01T06:15:00").toOtherTZ(zone));
	restarted.scheduler.refresh(["01:30"]);
	assert(restarted.calls.length == 0);
	assert(restarted.deadline == nextDay);
}

@("Daily disk cleanup preserves a fixed time-zone offset with seconds")
unittest
{
	auto zone = new immutable SimpleTimeZone(20.seconds);
	auto fixture = new ScheduleFixture(utc("2026-03-20T07:58:00").toOtherTZ(zone));
	fixture.scheduler.refresh(["08:00"]);
	auto exact = utc("2026-03-20T07:59:40");
	assert(fixture.deadline == exact);
	fixture.fireAt(exact);
	assert(fixture.calls == [["08:00"]]);
}
