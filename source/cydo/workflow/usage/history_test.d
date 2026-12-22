module cydo.workflow.usage.history_test;

version (unittest):

import core.time : seconds;
import std.typecons : Nullable, nullable;

import ae.sys.database : selectValue;

import cydo.domain.storage.persistence : Durability, Persistence;
import cydo.domain.usage.capacity_evidence : UtcOffset;
import cydo.domain.usage.plan_usage : PlanUsageMeasure, PlanUsageReport, PlanUsageRow,
	PlanUsageMeasureKind, PlanUsageStatus;
import cydo.foundation.json : SerializedObject, jsonParse;
import cydo.workflow.usage.history : UsageHistory;

private enum usageVectors = import("usage-history/vectors.json");

@("plan history preserves run boundaries across repeated, changed and late observations")
unittest
{
	import cydo.foundation.json : JSONOptional;

	struct Observation
	{
		@JSONOptional string agent;
		long t;
		Nullable!double utilization;
		Nullable!long resets_at;
		Nullable!long period_s;
	}
	struct Run
	{
		long first;
		long last;
		Nullable!double utilization;
		Nullable!long resets_at;
		Nullable!long period_s;
	}
	struct Vector
	{
		string name;
		Observation[] observations;
		Run[] runs;
	}
	auto vectors = jsonParse!(SerializedObject!(immutable char))(usageVectors);
	auto planRuns = vectors["plan_runs"].deserializeTo!(Vector[])();
	assert(planRuns.length > 0);
	foreach (vector; planRuns)
	{
		auto persistence = Persistence(":memory:", Durability.fast);
		long nowUnix;
		auto history = new UsageHistory(&persistence, () => nowUnix);
		string[string] accounts = ["interactive": "claude", "automatic": "claude"];
		foreach (observation; vector.observations)
		{
			nowUnix = observation.t;
			auto row = PlanUsageRow(id: "five_hour", label: "5h",
				measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, observation.utilization),
				resetsAt: observation.resets_at);
			if (!observation.period_s.isNull)
				row.period = observation.period_s.get.seconds;
			history.recordPlanReport(observation.agent.length ? accounts[observation.agent] : "claude",
				PlanUsageReport([row], true));
		}

		auto runs = persistence.listPlanUsageRuns("claude", -1, 20000);
		assert(runs.length == vector.runs.length, vector.name);
		foreach (i, expected; vector.runs)
		{
			auto run = runs[i];
			assert(run.rowId == "five_hour" && run.origin == 0, vector.name);
			assert(Run(run.firstObservedAt, run.lastObservedAt,
				run.utilization, run.resetsAt, run.periodSeconds) == expected, vector.name);
		}
	}
}

@("status-only plan pushes leave history and row metadata empty")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto history = new UsageHistory(&persistence, () => 10L);
	auto row = PlanUsageRow(id: "five_hour", label: "5h", status: nullable(PlanUsageStatus.allowed));
	history.recordPlanReport("claude", PlanUsageReport([row]));

	assert(persistence.listPlanUsageRuns("claude", 0, 100).length == 0);
	assert(persistence.db.stmt!"SELECT count(*) FROM plan_usage_rows".iterate().selectValue!int == 0);
}

@("partial reports seed plan row metadata and complete reports replace it")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto history = new UsageHistory(&persistence, () => 0L);
	auto row = PlanUsageRow(id: "model_scoped:Fable", label: "Fable",
		models: nullable(cast(immutable(string)[]) ["fable"]),
		measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, nullable(40.0)),
		period: nullable(18000.seconds));

	void assertMetadata(string label, string[] models, long period)
	{
		enum query = "SELECT label, models, measure_kind, period_s FROM plan_usage_rows " ~
			"WHERE account = 'claude' AND row_id = 'model_scoped:Fable'";
		size_t count;
		foreach (string actualLabel, string actualModels, string measureKind, long periodSeconds;
			persistence.db.stmt!query.iterate())
		{
			assert(actualLabel == label);
			assert(jsonParse!(string[])(actualModels) == models);
			assert(measureKind == "percent" && periodSeconds == period);
			count++;
		}
		assert(count == 1);
	}

	history.recordPlanReport("claude", PlanUsageReport([row]), 10);
	assertMetadata("Fable", ["fable"], 18000);

	row.label = "Fable week";
	row.models = nullable(cast(immutable(string)[]) ["fable", "sonnet"]);
	row.period = 604800.seconds;
	history.recordPlanReport("claude", PlanUsageReport([row]), 20);
	assertMetadata("Fable", ["fable"], 18000);

	history.recordPlanReport("claude", PlanUsageReport([row], true), 30);
	assertMetadata("Fable week", ["fable", "sonnet"], 604800);
}

@("cumulative usage accounts for each native vector using its latest watermark")
unittest
{
	import cydo.domain.usage.token_usage : TokenCounts, accountCumulative;
	import cydo.foundation.json : JSONOptional;

	static struct NativeCounts
	{
		@JSONOptional long totalTokens;
		long inputTokens;
		long cachedInputTokens;
		long cacheWriteInputTokens;
		long outputTokens;
		long reasoningOutputTokens;

		TokenCounts normalized() const
		{
			return TokenCounts(inputTokens - cachedInputTokens - cacheWriteInputTokens,
				cachedInputTokens, cacheWriteInputTokens, outputTokens, reasoningOutputTokens);
		}
	}
	struct Step
	{
		NativeCounts total, last, expectedRaw;
	}
	struct Vector
	{
		string name;
		Nullable!NativeCounts watermark;
		Step[] steps;
	}
	auto vectors = jsonParse!(SerializedObject!(immutable char))(usageVectors);
	auto cumulative = vectors["accountCumulative"].deserializeTo!(Vector[])();
	assert(cumulative.length > 0);
	foreach (vector; cumulative)
	{
		Nullable!TokenCounts watermark;
		if (!vector.watermark.isNull)
			watermark = vector.watermark.get.normalized();
		foreach (step; vector.steps)
		{
			auto total = step.total.normalized();
			assert(accountCumulative(watermark, total, step.last.normalized())
				== step.expectedRaw.normalized(), vector.name);
			watermark = total;
		}
	}
}

@("token usage adds within a five-minute bucket and ignores cumulative replay")
unittest
{
	import cydo.domain.usage.token_usage : TokenCounts, TokenUsageObservation;

	auto persistence = Persistence(":memory:", Durability.fast);
	long nowUnix = 301;
	auto history = new UsageHistory(&persistence, () => nowUnix);
	enum stream = "codex:thread";
	enum model = "test-model";
	enum first = TokenCounts(4, 2, 1, 9, 3);
	enum total = TokenCounts(11, 5, 2, 20, 7);
	enum next = TokenCounts(12, 7, 5, 24, 8);

	history.recordTokenUsage("codex", TokenUsageObservation.cumulative(stream, model, first, first));
	nowUnix = 599;
	history.recordTokenUsage("codex", TokenUsageObservation.cumulative(stream, model, total, first));
	nowUnix = 600;
	history.recordTokenUsage("codex", TokenUsageObservation.cumulative(stream, model, total, first));
	history.recordTokenUsage("codex", TokenUsageObservation.cumulative(stream, model, next, first));

	long[6][] rows;
	foreach (long bucket, string account, string storedModel, long origin, long input, long read,
		long write, long output, long reasoning; persistence.db.stmt!("SELECT bucket, account, model, origin, " ~
			"input, cache_read, cache_write, output, reasoning FROM token_usage_buckets ORDER BY bucket").iterate())
	{
		assert(account == "codex" && storedModel == model && origin == 0);
		long[6] row = [bucket, input, read, write, output, reasoning];
		rows ~= row;
	}
	assert(rows.length == 2);
	assert(rows[0] == [300L, 11, 5, 2, 20, 7]);
	assert(rows[1] == [600L, 1, 2, 3, 4, 1]);
	assert(persistence.tokenUsageWatermark(stream).get == [12, 7, 5, 24, 8]);
}

@("independent token streams contribute to one account bucket")
unittest
{
	import cydo.domain.usage.token_usage : TokenCounts, TokenUsageObservation;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto history = new UsageHistory(&persistence, () => 301L);
	enum interactive = TokenCounts(4, 2, 1, 9, 3);
	enum automatic = TokenCounts(7, 3, 1, 11, 4);
	history.recordTokenUsage("shared", TokenUsageObservation.cumulative(
		"codex:interactive-thread", "model", interactive, interactive));
	history.recordTokenUsage("shared", TokenUsageObservation.cumulative(
		"codex:automatic-thread", "model", automatic, automatic));

	size_t rows;
	foreach (string account, long bucket, long input, long read, long write, long output, long reasoning;
		persistence.db.stmt!("SELECT account, bucket, input, cache_read, cache_write, output, reasoning "
			~ "FROM token_usage_buckets WHERE model = 'model' AND origin = 0").iterate())
	{
		assert(account == "shared" && bucket == 300);
		assert([input, read, write, output, reasoning] == [11L, 5, 2, 20, 7]);
		rows++;
	}
	assert(rows == 1);
}

@("a failed token bucket write rolls back its watermark")
unittest
{
	import std.exception : assertThrown;
	import cydo.domain.usage.token_usage : TokenCounts, TokenUsageObservation;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto history = new UsageHistory(&persistence, () => 301L);
	enum stream = "codex:thread";
	enum first = TokenCounts(4, 2, 1, 9, 3);
	history.recordTokenUsage("codex", TokenUsageObservation.cumulative(stream, "model", first, first));
	persistence.db.db.exec("CREATE TRIGGER reject_bucket_update BEFORE UPDATE ON token_usage_buckets " ~
		"BEGIN SELECT RAISE(ABORT, 'bucket write failed'); END;");
	enum next = TokenCounts(5, 2, 1, 10, 3);
	assertThrown(history.recordTokenUsage("codex",
		TokenUsageObservation.cumulative(stream, "model", next, first)));
	assert(persistence.tokenUsageWatermark(stream).get == [4, 2, 1, 9, 3]);
	assert(persistence.db.stmt!"SELECT output FROM token_usage_buckets".iterate().selectValue!long == 9);
}

@("token usage binds unset keys as empty SQLite text")
unittest
{
	import cydo.domain.usage.token_usage : TokenCounts, TokenUsageObservation;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto history = new UsageHistory(&persistence, () => 301L);
	enum counts = TokenCounts(1, 0, 0, 2, 0);
	history.recordTokenUsage(null, TokenUsageObservation.cumulative(null, null, counts, counts));
	history.recordTokenUsage("", TokenUsageObservation.cumulative("", "", counts, counts));
	assert(persistence.tokenUsageWatermark(null).get == [1, 0, 0, 2, 0]);
	assert(persistence.db.stmt!("SELECT count(*) FROM token_usage_buckets " ~
		"WHERE account = '' AND model = '' AND output = 2").iterate().selectValue!int == 1);
}

@("Codex cumulative usage above 32 bits reaches the bucket and watermark")
unittest
{
	import cydo.agent.drivers.codex : TestCodexConnection;
	import cydo.agent.drivers.codex.process : makeTestAppServerProcess;
	import cydo.domain.usage.token_usage : TokenUsageObservation;
	import cydo.foundation.testing : drainNextTicks;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto history = new UsageHistory(&persistence, () => 301L);
	auto connection = new TestCodexConnection;
	auto server = makeTestAppServerProcess(connection, tokenUsageSink: (TokenUsageObservation observation) {
		history.recordTokenUsage("codex", observation);
	});

	connection.receiveNotification(`{"method":"thread/tokenUsage/updated","params":{"threadId":"long-thread",`
		~ `"turnId":"turn","tokenUsage":{"total":{"totalTokens":15,"inputTokens":12,"cachedInputTokens":9,"outputTokens":3},`
		~ `"last":{"totalTokens":15,"inputTokens":12,"cachedInputTokens":9,"outputTokens":3}}}}`);
	connection.receiveNotification(`{"method":"thread/tokenUsage/updated","params":{"threadId":"long-thread",`
		~ `"turnId":"turn","tokenUsage":{"total":{"totalTokens":2147483672,"inputTokens":2147483667,`
		~ `"cachedInputTokens":2147483659,"cacheWriteInputTokens":2,"outputTokens":5,"reasoningOutputTokens":1},`
		~ `"last":{"totalTokens":15,"inputTokens":13,"cachedInputTokens":8,"cacheWriteInputTokens":2,`
		~ `"outputTokens":2,"reasoningOutputTokens":1}}}}`);
	drainNextTicks();

	assert(persistence.tokenUsageWatermark("codex:long-thread").get == [6L, 2147483659L, 2, 5, 1]);
	auto buckets = persistence.db.stmt!("SELECT input, cache_read, cache_write, output, reasoning " ~
		"FROM token_usage_buckets WHERE account = 'codex' AND bucket = 300 AND origin = 0");
	size_t rows;
	foreach (long input, long cacheRead, long cacheWrite, long output, long reasoning; buckets.iterate())
	{
		assert(input == 6 && cacheRead == 2147483659L && cacheWrite == 2 && output == 5 && reasoning == 1);
		rows++;
	}
	assert(rows == 1);
}

@("usage query preserves pace and exposes connected context across range cuts")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto history = new UsageHistory(&persistence, () => 0L);
	auto row = PlanUsageRow(id: "five_hour", label: "5h",
		measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, nullable(30.0)),
		period: nullable(18_000.seconds), resetsAt: nullable(18_000L));
	history.recordPlanReport("claude", PlanUsageReport([row], true), 2_900);
	history.recordPlanReport("claude", PlanUsageReport([row], true), 3_000);
	row.measure.utilization = nullable(50.0);
	history.recordPlanReport("claude", PlanUsageReport([row], true), 3_900);
	history.recordPlanReport("claude", PlanUsageReport([row], true), 4_000);

	foreach (bounds; [[3_000L, 4_000], [3_600L, 4_000], [3_000L, 3_800], [3_300L, 3_800]])
	{
		const response = history.query("claude", bounds[0], bounds[1]);
		assert(response.rows.length == 1);
		const historyRow = response.rows[0];
		assert(historyRow.runs.length == 2 && historyRow.runs[1].connectedToPrevious);
		assert(historyRow.runs[0].first == (bounds[0] > 3_000 ? 2_900 : 3_000));
		assert(historyRow.runs[1].first == 3_900 && historyRow.runs[1].last == 4_000);
		bool found;
		foreach (point; historyRow.pace)
		{
			if (point.t == 3_600)
			{
				assert(point.value.get == 150);
				found = true;
			}
		}
		assert(found);
	}
}

@("usage query keeps plan metadata in ranges without runs or connected holds")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto history = new UsageHistory(&persistence, () => 0L);
	auto row = PlanUsageRow(id: "five_hour", label: "5h",
		models: nullable(cast(immutable(string)[]) ["fable"]),
		measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, nullable(30.0)),
		period: nullable(18_000.seconds), resetsAt: nullable(18_000L));
	history.recordPlanReport("claude", PlanUsageReport([row], true), 1_000);
	history.recordPlanReport("claude", PlanUsageReport([row], true), 6_000);

	foreach (bounds; [[1_200L, 3_000], [5_700L, 6_000], [6_001L, 7_000]])
	{
		const response = history.query("claude", bounds[0], bounds[1]);
		assert(response.rows.length == 1);
		const historyRow = response.rows[0];
		assert(historyRow.id == "five_hour" && historyRow.label == "5h");
		assert(historyRow.models.get == ["fable"] && historyRow.periodSeconds.get == 18_000);
		assert(historyRow.runs.length == 0 && historyRow.pace.length == 0);
	}
	assert(history.query("unknown", 1_200, 3_000).rows.length == 0);
}

@("pace uses each held run's stored period even when the row's period changes")
unittest
{
	import core.time : hours, days;
	import std.math : isClose;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto history = new UsageHistory(&persistence, () => 0L);
	auto row = PlanUsageRow(id: "codex:primary", label: "Primary",
		measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, nullable(40.0)),
		period: nullable(5.hours), resetsAt: nullable(18_000L));
	history.recordPlanReport("codex", PlanUsageReport([row], true), 9_000);
	row.period = nullable(7.days);
	row.resetsAt = nullable(9_900L + 302_400);
	history.recordPlanReport("codex", PlanUsageReport([row], true), 9_900);

	auto series = history.query("codex", 9_000, 10_200).rows[0];
	assert(series.periodSeconds.get == 604_800);
	assert(series.runs[1].connectedToPrevious);
	assert(series.pace[0].t == 9_000 && series.pace[0].value.get == 80);
	assert(series.pace[$ - 1].t == 9_900 && series.pace[$ - 1].value.get == 80);

	series = history.query("codex", 9_300, 9_900).rows[0];
	assert(series.pace[0].t == 9_300);
	assert(isClose(series.pace[0].value.get, 40.0 * 18_000 / 9_300));

	row.period.nullify();
	history.recordPlanReport("codex", PlanUsageReport([row], true), 10_200);
	series = history.query("codex", 9_900, 10_500).rows[0];
	assert(series.pace[0].value.get == 80);
	assert(series.pace[$ - 1].t == 10_200 && series.pace[$ - 1].value.isNull);
}

@("capacity evidence ends at the last closed block and lists the provider's other rows")
unittest
{
	import std.algorithm : map;
	import std.array : array;

	auto persistence = Persistence(":memory:", Durability.fast);
	long nowUnix;
	auto history = new UsageHistory(&persistence, () => nowUnix);

	void report(string account, string id, long at, double used, string[] models = null)
	{
		auto row = PlanUsageRow(id: id, label: id,
			measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, nullable(used)),
			resetsAt: nullable(100_000L));
		if (models)
			row.models = nullable(cast(immutable(string)[]) models);
		history.recordPlanReport(account, PlanUsageReport([row]), at);
	}

	void tokens(string account, long bucket)
	{
		persistence.addLiveTokenUsage(account, "claude-opus-5-5", bucket, 100, 0, 0, 0, 0);
	}

	// The block from 10800 is still open.
	report("first", "five_hour", 9_000, 10);
	report("first", "five_hour", 10_000, 12);
	report("first", "five_hour", 11_000, 20);
	report("first", "model_scoped:Fable", 9_000, 1, ["fable"]);
	report("second", "seven_day", 9_000, 30);
	report("second", "seven_day", 10_000, 31);
	report("third", "codex:primary", 9_000, 1);
	tokens("first", 8_400);
	tokens("first", 10_200);
	tokens("second", 8_400);

	const utc = [UtcOffset(0, 0)];
	nowUnix = 12_000;
	auto response = history.capacity("first", "five_hour", utc).get;
	assert(response.to == 10_800 && response.next == 21_600);
	assert(response.row.account == "first" && response.row.id == "five_hour");
	assert(response.row.days.length == 1);
	assert(response.row.days[0].blocks.length == 1 && response.row.days[0].blocks[0].rise == 2);
	// The later bucket counts exactly at `to`, so it belongs to the next block.
	assert(response.row.days[0].blocks[0].tokens[0].input == 100);
	assert(response.siblings.map!(row => row.account ~ "/" ~ row.id).array
		== ["first/model_scoped:Fable", "second/seven_day"]);
	assert(!response.siblings[0].days.length);
	assert(response.siblings[1].days[0].blocks[0].rise == 1);

	assert(history.capacity("first", "seven_day", utc).isNull);
	assert(history.capacity("unknown", "five_hour", utc).isNull);
}

@("a closed capacity block is the same whether it ends at `to` or at an internal cut")
unittest
{
	import cydo.protocol : UsageCapacityBlock, UsageCapacityDay, UsageCapacityTokens;

	struct Reading { long at; double used; }
	struct Tokens { long at; long input; }

	// The days of the same stored rows, asked for at each of the two times.
	UsageCapacityDay[][2] evidence(Reading[] readings, Tokens[] tokens, long[2] clocks)
	{
		auto persistence = Persistence(":memory:", Durability.fast);
		long nowUnix;
		auto history = new UsageHistory(&persistence, () => nowUnix);
		foreach (reading; readings)
			history.recordPlanReport("first", PlanUsageReport([PlanUsageRow(id: "five_hour", label: "5h",
				measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, nullable(reading.used)),
				resetsAt: nullable(1_000_000L))]), reading.at);
		// A bucket counts 600 seconds after its start.
		foreach (sample; tokens)
			persistence.addLiveTokenUsage("first", "claude-opus-5-5", sample.at - 600,
				sample.input, 0, 0, 0, 0);

		UsageCapacityDay[][2] days;
		foreach (i, clock; clocks)
		{
			nowUnix = clock;
			days[i] = history.capacity("first", "five_hour", [UtcOffset(0, 0)]).get.row.days;
		}
		return days;
	}

	auto block(double rise, long input)
	{
		return UsageCapacityBlock(rise, [UsageCapacityTokens("opus", input)]);
	}

	// An internal cut of the later request, once inside a day and once at midnight.
	foreach (cut; [10_800L, 86_400L])
	{
		const long[2] clocks = [cut + 1_200, cut + 12_000];
		auto tokens = [Tokens(cut - 1_800, 100), Tokens(cut - 300, 50), Tokens(cut, 7)];
		auto start = [Reading(cut - 1_800, 10), Reading(cut - 600, 12)];

		// A reading exactly at the cut belongs to the block that ends there.
		auto days = evidence(start ~ [Reading(cut, 15), Reading(cut + 600, 25)], tokens, clocks);
		assert(days[0].length == 1 && days[0][0].blocks == [block(5, 150)]);
		assert(days[1][0].blocks[0] == block(5, 150));

		// A later connected reading continues the span up to the cut without adding its value.
		days = evidence(start ~ [Reading(cut + 600, 15)], tokens, clocks);
		assert(days[0].length == 1 && days[0][0].blocks == [block(2, 150)]);
		assert(days[1][0].blocks[0] == block(2, 150));

		// A reading more than an hour after the previous one does not.
		days = evidence(start ~ [Reading(cut + 3_400, 15)], tokens, clocks);
		assert(days[0].length == 1 && days[0][0].blocks == [block(2, 100)]);
		assert(days[1][0].blocks[0] == block(2, 100));

		// An episode's first matching tokens can arrive after `to`; only then does it appear.
		days = evidence(start ~ [Reading(cut + 600, 15)], [Tokens(cut + 300, 100)], clocks);
		assert(!days[0].length);
		assert(days[1][0].blocks[0] == UsageCapacityBlock(2, null));
	}
}

@("a suspect capacity day does not carry to another account")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	long nowUnix = 20_000;
	auto history = new UsageHistory(&persistence, () => nowUnix);
	foreach (account; ["first", "second"])
		foreach (i, used; [10.0, 13.0, 16.0])
			history.recordPlanReport(account, PlanUsageReport([PlanUsageRow(id: "five_hour", label: "5h",
				measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, nullable(used)),
				resetsAt: nullable(100_000L))]), 1_000 * (i + 1));
	// Only the second account has tokens for the first of its two increases.
	persistence.addLiveTokenUsage("first", "claude-opus-5-5", 1_800, 100, 0, 0, 0, 0);
	persistence.addLiveTokenUsage("second", "claude-opus-5-5", 900, 100, 0, 0, 0, 0);
	persistence.addLiveTokenUsage("second", "claude-opus-5-5", 1_800, 100, 0, 0, 0, 0);

	foreach (account, other; ["first": "second", "second": "first"])
	{
		auto response = history.capacity(account, "five_hour", [UtcOffset(0, 0)]).get;
		assert(response.row.days[0].suspect == (account == "first"));
		assert(response.siblings.length == 1 && response.siblings[0].account == other);
		assert(response.siblings[0].days[0].suspect == (other == "first"));
	}
}

@("capacity evidence includes history older than 90 days")
unittest
{
	import cydo.protocol : UsageCapacityBlock, UsageCapacityTokens;

	enum day = 86_400L;
	auto persistence = Persistence(":memory:", Durability.fast);
	long nowUnix = 200 * day;
	auto history = new UsageHistory(&persistence, () => nowUnix);
	foreach (i, used; [10.0, 15.0])
		history.recordPlanReport("first", PlanUsageReport([PlanUsageRow(id: "five_hour", label: "5h",
			measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, nullable(used)),
			resetsAt: nullable(10 * day + 18_000))]), 10 * day + 1_000 * (i + 1));
	persistence.addLiveTokenUsage("first", "claude-opus-5-5", 10 * day + 900, 100, 0, 0, 0, 0);

	const days = history.capacity("first", "five_hour", [UtcOffset(0, 0)]).get.row.days;
	assert(days.length == 1 && days[0].start == 10 * day);
	assert(days[0].blocks == [UsageCapacityBlock(5, [UsageCapacityTokens("opus", 100)])]);
}
