/// Daily evidence of how many recorded tokens go with each percentage point of
/// a plan limit: the raw input of the fitted cost model.
module cydo.domain.usage.capacity_evidence;

import std.algorithm : any, filter, map, max, min, sort, splitter;
import std.array : array;
import std.conv : ConvException, to;
import std.exception : enforce;
import std.range : assumeSorted;
import std.typecons : Nullable;

import cydo.domain.storage.persistence : RawUsageTokenBucket;
import cydo.domain.usage.history_derivation : HistoryRun, RUN_GAP, usageEpisodes, usageEpsilon;
import cydo.domain.usage.model_keys : tokenAppliesTo, usageModelKey, usageRowDriver;
import cydo.protocol :
	UsageCapacityBlock, UsageCapacityDay, UsageCapacityRow, UsageCapacityTokens, UsageOrigin;

/// Plan readings trail tokens by 5 to 12 minutes.
enum TOKEN_LAG = 450;
private enum BLOCK = 3 * 3600;
private enum DAY = 86_400;

/// The offset from UTC from `at` on. The first one also covers earlier times.
struct UtcOffset
{
	long at;
	long seconds;
}

/// Parses `<unix>:<seconds>,…`. Throws ConvException.
UtcOffset[] parseUtcOffsets(string text) pure
{
	UtcOffset[] offsets;
	foreach (entry; text.splitter(','))
	{
		auto parts = entry.splitter(':').array;
		enforce!ConvException(parts.length == 2, "Expected unix:seconds in utcOffsets");
		const offset = UtcOffset(parts[0].to!long, parts[1].to!long);
		enforce!ConvException(offset.seconds > -DAY && offset.seconds < DAY, "UTC offset out of range");
		enforce!ConvException(!offsets.length || offset.at > offsets[$ - 1].at, "utcOffsets times must increase");
		offsets ~= offset;
	}
	enforce!ConvException(offsets.length, "Empty utcOffsets");
	return offsets;
}

/// Calendar days of a zone given by its offset changes. Dates count from the Unix epoch.
struct LocalDays
{
	const(UtcOffset)[] offsets;

	/// The first instant whose local date is `date` or later.
	long start(long date) const pure
	{
		foreach (i, offset; offsets)
		{
			const first = max(i ? offset.at : long.min, date * DAY - offset.seconds);
			if (i + 1 == offsets.length || first < offsets[i + 1].at)
				return first;
		}
		assert(false, "No UTC offsets");
	}

	/// The date of the day containing `t`.
	long dateAt(long t) const pure
	{
		long seconds = offsets[0].seconds;
		foreach (offset; offsets)
			if (offset.at <= t)
				seconds = offset.seconds;
		const local = t + seconds;
		long date = local / DAY - (local % DAY < 0);
		// A clock set back across midnight repeats the previous date.
		while (start(date + 1) <= t)
			++date;
		return date;
	}
}

struct ClosedBlock
{
	long to, next;
}

/// The end of the last block completed by `now`, and of the one after it.
ClosedBlock closedBlock(const LocalDays days, long now) pure
{
	const date = days.dateAt(now);
	const start = days.start(date);
	const to = start + (now - start) / BLOCK * BLOCK;
	return ClosedBlock(to, min(to + BLOCK, days.start(date + 1)));
}

struct CapacityRowInput
{
	string id, label;
	Nullable!(string[]) models;
	/// All stored runs with a utilization and a reset time, in order, also those after the
	/// last closed block: they decide how the readings before its end are classified.
	HistoryRun[] runs;
}

private struct TokenSample
{
	long time;
	bool imported;
	UsageCapacityTokens tokens;
}

private struct Increase
{
	long date;
	double points;
	double tokensPerPoint;
}

private struct DayEvidence
{
	UsageCapacityDay wire;
	long date;
	bool live, imported;
}

private TokenSample[] rowSamples(const CapacityRowInput row, const RawUsageTokenBucket[] buckets)
{
	const driver = usageRowDriver(row.id);
	Nullable!string[string] keys;
	TokenSample[] samples;
	foreach (ref bucket; buckets)
	{
		UsageCapacityTokens tokens = bucket.tokens;
		auto key = tokens.model in keys;
		if (!key)
		{
			keys[tokens.model] = tokenAppliesTo(row.id, row.models, tokens.model)
				? Nullable!string(usageModelKey(driver, tokens.model).get(tokens.model))
				: Nullable!string.init;
			key = tokens.model in keys;
		}
		if (key.isNull || tokens.input + tokens.cacheRead + tokens.cacheWrite + tokens.output == 0)
			continue;
		tokens.model = key.get;
		samples ~= TokenSample(bucket.midpoint + TOKEN_LAG, bucket.imported, tokens);
	}
	return samples;
}

/// The samples in [from, to).
private const(TokenSample)[] within(const TokenSample[] samples, long from, long to) pure
{
	auto times = samples.map!(sample => sample.time).assumeSorted;
	return samples[times.lowerBound(from).length .. times.lowerBound(to).length];
}

/// Connected stretches of one reset episode whose readings neither dip nor reach the cap.
private HistoryRun[][] eligibleSpans(HistoryRun[] episode) pure
{
	HistoryRun[][] spans;
	double high = -1;
	bool open;
	foreach (ref run; episode)
	{
		const used = run.utilization.get;
		const usable = used < 100 - usageEpsilon && used >= high - usageEpsilon;
		high = max(high, used);
		if (usable)
		{
			if (!open || run.first - spans[$ - 1][$ - 1].last > RUN_GAP)
				spans ~= null;
			spans[$ - 1] ~= run;
		}
		open = usable;
	}
	return spans;
}

/// The index of the reading that a cut at `t` holds: the span's first one at its start,
/// and elsewhere the last one at or before `t`. Readings can share a second.
private size_t heldAt(const HistoryRun[] span, long t) pure
{
	return t == span[0].first ? 0
		: span.map!(run => run.first).assumeSorted.lowerBound(t + 1).length - 1;
}

/// The median over points, not over increases: each increase weighs its points.
/// When the weight splits exactly in half, this is the mean of the two middle
/// values, as for a median over one value per whole point.
private double medianByPoints(const Increase[] sorted) pure
{
	double total = 0;
	foreach (ref increase; sorted)
		total += increase.points;
	// Relative to the total, so that the last increase can never count as a tie.
	const tolerance = total * 1e-9;
	double below = 0;
	foreach (i, ref increase; sorted)
	{
		below += increase.points;
		if (below > total / 2 + tolerance)
			return increase.tokensPerPoint;
		if (below >= total / 2 - tolerance)
			return (increase.tokensPerPoint + sorted[i + 1].tokensPerPoint) / 2;
	}
	assert(false, "No increases");
}

/// Dates on which too much of the rise came with hardly any recorded tokens.
private bool[long] suspectDates(Increase[] increases) pure
{
	bool[long] suspect;
	if (!increases.length)
		return suspect;

	increases.sort!((a, b) => a.tokensPerPoint < b.tokensPerPoint);
	const dryBelow = medianByPoints(increases) / 10;
	double[long] total, dry;
	foreach (ref increase; increases)
	{
		total[increase.date] = total.get(increase.date, 0) + increase.points;
		if (increase.tokensPerPoint < dryBelow)
			dry[increase.date] = dry.get(increase.date, 0) + increase.points;
	}
	foreach (date, points; dry)
		if (points >= 2 - usageEpsilon && points > total[date] / 4 + usageEpsilon)
			suspect[date] = true;
	return suspect;
}

private struct RowEvidence
{
	DayEvidence[] days;
	bool[long] suspect;
}

/// The evidence up to `to`, which cuts spans exactly as an internal block end does: a
/// reading at `to` counts, tokens at `to` do not, and nothing later is read. For an
/// episode with matching tokens before `to`, a block is therefore the same whether it
/// ends at `to` or earlier. An episode is skipped as a whole unless a matching token
/// lies inside one of its spans before `to`.
private RowEvidence rowEvidence(CapacityRowInput row, const RawUsageTokenBucket[] buckets,
	const LocalDays local, long to)
{
	const samples = rowSamples(row, buckets);
	RowEvidence result;
	Increase[] increases;
	foreach (episode; usageEpisodes(row.runs))
	{
		auto spans = eligibleSpans(episode).filter!(span => span[0].first < to).array;
		if (!spans.any!(span => within(samples, span[0].first, min(span[$ - 1].last, to)).length))
			continue;

		foreach (span; spans)
			addSpan(result.days, increases, span, min(span[$ - 1].last, to), samples, local);
	}
	result.suspect = suspectDates(increases);
	return result;
}

/// Cuts a span, up to `end`, into days and blocks, and collects the increases
/// between readings that each day's blocks carry.
private void addSpan(ref DayEvidence[] days, ref Increase[] increases, const HistoryRun[] span,
	long end, const TokenSample[] samples, const LocalDays local)
{
	const start = span[0].first;
	for (long date = local.dateAt(start); local.start(date) < end; ++date)
	{
		const dayStart = local.start(date), dayEnd = local.start(date + 1);
		const from = max(start, dayStart), to = min(end, dayEnd);
		if (to <= from)
			continue;

		if (!days.length || days[$ - 1].date != date)
			days ~= DayEvidence(UsageCapacityDay(dayStart, dayEnd), date);
		auto day = &days[$ - 1];
		++day.wire.pieces;
		foreach (ref run; span[heldAt(span, from) .. heldAt(span, to) + 1])
		{
			day.imported |= run.imported;
			day.live |= !run.imported;
		}

		for (long blockStart = dayStart; blockStart < to; blockStart += BLOCK)
		{
			const x = max(from, blockStart), y = min(to, blockStart + BLOCK);
			if (y <= x)
				continue;

			const held = heldAt(span, x), heldAfter = heldAt(span, y);
			foreach (i; held + 1 .. heldAfter + 1)
			{
				const points = span[i].utilization.get - span[i - 1].utilization.get;
				if (points <= usageEpsilon)
					continue;
				long tokens;
				foreach (ref sample; within(samples, span[i - 1].first, span[i].first))
					tokens += sample.tokens.input + sample.tokens.cacheRead + sample.tokens.cacheWrite
						+ sample.tokens.output;
				increases ~= Increase(date, points, tokens / points);
			}

			// Readings within the float tolerance of each other can differ downwards.
			const rise = max(0.0, span[heldAfter].utilization.get - span[held].utilization.get);
			UsageCapacityTokens[string] totals;
			foreach (ref sample; within(samples, x, y))
			{
				day.imported |= sample.imported;
				day.live |= !sample.imported;
				if (auto total = sample.tokens.model in totals)
				{
					total.input += sample.tokens.input;
					total.cacheRead += sample.tokens.cacheRead;
					total.cacheWrite += sample.tokens.cacheWrite;
					total.output += sample.tokens.output;
				}
				else
					totals[sample.tokens.model] = sample.tokens;
			}
			if (rise > usageEpsilon || totals.length)
				day.wire.blocks ~= UsageCapacityBlock(rise,
					totals.values.sort!((a, b) => a.model < b.model).release);
		}
	}
}

/// The evidence of every row of one account up to `to`, in the order given.
UsageCapacityRow[] capacityEvidence(string account, CapacityRowInput[] rows,
	const RawUsageTokenBucket[] buckets, const LocalDays local, long to)
{
	auto evidence = rows.map!(row => rowEvidence(row, buckets, local, to)).array;

	// Unscoped rows count the same tokens, so a gap in them shows on all of them.
	bool[long] shared_;
	foreach (i, ref row; rows)
		if (row.models.isNull)
			foreach (date; evidence[i].suspect.byKey)
				shared_[date] = true;

	UsageCapacityRow[] result;
	foreach (i, ref row; rows)
	{
		auto suspect = row.models.isNull ? shared_ : evidence[i].suspect;
		auto wire = UsageCapacityRow(account, row.id, row.label);
		foreach (ref day; evidence[i].days.filter!(day => day.wire.blocks.length))
		{
			day.wire.suspect = (day.date in suspect) !is null;
			day.wire.origin = day.live && day.imported ? UsageOrigin.mixed
				: day.imported ? UsageOrigin.imported : UsageOrigin.live;
			wire.days ~= day.wire;
		}
		result ~= wire;
	}
	return result;
}

version (unittest)
{
	import std.algorithm : sum;
	import std.typecons : nullable;

	import cydo.protocol : UsageHistoryRun;

	private HistoryRun testRun(long first, long last, double used, bool imported = false)
	{
		auto run = HistoryRun(UsageHistoryRun(first, last, nullable(used), nullable(10_000_000L)));
		run.imported = imported;
		return run;
	}

	/// A bucket counting at `time`.
	private RawUsageTokenBucket testBucket(long time, long input, string model = "claude-opus-5-5",
		bool imported = false)
	{
		return RawUsageTokenBucket(time - TOKEN_LAG, imported, UsageCapacityTokens(model, input));
	}

	private UsageCapacityBlock testBlock(double rise, long input, string model = "opus")
	{
		return UsageCapacityBlock(rise, input ? [UsageCapacityTokens(model, input)] : null);
	}

	private UsageCapacityDay[] testDays(HistoryRun[] runs, RawUsageTokenBucket[] buckets,
		const UtcOffset[] offsets = [UtcOffset(0, 0)])
	{
		return capacityEvidence("account", [CapacityRowInput("five_hour", "5h", Nullable!(string[]).init, runs)],
			buckets, LocalDays(offsets), long.max)[0].days;
	}
}

unittest // Blocks conserve the rise and tokens of a span, also across midnight.
{
	auto days = testDays([
		testRun(80_000, 80_100, 10), testRun(83_000, 84_000, 12.5), testRun(86_400, 87_000, 15),
		testRun(90_000, 90_100, 15), testRun(93_000, 93_100, 21), testRun(96_000, 100_000, 22),
	], [
		testBucket(79_999, 1), testBucket(80_000, 2), testBucket(86_399, 4), testBucket(86_400, 8),
		testBucket(99_999, 16), testBucket(100_000, 32),
	]);
	assert(days.length == 2);
	assert(days[0] == UsageCapacityDay(0, 86_400, 1, false, UsageOrigin.live, [testBlock(5, 6)]));
	assert(days[1] == UsageCapacityDay(86_400, 172_800, 1, false, UsageOrigin.live,
		[testBlock(7, 8), testBlock(0, 16)]));
	assert(days.map!(day => day.blocks.map!(block => block.rise).sum).sum == 22 - 10);
}

unittest // A bucket counts 450 seconds after its midpoint.
{
	auto days = testDays([testRun(3_600, 7_000, 10), testRun(10_600, 14_000, 11)], [
		RawUsageTokenBucket(10_800 - 451, false, UsageCapacityTokens("claude-opus-5-5", 1)),
		RawUsageTokenBucket(10_800 - 450, false, UsageCapacityTokens("claude-opus-5-5", 2)),
	]);
	assert(days.length == 1);
	assert(days[0].blocks == [testBlock(1, 1), testBlock(0, 2)]);
}

unittest // Days follow the offsets, through every kind of clock change.
{
	enum noon = 10 * DAY + 43_200;
	foreach (offset; [7_200, 20_700])
	{
		const days = LocalDays([UtcOffset(0, offset)]);
		assert(days.start(10) == 10 * DAY - offset && days.start(11) == 11 * DAY - offset);
		assert(days.dateAt(days.start(10) - 1) == 9 && days.dateAt(days.start(10)) == 10);
	}

	const spring = LocalDays([UtcOffset(0, 3_600), UtcOffset(10 * DAY + 3_600, 7_200)]);
	assert(spring.start(11) - spring.start(10) == 23 * 3_600);

	const autumn = LocalDays([UtcOffset(0, 7_200), UtcOffset(10 * DAY + 3_600, 3_600)]);
	assert(autumn.start(11) - autumn.start(10) == 25 * 3_600);
	const autumnStart = autumn.start(10);
	// The ninth block of a 25-hour day lasts one hour.
	assert(closedBlock(autumn, autumn.start(11) - 1) == ClosedBlock(autumnStart + DAY, autumn.start(11)));

	// Clocks go from 00:00 straight to 01:00.
	const skipped = LocalDays([UtcOffset(0, -14_400), UtcOffset(10 * DAY + 14_400, -10_800)]);
	assert(skipped.start(10) == 10 * DAY + 14_400);
	assert(skipped.start(10) - skipped.start(9) == DAY);
	assert(skipped.start(11) - skipped.start(10) == 23 * 3_600);
	assert(skipped.dateAt(skipped.start(10) - 1) == 9 && skipped.dateAt(noon) == 10);

	// Clocks go back from 00:30 to 23:30.
	const repeated = LocalDays([UtcOffset(0, 3_600), UtcOffset(10 * DAY - 1_800, 0)]);
	assert(repeated.start(10) == 10 * DAY - 3_600);
	assert(repeated.dateAt(10 * DAY - 1_800) == 10);

	auto cut = testDays([testRun(10 * DAY - 7_200, 10 * DAY - 7_200, 1), testRun(10 * DAY - 3_600, 10 * DAY, 2)],
		[testBucket(10 * DAY - 7_200, 1), testBucket(10 * DAY - 1, 2)], [UtcOffset(0, 3_600), UtcOffset(10 * DAY + 3_600, 7_200)]);
	assert(cut.length == 2);
	assert(cut[0].end == 10 * DAY - 3_600 && cut[1].start == cut[0].end);
	assert(cut[1].end - cut[1].start == 23 * 3_600);
}

unittest // The open block is excluded, and the next one closes after it.
{
	const utc = LocalDays([UtcOffset(0, 0)]);
	assert(closedBlock(utc, DAY) == ClosedBlock(DAY, DAY + BLOCK));
	assert(closedBlock(utc, DAY + BLOCK - 1) == ClosedBlock(DAY, DAY + BLOCK));
	assert(closedBlock(utc, 2 * DAY - 1) == ClosedBlock(2 * DAY - BLOCK, 2 * DAY));
}

unittest // An early reset with an unchanged reset time never gives a negative rise.
{
	auto days = testDays([
		testRun(100, 200, 80), testRun(300, 400, 90), testRun(500, 600, 1), testRun(700, 800, 4),
	], [testBucket(100, 1), testBucket(500, 2)]);
	assert(days.length == 1 && days[0].pieces == 2);
	assert(days[0].blocks == [testBlock(10, 1), testBlock(3, 2)]);
}

unittest // Dips, gaps over an hour and capped readings are excluded.
{
	auto days = testDays([
		testRun(100, 200, 30), testRun(300, 400, 40), testRun(500, 600, 39),
		testRun(700, 800, 40), testRun(900, 1000, 45),
		testRun(4_601, 4_700, 50), testRun(4_800, 4_900, 52), testRun(5_000, 5_100, 100),
	], [
		testBucket(100, 1), testBucket(500, 100), testBucket(700, 2), testBucket(2_000, 100),
		testBucket(4_601, 4), testBucket(5_000, 100),
	]);
	assert(days.length == 1 && days[0].pieces == 3);
	assert(days[0].blocks == [testBlock(10, 1), testBlock(5, 2), testBlock(2, 4)]);
}

unittest // A reset episode without matching tokens is skipped, as are empty rows.
{
	auto runs = [testRun(100, 200, 80), testRun(300, 400, 90), testRun(500, 600, 1), testRun(700, 800, 4)];
	auto days = testDays(runs, [testBucket(500, 2), testBucket(150, 0)]);
	assert(days.length == 1 && days[0].pieces == 1 && days[0].blocks == [testBlock(3, 2)]);
	assert(!testDays(runs, null).length);
}

unittest // Nothing after `to` adds a day, a span piece or an origin.
{
	auto runs = [testRun(100, 200, 10), testRun(4_000, 4_100, 11, true), testRun(9_000, 9_100, 12, true)];
	auto days = capacityEvidence("account",
		[CapacityRowInput("five_hour", "5h", Nullable!(string[]).init, runs)],
		[testBucket(100, 1), testBucket(9_000, 2)], LocalDays([UtcOffset(0, 0)]), 3_000)[0].days;
	assert(days == [UsageCapacityDay(0, DAY, 1, false, UsageOrigin.live, [testBlock(0, 1)])]);
}

unittest // Tokens are summed by model key, and origins cover runs and buckets.
{
	auto days = testDays([testRun(100, 200, 10, true), testRun(300, 400, 11, true)], [
		testBucket(100, 1, "claude-opus-5-5", true), testBucket(110, 2, "claude-opus-5-6", true),
		testBucket(120, 4, "my-proxy", true),
	]);
	assert(days[0].origin == UsageOrigin.imported);
	assert(days[0].blocks[0].tokens == [
		UsageCapacityTokens("my-proxy", 4), UsageCapacityTokens("opus", 3),
	]);
	assert(testDays([testRun(100, 200, 10, true)], [testBucket(100, 1)])[0].origin == UsageOrigin.mixed);
}

unittest // The median weighs each increase by its points.
{
	alias increase = (double points, double rate) => Increase(0, points, rate);
	assert(medianByPoints([increase(1, 10), increase(1, 30)]) == 20);
	assert(medianByPoints([increase(2, 10), increase(1, 30)]) == 10);
	// The values per point are 10, 20, 30 and 30.
	assert(medianByPoints([increase(1, 10), increase(1, 20), increase(2, 30)]) == 25);
	assert(medianByPoints([increase(1.5, 10), increase(1, 30)]) == 10);
	assert(medianByPoints([increase(0.1, 10), increase(0.2, 20), increase(0.3, 30)]) == 25);
}

unittest // The median is defined for increases far below the tolerance of a reading.
{
	alias increase = (double points, double rate) => Increase(0, points, rate);
	assert(medianByPoints([increase(1.5e-6, 10)]) == 10);
	assert(medianByPoints([increase(1.5e-6, 10), increase(1.5e-6, 30)]) == 20);
	assert(medianByPoints([increase(1.5e-6, 10), increase(2e-6, 20), increase(1.5e-6, 30)]) == 20);
	assert(medianByPoints([increase(1.5e-6, 10), increase(100, 30)]) == 30);
	assert(medianByPoints([increase(100, 10), increase(1.5e-6, 30)]) == 10);

	foreach (rise; [1.5e-6, 3e-6])
	{
		auto days = testDays([testRun(900, 1_200, 10), testRun(1_500, 1_800, 10 + rise)],
			[testBucket(900, 1_000)]);
		assert(days.length == 1 && days[0].blocks.length == 1 && !days[0].suspect);
	}
}

unittest // A span begins with its first reading; every other cut holds the last one.
{
	// At the start of the span.
	auto days = testDays([testRun(1_200, 1_200, 10, true), testRun(1_200, 1_200, 12), testRun(1_800, 1_800, 15)],
		[testBucket(1_200, 1)]);
	assert(days[0].blocks == [testBlock(5, 1)] && days[0].origin == UsageOrigin.mixed);

	// In the middle.
	days = testDays([testRun(1_200, 1_200, 10), testRun(1_800, 1_800, 12), testRun(1_800, 1_800, 13),
		testRun(2_400, 2_400, 15)], [testBucket(1_200, 1)]);
	assert(days[0].blocks == [testBlock(5, 1)]);

	// At an internal cut, and at `to`.
	auto runs = [testRun(10_200, 10_200, 10), testRun(10_800, 10_800, 12), testRun(10_800, 10_800, 14),
		testRun(11_400, 11_400, 15)];
	auto buckets = [testBucket(10_200, 1), testBucket(10_800, 2)];
	assert(testDays(runs, buckets)[0].blocks == [testBlock(4, 1), testBlock(1, 2)]);
	days = capacityEvidence("account",
		[CapacityRowInput("five_hour", "5h", Nullable!(string[]).init, runs)],
		buckets, LocalDays([UtcOffset(0, 0)]), 10_800)[0].days;
	assert(days[0].blocks == [testBlock(4, 1)]);
}

unittest // A span without duration has no block and adds no dry points.
{
	auto days = testDays([testRun(100, 100, 10), testRun(100, 100, 12),
		testRun(10_000, 10_000, 12), testRun(10_600, 10_600, 13)], [testBucket(10_000, 1_000)]);
	assert(days.length == 1 && days[0].pieces == 1 && !days[0].suspect);
	assert(days[0].blocks == [testBlock(1, 1_000)]);
}

unittest // An increase read exactly at midnight belongs to the day that ends there.
{
	auto rows = [CapacityRowInput("five_hour", "5h", Nullable!(string[]).init, [
		testRun(100, 100, 10), testRun(1_000, DAY - 600, 13), testRun(DAY, DAY, 16),
		testRun(DAY + 600, DAY + 600, 16),
	])];
	// The increase at 1,000 has tokens; the one read at midnight has none.
	auto buckets = [testBucket(100, 3_000), testBucket(DAY, 1)];
	const utc = LocalDays([UtcOffset(0, 0)]);
	auto days = capacityEvidence("account", rows, buckets, utc, long.max)[0].days;
	assert(days.map!(day => day.suspect).array == [true, false]);
	days = capacityEvidence("account", rows, buckets, utc, DAY)[0].days;
	assert(days.map!(day => day.suspect).array == [true]);
}

unittest // A day is suspect from 2 dry points that are over a quarter of its rise.
{
	auto suspect = suspectDates([
		Increase(0, 100, 100),
		Increase(1, 2, 9.9), Increase(1, 5, 100),
		Increase(2, 2, 9.9), Increase(2, 6, 100),
		Increase(3, 1.9, 0), Increase(3, 1, 100),
		Increase(4, 5, 10),
		Increase(5, 1, 0), Increase(5, 1, 0),
	]);
	assert(suspect.length == 2 && 1 in suspect && 5 in suspect);
}

unittest // A suspect day carries between the account's unscoped rows only.
{
	CapacityRowInput row(string id, long at, string[] models = null)
	{
		return CapacityRowInput(id, id, models ? nullable(models) : Nullable!(string[]).init,
			[testRun(at, at, 10), testRun(at + 1_000, at + 1_000, 13)]);
	}

	bool[] suspect(CapacityRowInput[] rows, RawUsageTokenBucket[] buckets)
	{
		return capacityEvidence("account", rows, buckets, LocalDays([UtcOffset(0, 0)]), long.max)
			.map!(row => row.days[0].suspect).array;
	}

	// Each row has one increase with tokens on another day, which sets its median.
	CapacityRowInput[] rows = [row("five_hour", 0), row("seven_day", 2_000),
		row("model_scoped:Fable", 4_000, ["fable"])];
	foreach (ref input; rows)
		input.runs ~= [testRun(DAY, DAY, 13), testRun(DAY + 1_000, DAY + 1_000, 30)];

	// The first row's rise on day 0 has no tokens; the other rows' rises do.
	assert(suspect(rows, [
		testBucket(2_000, 3_000), testBucket(4_000, 3_000, "claude-fable-5-2"),
		testBucket(DAY, 3_000, "claude-fable-5-2"),
	]) == [true, true, false]);
	// Only the model-specific row's rise has no tokens.
	assert(suspect(rows, [
		testBucket(0, 3_000), testBucket(2_000, 3_000), testBucket(5_000, 3_000, "claude-fable-5-2"),
		testBucket(DAY, 3_000, "claude-fable-5-2"),
	]) == [false, false, true]);
}

unittest
{
	assert(parseUtcOffsets("0:3600,100:-19800") == [UtcOffset(0, 3600), UtcOffset(100, -19800)]);
	foreach (text; ["", "0", "0:0:0", "x:0", "0:x", "0:86400", "0:-86400", "1:0,1:0", "2:0,1:0", "0:0,"])
	{
		import std.exception : assertThrown;

		assertThrown!ConvException(parseUtcOffsets(text), text);
	}
}
