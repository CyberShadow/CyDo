module cydo.domain.usage.history_derivation;

import std.algorithm : count, max, min, sort, uniq;
version (unittest) import std.algorithm : equal, map;
import std.math : abs;
import std.typecons : Nullable, nullable;

import cydo.protocol : UsageHistoryPacePoint, UsageHistoryRun;

enum RUN_GAP = 3600;
enum usageHistoryMaxBuckets = 400;
enum resetTolerance = 600;
enum usageEpsilon = 1e-6;

struct HistoryRun
{
	UsageHistoryRun wire;
	Nullable!long periodSeconds;
	Nullable!long earlyStart;
	long id;
	bool imported;
	alias wire this;
}

long usageHistoryStep(long duration) pure
{
	enum baseStep = 300;
	enum span = usageHistoryMaxBuckets * baseStep;
	return ((duration - 1) / span + 1) * baseStep;
}

HistoryRun[][] usageEpisodes(HistoryRun[] runs) pure
{
	enum dropConfirmation = 1800;
	HistoryRun[] retained;
	long[Nullable!long] latestByPeriod;
	foreach (ref run; runs)
	{
		const reset = run.resetsAt.get;
		auto latestForPeriod = run.periodSeconds in latestByPeriod;
		if (latestForPeriod && reset < *latestForPeriod - resetTolerance)
			continue;
		if (!latestForPeriod || reset > *latestForPeriod)
			latestByPeriod[run.periodSeconds] = reset;
		retained ~= run;
	}

	HistoryRun[][] episodes;
	long earliestReset, latestReset;
	double high;
	Nullable!long earlyStart;
	foreach (i, ref run; retained)
	{
		const reset = run.resetsAt.get;
		const used = run.utilization.get;
		const sameReset = episodes.length && run.first < episodes[$ - 1][0].resetsAt.get
			&& max(latestReset, reset) - min(earliestReset, reset) <= resetTolerance;
		bool dropped = sameReset && high - used >= 5 - usageEpsilon && used <= high / 2 + usageEpsilon;
		if (dropped)
		{
			foreach (ref later; retained[i + 1 .. $])
			{
				if (later.first - run.first > dropConfirmation)
					break;
				// Only observations with the same reset can contradict the drop.
				if (abs(later.resetsAt.get - reset) <= resetTolerance
					&& later.utilization.get > (used + high) / 2 + usageEpsilon)
				{
					dropped = false;
					break;
				}
			}
		}

		if (!sameReset || dropped)
		{
			earlyStart = dropped ? nullable(episodes[$ - 1][$ - 1].last) : Nullable!long.init;
			episodes ~= cast(HistoryRun[]) null;
			earliestReset = latestReset = reset;
			high = used;
		}
		else
		{
			earliestReset = min(earliestReset, reset);
			latestReset = max(latestReset, reset);
			high = max(high, used);
		}
		auto member = run;
		member.earlyStart = earlyStart;
		episodes[$ - 1] ~= member;
	}
	return episodes;
}

void connectUsageRuns(HistoryRun[] runs) pure
{
	foreach (i, ref run; runs)
		run.connectedToPrevious = i != 0 && run.first - runs[i - 1].last <= RUN_GAP;
}

HistoryRun[] clipReturnedRuns(HistoryRun[] runs, long from, long to) pure
{
	if (runs.length && runs[0].last < from && (runs.length == 1 || !runs[1].connectedToPrevious))
		runs = runs[1 .. $];
	if (runs.length && runs[$ - 1].first >= to && !runs[$ - 1].connectedToPrevious)
		runs = runs[0 .. $ - 1];

	foreach (ref run; runs)
	{
		if (run.last < from || run.first >= to)
			continue;
		run.first = max(run.first, from);
		run.last = min(run.last, to);
	}
	return runs;
}

UsageHistoryPacePoint[] derivePace(const HistoryRun[] runs, long from, long to, long step) pure
{
	long[] times;
	for (long t = from; t < to; t += step)
		times ~= t;
	foreach (i, ref run; runs)
	{
		if (run.first >= from && run.first < to)
			times ~= run.first;
		if (run.last >= from && run.last < to)
			times ~= run.last;
		if (i && !run.connectedToPrevious)
		{
			const lo = max(runs[i - 1].last + 1, from);
			const hi = min(run.first - 1, to - 1);
			if (lo <= hi)
			{
				// Consecutive runs have no observation endpoints between them.
				const untilGrid = (step - (lo - from) % step) % step;
				if (untilGrid > hi - lo)
					times ~= lo;
			}
		}
	}

	UsageHistoryPacePoint[] points;
	size_t next;
	foreach (t; times.sort.uniq)
	{
		while (next < runs.length && runs[next].first <= t)
			++next;
		Nullable!double value;
		if (next)
		{
			const run = runs[next - 1];
			const period = run.periodSeconds;
			const held = t <= run.last || (next < runs.length && runs[next].connectedToPrevious);
			if (held && (!period.isNull || !run.earlyStart.isNull) && !run.resetsAt.isNull && !run.utilization.isNull && t < run.resetsAt.get)
			{
				const reset = run.resetsAt.get;
				const start = run.earlyStart.isNull ? reset - period.get : run.earlyStart.get;
				const elapsed = cast(double) (t - start) / (reset - start);
				if (elapsed > 0.05)
					value = run.utilization.get / elapsed;
			}
		}
		points ~= UsageHistoryPacePoint(t, value);
	}
	return points;
}

HistoryRun[] mergeUsageRuns(HistoryRun[] runs, long from, long to, long step) pure
{
	if (runs.count!(run => run.last >= from && run.first < to) <= 2 * usageHistoryMaxBuckets)
		return runs;

	HistoryRun[] merged;
	foreach (ref run; runs)
	{
		if (!run.connectedToPrevious || merged[$ - 1].last < from || run.first >= to
			|| (merged[$ - 1].first - from) / step != (min(run.last, to - 1) - from) / step)
		{
			merged ~= run;
			continue;
		}

		ref previous = merged[$ - 1];
		previous.last = run.last;
		if (!run.utilization.isNull && (previous.utilization.isNull || run.utilization.get > previous.utilization.get))
		{
			previous.utilization = run.utilization;
			previous.resetsAt = run.resetsAt;
			previous.periodSeconds = run.periodSeconds;
		}
	}
	return merged;
}

unittest // Reset jitter stays within an instance, and a reset jump or rollover starts a new one.
{
	HistoryRun[] runs = [
		HistoryRun(UsageHistoryRun(100, 100, nullable(1.0), nullable(10_000L))),
		HistoryRun(UsageHistoryRun(200, 200, nullable(1.0), nullable(10_060L))),
		HistoryRun(UsageHistoryRun(300, 300, nullable(1.0), nullable(11_000L))),
		HistoryRun(UsageHistoryRun(11_000, 11_000, nullable(1.0), nullable(11_060L))),
	];
	assert(usageEpisodes(runs).map!(episode => episode.length).equal([2, 1, 1]));
}

unittest // Pace uses the held run and stops at gaps, during the first 5%, and at reset.
{
	HistoryRun[] runs = [
		HistoryRun(UsageHistoryRun(0, 3_000, nullable(20.0), nullable(18_000L)), nullable(18_000L)),
		HistoryRun(UsageHistoryRun(4_000, 4_000, nullable(25.0), nullable(18_000L)), nullable(18_000L)),
		HistoryRun(UsageHistoryRun(9_000, 19_000, nullable(30.0), nullable(18_000L)), nullable(18_000L)),
	];
	connectUsageRuns(runs);
	runs = clipReturnedRuns(runs, 0, 18_600);
	assert(runs[1].connectedToPrevious && !runs[2].connectedToPrevious);
	assert(runs[2].last == 18_600);

	Nullable!double[long] values;
	foreach (point; derivePace(runs, 0, 18_600, 300))
		values[point.t] = point.value;
	assert(values[600].isNull && values[900].isNull);
	assert(values[3_600].get == 100);
	assert(!values[4_000].isNull);
	assert(values[6_000].isNull);
	assert(values[9_000].get == 60);
	assert(values[18_000].isNull && values[18_300].isNull);
	assert(18_600L !in values);
}

unittest // Downsampling keeps the maximum and preserves gaps inside a step.
{
	HistoryRun[] runs;
	foreach (i; 0 .. 801)
	{
		const t = i < 2 ? i : 5_000 + i;
		runs ~= HistoryRun(UsageHistoryRun(t, t, nullable(cast(double) i)));
	}
	connectUsageRuns(runs);
	runs = clipReturnedRuns(runs, 0, 6_000);
	const merged = mergeUsageRuns(runs, 0, 6_000, 6_000);
	assert(merged.length == 2);
	assert(merged[0].first == 0 && merged[0].last == 1 && merged[0].utilization.get == 1);
	assert(merged[1].first == 5_002 && merged[1].last == 5_800 && merged[1].utilization.get == 800);
	assert(!merged[1].connectedToPrevious);
}

unittest // A clipped endpoint at an aligned exclusive bound belongs to the final in-range step.
{
	enum to = 120_000L;
	HistoryRun[] runs;
	foreach (i; 0 .. 799)
		runs ~= HistoryRun(UsageHistoryRun(i, i, nullable(10.0)));
	runs ~= HistoryRun(UsageHistoryRun(119_750, 119_750, nullable(30.0)));
	runs ~= HistoryRun(UsageHistoryRun(119_800, 120_100, nullable(50.0)));
	connectUsageRuns(runs);
	runs = clipReturnedRuns(runs, 0, to);

	const merged = mergeUsageRuns(runs, 0, to, usageHistoryStep(to));
	assert(merged[$ - 1].first == 119_750);
	assert(merged[$ - 1].last == to && merged[$ - 1].utilization.get == 50);
	assert(!merged[$ - 1].connectedToPrevious);
}

unittest // The step rounds up to five-minute multiples and caps the bucket count.
{
	assert(usageHistoryStep(1) == 300);
	assert(usageHistoryStep(120_000) == 300);
	assert(usageHistoryStep(120_001) == 600);
	foreach (days; 1 .. 401)
	{
		const duration = days * 86_400L;
		const step = usageHistoryStep(duration);
		assert(step % 300 == 0);
		assert((duration - 1) / step + 1 <= usageHistoryMaxBuckets);
	}
}

unittest // Both cuts and a range wholly inside a hold preserve the held pace.
{
	const source = [
		HistoryRun(UsageHistoryRun(2_900, 3_000, nullable(30.0), nullable(18_000L)), nullable(18_000L)),
		HistoryRun(UsageHistoryRun(3_900, 4_000, nullable(50.0), nullable(18_000L)), nullable(18_000L)),
	];
	foreach (bounds; [[3_000L, 4_000], [3_600L, 4_000], [3_000L, 3_800], [3_300L, 3_800]])
	{
		auto runs = source.dup;
		connectUsageRuns(runs);
		runs = clipReturnedRuns(runs, bounds[0], bounds[1]);
		assert(runs.length == 2 && runs[1].connectedToPrevious);
		auto points = derivePace(runs, bounds[0], bounds[1], 300);
		bool found;
		foreach (point; points)
		{
			assert(point.t >= bounds[0] && point.t < bounds[1]);
			if (point.t == 3_600)
			{
				assert(point.value.get == 150);
				found = true;
			}
		}
		assert(found);
	}
}

unittest // A sub-step outage still inserts a break between sampled endpoints.
{
	auto runs = [
		HistoryRun(UsageHistoryRun(3_300, 3_300, nullable(30.0), nullable(18_000L)), nullable(18_000L)),
		HistoryRun(UsageHistoryRun(7_200, 7_200, nullable(50.0), nullable(18_000L)), nullable(18_000L)),
	];
	connectUsageRuns(runs);
	const points = derivePace(runs, 3_000, 10_000, 4_500);
	assert(points[1].t == 3_300 && !points[1].value.isNull);
	assert(points[2].t == 3_301 && points[2].value.isNull);
	assert(points[3].t == 7_200 && !points[3].value.isNull);
}

unittest // Context runs do not count toward the downsampling threshold or merge with in-range runs.
{
	foreach (count; [800, 801])
	{
		auto runs = [HistoryRun(UsageHistoryRun(0, 0, nullable(10.0)))];
		foreach (i; 1 .. count + 1)
			runs ~= HistoryRun(UsageHistoryRun(i, i, nullable(20.0)));
		runs ~= HistoryRun(UsageHistoryRun(1_001, 1_001, nullable(30.0)));
		connectUsageRuns(runs);
		runs = clipReturnedRuns(runs, 1, 1_000);

		const merged = mergeUsageRuns(runs, 1, 1_000, 1_000);
		assert(merged.length == (count == 800 ? 802 : 3));
		assert(merged[0].first == 0 && merged[0].last == 0 && merged[0].utilization.get == 10);
		assert(merged[$ - 1].first == 1_001 && merged[$ - 1].last == 1_001
			&& merged[$ - 1].utilization.get == 30);
	}
}

unittest // The in-range portion of a gap gets a break even if its other run is outside the range.
{
	auto runs = [
		HistoryRun(UsageHistoryRun(0, 1_700, nullable(30.0), nullable(18_000L)), nullable(18_000L)),
		HistoryRun(UsageHistoryRun(5_400, 6_000, nullable(50.0), nullable(18_000L)), nullable(18_000L)),
	];
	connectUsageRuns(runs);
	assert(clipReturnedRuns(runs, 0, 1_800).length == 1);
	const trailing = derivePace(runs, 0, 1_800, 300);
	assert(trailing[$ - 2].t == 1_700 && !trailing[$ - 2].value.isNull);
	assert(trailing[$ - 1].t == 1_701 && trailing[$ - 1].value.isNull);

	foreach (from; [5_300L, 5_301L])
	{
		assert(clipReturnedRuns(runs, from, 6_000).length == 1);
		const leading = derivePace(runs, from, 6_000, 300);
		assert(leading[0].t == from && leading[0].value.isNull);
		assert(leading[1].t == 5_400 && !leading[1].value.isNull);
	}
}

unittest // A disconnected successor at the exclusive end delimits the gap without contributing a point.
{
	auto runs = [
		HistoryRun(UsageHistoryRun(1_200, 1_700, nullable(30.0), nullable(18_000L)), nullable(18_000L)),
		HistoryRun(UsageHistoryRun(5_400, 5_400, nullable(50.0), nullable(18_000L)), nullable(18_000L)),
	];
	connectUsageRuns(runs);
	const points = derivePace(runs, 1_200, 5_400, 4_500);
	assert(points.length == 3);
	assert(points[0].t == 1_200 && !points[0].value.isNull);
	assert(points[1].t == 1_700 && !points[1].value.isNull);
	assert(points[2].t == 1_701 && points[2].value.isNull);
}

unittest // Reset tolerance is the full spread of the instance.
{
	auto runs = [
		HistoryRun(UsageHistoryRun(100, 100, nullable(1.0), nullable(18_500L))),
		HistoryRun(UsageHistoryRun(200, 200, nullable(1.0), nullable(18_000L))),
		HistoryRun(UsageHistoryRun(300, 300, nullable(1.0), nullable(19_000L))),
	];
	assert(usageEpisodes(runs).map!(episode => episode.length).equal([2, 1]));
}

unittest // A large drop needs time to recover under the same reset.
{
	foreach (before, after; [99.0: 0.0, 9.0: 0.0, 1.0: 0.04, 42.0: 41.0, 44.0: 32.0])
	{
		auto runs = [
			HistoryRun(UsageHistoryRun(1000, 1100, nullable(before), nullable(18000L)), nullable(18000L)),
			HistoryRun(UsageHistoryRun(1200, 1200, nullable(after), nullable(18000L)), nullable(18000L)),
		];
		auto episodes = usageEpisodes(runs);
		assert(episodes.length == (before - after >= 5 && after <= before / 2 ? 2 : 1));
		if (episodes.length == 2)
			assert(episodes[1][0].earlyStart.get == 1100);
		runs ~= HistoryRun(UsageHistoryRun(1500, 1500, nullable(before), nullable(18000L)), nullable(18000L));
		assert(usageEpisodes(runs).length == 1);
		runs[$ - 1].resetsAt = 30_000L;
		assert(usageEpisodes(runs).length == episodes.length + 1);
	}
}

unittest // A moved reset starts once. Late readings with its old label stay out.
{
	auto runs = [
		HistoryRun(UsageHistoryRun(100, 100, nullable(99.0), nullable(18000L)), nullable(18000L)),
		HistoryRun(UsageHistoryRun(200, 200, nullable(0.0), nullable(28000L)), nullable(18000L)),
		HistoryRun(UsageHistoryRun(300, 300, nullable(99.0), nullable(18000L)), nullable(18000L)),
		HistoryRun(UsageHistoryRun(400, 400, nullable(10.0), nullable(28000L)), nullable(18000L)),
	];
	auto episodes = usageEpisodes(runs);
	assert(episodes.map!(episode => episode.length).equal([1, 2]));
	assert(episodes[1][0].earlyStart.isNull);
	runs[2].periodSeconds = 3600L;
	assert(usageEpisodes(runs).map!(episode => episode.length).equal([1, 1, 1, 1]));
}

unittest // Late stale highs cannot veto a same-reset drop, even across a period change.
{
	foreach (interleave; [false, true])
	{
		auto runs = [
			HistoryRun(UsageHistoryRun(0, 0, nullable(99.0), nullable(28_000L)), nullable(18_000L)),
			HistoryRun(UsageHistoryRun(300, 300, nullable(0.0), nullable(28_000L)), nullable(18_000L)),
			HistoryRun(UsageHistoryRun(600, 600, nullable(25.0), nullable(28_000L)), nullable(18_000L)),
			HistoryRun(UsageHistoryRun(900, 900, nullable(90.0), nullable(32_000L)), nullable(18_000L)),
		];
		if (interleave)
			runs ~= HistoryRun(UsageHistoryRun(1200, 1200, nullable(20.0), nullable(10_000L)), nullable(3600L));
		runs ~= HistoryRun(UsageHistoryRun(1500, 1500, nullable(99.0), nullable(28_000L)), nullable(18_000L));
		const episodes = usageEpisodes(runs);
		assert(episodes.map!(episode => episode.length).equal(interleave ? [1, 2, 1, 1] : [1, 2, 1]));
		assert(episodes[1][0].earlyStart.get == 0);
	}
}

unittest // Import rounding at the drop thresholds and rebound midpoint.
{
	foreach (example; [
		[0.092 * 100, 0.042 * 100, 5.0],
		[0.112 * 100, 5.6 + usageEpsilon / 2, 6.0],
		[12.0, 4.0, 8.0 + usageEpsilon / 2],
	])
	{
		auto runs = [
			HistoryRun(UsageHistoryRun(0, 0, nullable(example[0]), nullable(18_000L)), nullable(18_000L)),
			HistoryRun(UsageHistoryRun(300, 300, nullable(example[1]), nullable(18_000L)), nullable(18_000L)),
			HistoryRun(UsageHistoryRun(600, 600, nullable(example[2]), nullable(18_000L)), nullable(18_000L)),
		];
		assert(usageEpisodes(runs).map!(episode => episode.length).equal([1, 2]));
	}
}

unittest // The origin of a shortened window survives a query starting after the drop.
{
	auto runs = [
		HistoryRun(UsageHistoryRun(1000, 2000, nullable(99.0), nullable(18000L)), nullable(18000L)),
		HistoryRun(UsageHistoryRun(2200, 5900, nullable(4.0), nullable(18000L)), nullable(18000L)),
	];
	auto episode = usageEpisodes(runs)[1];
	const points = derivePace(episode, 2800, 5900, 800);
	assert(points[0].value.isNull && points[1].value.get == 40);
	assert(derivePace(episode, 3600, 5900, 800)[0].value.get == 40);
}
