module cydo.workflow.usage.history;

import std.conv : to;
import std.math : abs;
import std.typecons : Nullable, nullable;

import cydo.domain.storage.persistence : Persistence;
import cydo.domain.usage.plan_usage : PlanUsageReport;
import cydo.domain.usage.token_usage : TokenCounts, TokenUsageObservation, accountCumulative;
import cydo.foundation.json : toJson;

final class UsageHistory
{
	private enum RUN_GAP = 3600;
	private enum RESET_JITTER = 120;

	private Persistence* persistence_;
	private long delegate() nowUnix_;

	this(Persistence* persistence, long delegate() nowUnix)
	{
		persistence_ = persistence;
		nowUnix_ = nowUnix;
	}

	void recordTokenUsage(string account, TokenUsageObservation observation)
	{
		const now = nowUnix_();
		const bucket = now - (now % 300 + 300) % 300;
		persistence_.transaction({
			auto counts = observation.counts;
			if (observation.kind == TokenUsageObservation.Kind.cumulative)
			{
				auto stored = persistence_.tokenUsageWatermark(observation.stream);
				Nullable!TokenCounts watermark;
				if (!stored.isNull)
				{
					const values = stored.get;
					watermark = TokenCounts(values[0], values[1], values[2], values[3], values[4]);
				}
				counts = accountCumulative(watermark, observation.total, observation.last);
				persistence_.setTokenUsageWatermark(observation.stream, observation.total.tupleof);
			}
			if (counts != TokenCounts.init)
				persistence_.addLiveTokenUsage(account, observation.model, bucket, counts.tupleof);
		});
	}

	void recordPlanReport(string account, PlanUsageReport report)
	{
		recordPlanReport(account, report, nowUnix_());
	}

	void recordPlanReport(string account, PlanUsageReport report, long observedAt)
	{
		if (report.rows.length == 0)
			return;

		persistence_.transaction({
			foreach (ref row; report.rows)
			{
				const hasMeasurement = !row.measure.utilization.isNull || !row.resetsAt.isNull;
				if (!hasMeasurement && !report.complete)
					continue;

				const latest = persistence_.latestLivePlanUsageRun(account, row.id);
				if (!latest.isNull && observedAt < latest.get.lastObservedAt)
					continue;

				auto periodSeconds = row.period.isNull ? Nullable!long.init
					: nullable(row.period.get.total!"seconds");
				auto models = row.models.isNull ? Nullable!string.init : nullable(toJson(row.models.get));
				persistence_.upsertPlanUsageRow(account, row.id, row.label, models,
					row.measure.kind.to!string, periodSeconds, report.complete);
				if (!hasMeasurement)
					continue;

				if (!latest.isNull && latest.get.utilization == row.measure.utilization
					&& latest.get.periodSeconds == periodSeconds
					&& (latest.get.resetsAt == row.resetsAt
						|| (!latest.get.resetsAt.isNull && !row.resetsAt.isNull
							&& abs(latest.get.resetsAt.get - row.resetsAt.get) <= RESET_JITTER))
					&& observedAt - latest.get.lastObservedAt <= RUN_GAP)
					persistence_.extendPlanUsageRun(latest.get.id, observedAt);
				else
					persistence_.insertLivePlanUsageRun(account, row.id, observedAt, row.measure.utilization,
						row.resetsAt, periodSeconds);
			}
		});
	}
}
