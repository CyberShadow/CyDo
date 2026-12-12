module cydo.domain.usage.codex_usage;

import core.time : Duration, minutes;
import std.algorithm : sort;
import std.conv : to;
import std.exception : enforce;
import std.typecons : Nullable;

import cydo.foundation.json : JSONPartial, JSONRequired;

import cydo.domain.usage.plan_usage;

@JSONPartial
struct CodexRateLimitWindow
{
	@JSONRequired int usedPercent;
	@JSONRequired Nullable!long windowDurationMins;
	@JSONRequired Nullable!long resetsAt;
}

@JSONPartial
struct CodexRateLimitSnapshot
{
	@JSONRequired Nullable!string limitId, limitName, normalModelSlug;
	@JSONRequired Nullable!CodexRateLimitWindow primary, secondary;
}

@JSONPartial
struct CodexAccountRateLimits
{
	@JSONRequired Nullable!(CodexRateLimitSnapshot[string]) rateLimitsByLimitId;
}

enum CodexAccountType { apiKey, chatgpt, amazonBedrock, gcp }

@JSONPartial
struct CodexAccount
{
	@JSONRequired CodexAccountType type;
}

@JSONPartial
struct CodexAccountRead
{
	@JSONRequired Nullable!CodexAccount account;
}

bool usesPlanUsage(CodexAccountRead result)
{
	return !result.account.isNull && result.account.get.type == CodexAccountType.chatgpt;
}

private string periodLabel(long duration)
{
	if (duration == 10080)
		return "Week";
	if (duration % 1440 == 0)
		return (duration / 1440).to!string ~ "d";
	if (duration % 60 == 0)
		return (duration / 60).to!string ~ "h";
	return duration.to!string ~ "m";
}

private enum maxDurationMins = Duration.max.total!"minutes";
// The sidebar formats Unix seconds through JavaScript Date's millisecond range.
private enum maxResetSeconds = 8_640_000_000_000L;

private PlanUsageRow[] rowsForSnapshot(CodexRateLimitSnapshot snapshot)
{
	enforce(!snapshot.limitId.isNull, "Codex rate limit is missing limitId");
	auto id = snapshot.limitId.get;
	auto prefix = id == "codex" ? "" : snapshot.limitName.get(id) ~ " ";

	PlanUsageRow[] rows;
	void append(Nullable!CodexRateLimitWindow slot, string name, string label)
	{
		if (slot.isNull)
			return;
		auto window = slot.get;
		PlanUsageRow row;
		row.id = id ~ ":" ~ name;
		if (!window.windowDurationMins.isNull)
		{
			auto duration = window.windowDurationMins.get;
			enforce(duration > 0, "Nonpositive Codex rate limit duration");
			enforce(duration <= maxDurationMins, "Unrepresentable Codex rate limit duration");
			row.period = Nullable!Duration(duration.minutes);
			label = periodLabel(duration);
		}
		row.label = prefix ~ label;
		if (!snapshot.normalModelSlug.isNull)
			row.models = Nullable!(immutable(string)[])([snapshot.normalModelSlug.get].idup);
		row.measure = PlanUsageMeasure(PlanUsageMeasureKind.percent,
			Nullable!double(window.usedPercent));
		if (!window.resetsAt.isNull)
		{
			const reset = window.resetsAt.get;
			enforce(reset >= -maxResetSeconds && reset <= maxResetSeconds,
				"Unrepresentable Codex rate limit reset time");
			row.resetsAt = window.resetsAt;
		}
		rows ~= row;
	}
	append(snapshot.primary, "primary", "Primary");
	append(snapshot.secondary, "secondary", "Secondary");
	// Keep primary ahead of secondary when the periods are equal.
	if (rows.length == 2 && !rows[1].period.isNull
		&& (rows[0].period.isNull || rows[1].period.get < rows[0].period.get))
	{
		import std.algorithm : swap;
		swap(rows[0], rows[1]);
	}
	return rows;
}

PlanUsageReport toPlanUsageReport(CodexAccountRateLimits result)
{
	enforce(!result.rateLimitsByLimitId.isNull, "Codex usage response is missing rateLimitsByLimitId");
	auto families = result.rateLimitsByLimitId.get;
	auto report = PlanUsageReport(complete: true);
	foreach (id; families.keys.sort!((a, b) => b != "codex" && (a == "codex" || a < b)))
	{
		auto snapshot = families[id];
		enforce(!snapshot.limitId.isNull && snapshot.limitId.get == id,
			"Codex rate limit key differs from limitId: " ~ id);
		report.rows ~= rowsForSnapshot(snapshot);
	}
	validate(report);
	return report;
}

PlanUsageReport codexPushReport(CodexRateLimitSnapshot snapshot)
{
	auto report = PlanUsageReport(rowsForSnapshot(snapshot));
	validate(report);
	return report;
}

version (unittest)
{
	// Results and push snapshots captured from the pinned Codex app-server.
	import cydo.foundation.json : jsonParse;

	enum proPoll = `{"ordinaryUsageAllowed":true,"rateLimits":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":70,"windowDurationMins":10080,"resetsAt":1797170656},"secondary":null,"credits":{"hasCredits":true,"unlimited":false,"balance":"58584.5537830000"},"individualLimit":null,"spendControlReached":false,"planType":"pro","rateLimitReachedType":null},"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":70,"windowDurationMins":10080,"resetsAt":1797170656},"secondary":null,"credits":{"hasCredits":true,"unlimited":false,"balance":"58584.5537830000"},"individualLimit":null,"spendControlReached":false,"planType":"pro","rateLimitReachedType":null}},"rateLimitResetCredits":{"availableCount":1,"credits":null},"accountId":"[redacted]","rateLimitUpsell":null}`;
	enum proPush = `{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":70,"windowDurationMins":10080,"resetsAt":1797170656},"secondary":null,"credits":{"hasCredits":true,"unlimited":false,"balance":"58584.5537830000"},"individualLimit":null,"spendControlReached":null,"planType":"pro","rateLimitReachedType":null}`;
	enum mockPoll = `{"ordinaryUsageAllowed":null,"rateLimits":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":42,"windowDurationMins":300,"resetsAt":1800000000},"secondary":{"usedPercent":7,"windowDurationMins":10080,"resetsAt":1800000000},"credits":null,"individualLimit":null,"spendControlReached":null,"planType":"plus","rateLimitReachedType":null},"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":42,"windowDurationMins":300,"resetsAt":1800000000},"secondary":{"usedPercent":7,"windowDurationMins":10080,"resetsAt":1800000000},"credits":null,"individualLimit":null,"spendControlReached":null,"planType":"plus","rateLimitReachedType":null},"bengalfox":{"limitId":"bengalfox","limitName":"Spark","normalModelSlug":null,"primary":{"usedPercent":13,"windowDurationMins":300,"resetsAt":1800000000},"secondary":null,"credits":null,"individualLimit":null,"spendControlReached":null,"planType":"plus","rateLimitReachedType":null}},"rateLimitResetCredits":null,"accountId":null,"rateLimitUpsell":null}`;
	enum emptyPoll = `{"ordinaryUsageAllowed":null,"rateLimits":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":null,"secondary":null,"credits":null,"individualLimit":null,"spendControlReached":null,"planType":"plus","rateLimitReachedType":null},"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":null,"secondary":null,"credits":null,"individualLimit":null,"spendControlReached":null,"planType":"plus","rateLimitReachedType":null}},"rateLimitResetCredits":null,"accountId":null,"rateLimitUpsell":null}`;
	enum emptyPush = `{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":null,"secondary":null,"credits":null,"individualLimit":null,"spendControlReached":null,"planType":null,"rateLimitReachedType":null}`;
}

unittest // A real Pro account reports the same weekly row via poll and push.
{
	auto poll = toPlanUsageReport(jsonParse!CodexAccountRateLimits(proPoll));
	assert(poll.complete && poll.rows.length == 1);
	auto row = poll.rows[0];
	assert(row.id == "codex:primary");
	assert(row.label == "Week" && row.period.get == 10080.minutes);
	assert(row.measure.kind == PlanUsageMeasureKind.percent && row.measure.utilization.get == 70);
	assert(row.resetsAt.get == 1797170656 && row.models.isNull);

	auto push = codexPushReport(jsonParse!CodexRateLimitSnapshot(proPush));
	assert(!push.complete && push.rows.length == 1);
	assert(push.rows[0].id == row.id && push.rows[0].measure.utilization.get == 70);
}

unittest // A complete poll orders the account windows before additional families.
{
	import std.algorithm : map;
	import std.array : array;

	auto report = toPlanUsageReport(jsonParse!CodexAccountRateLimits(mockPoll));
	assert(report.complete);
	assert(report.rows.map!(row => row.id).array ==
		["codex:primary", "codex:secondary", "bengalfox:primary"]);
	assert(report.rows.map!(row => row.label).array == ["5h", "Week", "Spark 5h"]);
	assert(report.rows.map!(row => row.measure.utilization.get).array == [42.0, 7.0, 13.0]);
}

unittest // Empty polls can remove rows and empty pushes leave them alone.
{
	auto poll = toPlanUsageReport(jsonParse!CodexAccountRateLimits(emptyPoll));
	auto push = codexPushReport(jsonParse!CodexRateLimitSnapshot(emptyPush));
	assert(poll.complete && poll.rows.length == 0);
	assert(!push.complete && push.rows.length == 0);
}

unittest // A model-scoped family's slug and duration determine row metadata.
{
	auto report = toPlanUsageReport(jsonParse!CodexAccountRateLimits(
		`{"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"normalModelSlug":"gpt-5.3-codex-spark","primary":{"usedPercent":10,"windowDurationMins":1440,"resetsAt":null},"secondary":null}}}`));
	assert(report.rows.length == 1);
	auto row = report.rows[0];
	assert(row.models.get == ["gpt-5.3-codex-spark"]);
	assert(row.label == "1d" && row.period.get == 1440.minutes);

	auto unknown = codexPushReport(jsonParse!CodexRateLimitSnapshot(
		`{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":10,"windowDurationMins":null,"resetsAt":null},"secondary":null}`));
	assert(unknown.rows.length == 1);
	assert(unknown.rows[0].label == "Primary" && unknown.rows[0].period.isNull);
}

unittest // An additional-family push carries only that family's row.
{
	auto report = codexPushReport(jsonParse!CodexRateLimitSnapshot(
		`{"limitId":"codex_spark","limitName":"Spark","normalModelSlug":null,"primary":{"usedPercent":13,"windowDurationMins":300,"resetsAt":2000000000},"secondary":null}`));
	assert(!report.complete && report.rows.length == 1);
	assert(report.rows[0].id == "codex_spark:primary" && report.rows[0].label == "Spark 5h");
}

unittest // Malformed poll data cannot produce a complete report.
{
	import std.exception : assertThrown;

	foreach (payload; [
		`{}`,
		`{"rateLimitsByLimitId":null}`,
		`{"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"primary":null,"secondary":null}}}`,
		`{"rateLimitsByLimitId":{"codex":{"limitId":"other","limitName":null,"normalModelSlug":null,"primary":null,"secondary":null}}}`,
		`{"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":42,"windowDurationMins":0,"resetsAt":null},"secondary":null}}}`,
		`{"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":101,"windowDurationMins":300,"resetsAt":null},"secondary":null}}}`,
	])
		assertThrown!Exception(toPlanUsageReport(jsonParse!CodexAccountRateLimits(payload)));
}

unittest // Only a ChatGPT account can read plan usage.
{
	import std.exception : assertThrown;

	assert(usesPlanUsage(jsonParse!CodexAccountRead(`{"account":{"type":"chatgpt"}}`)));
	assert(!usesPlanUsage(jsonParse!CodexAccountRead(`{"account":null}`)));
	assert(!usesPlanUsage(jsonParse!CodexAccountRead(`{"account":{"type":"apiKey"}}`)));
	assertThrown!Exception(jsonParse!CodexAccountRead(`{"account":{"type":"unknown"}}`));
	assertThrown!Exception(jsonParse!CodexAccountRead(`{}`));
	assertThrown!Exception(jsonParse!CodexAccountRead(`{"account":{}}`));
}


unittest // Only durations and reset timestamps representable by their consumers are accepted.
{
	import std.exception : assertThrown;

	CodexRateLimitSnapshot snapshot;
	snapshot.limitId = "codex";
	CodexRateLimitWindow window;
	window.usedPercent = 1;
	window.windowDurationMins = maxDurationMins;
	foreach (reset; [-maxResetSeconds, maxResetSeconds])
	{
		window.resetsAt = reset;
		snapshot.primary = window;
		auto report = codexPushReport(snapshot);
		assert(report.rows[0].period.get.total!"minutes" == maxDurationMins);
		assert(report.rows[0].resetsAt.get == reset);
	}

	foreach (reset; [-maxResetSeconds - 1, maxResetSeconds + 1])
	{
		window.resetsAt = reset;
		snapshot.primary = window;
		assertThrown!Exception(codexPushReport(snapshot));
	}

	window.resetsAt = Nullable!long.init;
	foreach (duration; [maxDurationMins + 1, 30_744_573_457L])
	{
		window.windowDurationMins = duration;
		snapshot.primary = window;
		assertThrown!Exception(codexPushReport(snapshot));
	}
}
