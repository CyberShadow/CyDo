module cydo.workflow.usage.history_test;

version (unittest):

import core.time : seconds;
import std.typecons : Nullable, nullable;

import ae.sys.database : selectValue;

import cydo.domain.storage.persistence : Durability, Persistence;
import cydo.domain.usage.plan_usage : PlanUsageMeasure, PlanUsageReport, PlanUsageRow,
	PlanUsageMeasureKind, PlanUsageStatus;
import cydo.foundation.json : jsonParse;
import cydo.workflow.usage.history : UsageHistory;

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
	struct Vectors
	{
		Vector[] plan_runs;
	}

	auto vectors = jsonParse!Vectors(import("usage-history/vectors.json"));
	assert(vectors.plan_runs.length > 0);
	foreach (vector; vectors.plan_runs)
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
