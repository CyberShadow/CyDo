module cydo.workflow.usage.history;

import std.algorithm : any, map, min;
import std.array : array;
import std.conv : to;
import std.traits : EnumMembers;
import std.math : abs;
import std.typecons : Nullable, nullable;

import cydo.domain.storage.persistence : Persistence;
import cydo.domain.usage.capacity_evidence :
	CapacityRowInput, LocalDays, TOKEN_LAG, UtcOffset, capacityEvidence, closedBlock;
import cydo.domain.usage.history_derivation :
	HistoryRun, RUN_GAP, clipReturnedRuns, connectUsageRuns, derivePace, mergeUsageRuns, resetTolerance, usageEpisodes, usageHistoryStep;
import cydo.domain.usage.model_keys : usageRowDriver;
import cydo.domain.usage.plan_usage : PlanUsageReport;
import cydo.domain.usage.token_usage : TokenCounts, TokenUsageObservation, accountCumulative;
import cydo.foundation.json : jsonParse, toJson;
import cydo.protocol :
	UsageCapacityResponse, UsageHistoryResponse, UsageHistoryRow, UsageHistoryRun, UsageTokenKind, UsageTokenSeries;

struct UsageHistoryQueries
{
	UsageHistoryResponse delegate(string account, long from, long to) history;
	Nullable!UsageCapacityResponse delegate(string account, string rowId, const UtcOffset[] utcOffsets) capacity;
}

final class UsageHistory
{
	private enum RESET_JITTER = 120;

	private Persistence* persistence_;
	private long delegate() nowUnix_;

	this(Persistence* persistence, long delegate() nowUnix)
	{
		persistence_ = persistence;
		nowUnix_ = nowUnix;
	}

	UsageHistoryResponse query(string account, long from, long to)
	{
		const step = usageHistoryStep(to - from);
		auto result = UsageHistoryResponse(persistence_.usageHistoryAccounts(), account, from, to, step);

		HistoryRun[][string] episodeRunsByRow;
		foreach (ref run; persistence_.listPlanUsageEpisodeRuns(account, from - resetTolerance, to))
			episodeRunsByRow[run.rowId] ~= HistoryRun(UsageHistoryRun(run.firstObservedAt,
				run.lastObservedAt, run.utilization, run.resetsAt), run.periodSeconds, Nullable!long.init, run.id);
		long[long] earlyStarts;
		foreach (ref episodeRuns; episodeRunsByRow)
			foreach (episode; usageEpisodes(episodeRuns))
				foreach (ref run; episode)
					if (!run.earlyStart.isNull)
						earlyStarts[run.id] = run.earlyStart.get;

		HistoryRun[][string] runsByRow;
		foreach (ref run; persistence_.listPlanUsageRuns(account, from, to, true))
		{
			auto earlyStart = run.id in earlyStarts;
			runsByRow[run.rowId] ~= HistoryRun(UsageHistoryRun(run.firstObservedAt, run.lastObservedAt,
				run.utilization, run.resetsAt), run.periodSeconds,
				earlyStart ? nullable(*earlyStart) : Nullable!long.init);
		}
		foreach (ref metadata; persistence_.listPlanUsageRows(account))
		{
			auto runsWithNeighbours = runsByRow.get(metadata.id, null);
			connectUsageRuns(runsWithNeighbours);
			auto runs = clipReturnedRuns(runsWithNeighbours, from, to);
			auto pace = runs.length ? derivePace(runsWithNeighbours, from, to, step) : null;
			auto models = metadata.models.isNull ? Nullable!(string[]).init
				: nullable(jsonParse!(string[])(metadata.models.get));
			result.rows ~= UsageHistoryRow(metadata.id, metadata.label, models, metadata.periodSeconds,
				mergeUsageRuns(runs, from, to, step).map!(run => run.wire).array, pace);
		}

		alias kinds = EnumMembers!UsageTokenKind;
		const bucketCount = cast(size_t) ((to - from - 1) / step + 1);
		UsageTokenSeries[] modelSeries;
		foreach (ref bucket; persistence_.listUsageTokenBuckets(account, from, to, step))
		{
			if (!modelSeries.length || modelSeries[0].model != bucket.model)
			{
				const start = result.tokens.length;
				foreach (kind; kinds)
					result.tokens ~= UsageTokenSeries(bucket.model, kind, new long[bucketCount]);
				modelSeries = result.tokens[start .. $];
			}
			foreach (i, ref series; modelSeries)
				series.values[bucket.index] = bucket.counts[i];
		}
		return result;
	}

	/// Null when the account has no such plan row.
	Nullable!UsageCapacityResponse capacity(string account, string rowId, const UtcOffset[] utcOffsets)
	{
		CapacityRowInput[][string] rowsByAccount;
		string[] accounts;
		bool known;
		foreach (ref stored; persistence_.listAllPlanUsageRows())
		{
			if (stored.account !in rowsByAccount)
				accounts ~= stored.account;
			auto models = stored.row.models.isNull ? Nullable!(string[]).init
				: nullable(jsonParse!(string[])(stored.row.models.get));
			rowsByAccount[stored.account] ~= CapacityRowInput(stored.row.id, stored.row.label, models);
			known |= stored.account == account && stored.row.id == rowId;
		}
		if (!known)
			return Nullable!UsageCapacityResponse.init;

		const provider = usageRowDriver(rowId);
		const days = LocalDays(utcOffsets);
		const block = closedBlock(days, nowUnix_());
		auto result = UsageCapacityResponse(block.to, block.next);
		foreach (name; accounts)
		{
			// Rows of other providers are still needed: they share suspect days.
			auto rows = rowsByAccount[name];
			if (!rows.any!(row => usageRowDriver(row.id) == provider))
				continue;

			long first = block.to;
			HistoryRun[][string] runsByRow;
			foreach (ref run; persistence_.listPlanUsageEpisodeRuns(name, long.min, long.max))
			{
				first = min(first, run.firstObservedAt);
				runsByRow[run.rowId] ~= HistoryRun(UsageHistoryRun(run.firstObservedAt,
					run.lastObservedAt, run.utilization, run.resetsAt),
					run.periodSeconds, Nullable!long.init, run.id, run.origin != 0);
			}
			foreach (ref row; rows)
				row.runs = runsByRow.get(row.id, null);

			const buckets = persistence_.listRawUsageTokenBuckets(name, first - 150 - TOKEN_LAG, block.to);
			foreach (row; capacityEvidence(name, rows, buckets, days, block.to))
			{
				if (usageRowDriver(row.id) != provider)
					continue;
				if (name == account && row.id == rowId)
					result.row = row;
				else
					result.siblings ~= row;
			}
		}
		return nullable(result);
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
