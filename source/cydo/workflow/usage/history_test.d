module cydo.workflow.usage.history_test;

version (unittest):

import core.time : seconds;
import std.typecons : Nullable, nullable;

import ae.sys.database : selectValue;

import cydo.domain.storage.persistence : Durability, Persistence;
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
