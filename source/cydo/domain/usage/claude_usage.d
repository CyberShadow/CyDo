module cydo.domain.usage.claude_usage;

import core.time : days, hours;
import std.algorithm : all, clamp;
import std.ascii : isAlpha;
import std.datetime.systime : SysTime;
import std.datetime.timezone : UTC;
import std.math : isFinite, isNaN;
import std.exception : enforce;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : endsWith, indexOf, split, startsWith, toLower;
import std.typecons : Nullable;

import ae.utils.json : JSONOptional, JSONPartial, jsonParse;
import cydo.domain.usage.plan_usage : PlanUsageReport, PlanUsageRow, PlanUsageStatus, validate;
import cydo.protocol : RateLimitInfo;

@JSONPartial struct ClaudeUsageWindow
{
	Nullable!double utilization;
	Nullable!string resets_at;
}

@JSONPartial struct ClaudeModelUsageWindow
{
	string display_name;
	Nullable!double utilization;
	Nullable!string resets_at;
}

@JSONPartial struct ClaudeRateLimits
{
	@JSONOptional Nullable!ClaudeUsageWindow five_hour;
	@JSONOptional Nullable!ClaudeUsageWindow seven_day;
	@JSONOptional Nullable!ClaudeUsageWindow seven_day_opus;
	@JSONOptional Nullable!ClaudeUsageWindow seven_day_sonnet;
	@JSONOptional Nullable!(ClaudeModelUsageWindow[]) model_scoped;
}

@JSONPartial struct ClaudeUsageReport
{
	bool rate_limits_available;
	Nullable!ClaudeRateLimits rate_limits;
}

ClaudeUsageReport parseClaudeUsageReport(string json)
{
	auto report = parseJSON(json);
	requireMembers(report, "rate_limits_available", "rate_limits");
	auto limits = report["rate_limits"];
	if (limits.type != JSONType.null_)
	{
		foreach (name; ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"])
			if (auto window = name in limits.object)
				if (window.type != JSONType.null_)
					requireMembers(*window, "utilization", "resets_at");

		if (auto models = "model_scoped" in limits.object)
			if (models.type != JSONType.null_)
				foreach (model; models.array)
					requireMembers(model, "display_name", "utilization", "resets_at");
	}
	return jsonParse!ClaudeUsageReport(json);
}

private void requireMembers(JSONValue object, string[] members...)
{
	foreach (member; members)
		enforce(member in object.object, "Claude usage response is missing " ~ member);
}

unittest
{
	import std.exception : assertThrown;

	foreach (json; [
		`{"rate_limits":null}`,
		`{"rate_limits_available":true}`,
		`{"rate_limits_available":true,"rate_limits":{"five_hour":{"resets_at":null}}}`,
		`{"rate_limits_available":true,"rate_limits":{"seven_day":{"utilization":null}}}`,
		`{"rate_limits_available":true,"rate_limits":{"model_scoped":[{"utilization":null,"resets_at":null}]}}`,
		`{"rate_limits_available":true,"rate_limits":{"model_scoped":[{"display_name":"Fable","resets_at":null}]}}`,
		`{"rate_limits_available":true,"rate_limits":{"model_scoped":[{"display_name":"Fable","utilization":null}]}}`,
	])
		assertThrown!Exception(parseClaudeUsageReport(json));

	assert(parseClaudeUsageReport(`{"rate_limits_available":false,"rate_limits":null}`).rate_limits.isNull);
	auto limits = parseClaudeUsageReport(`{"rate_limits_available":true,"rate_limits":{
		"five_hour":{"utilization":null,"resets_at":null},
		"model_scoped":[{"display_name":"Fable","utilization":null,"resets_at":null}]
	}}`).rate_limits.get;
	assert(limits.five_hour.get.utilization.isNull);
	assert(limits.model_scoped.get[0].resets_at.isNull);
}

Nullable!string claudeModelFamily(string model)
{
	model = model.toLower;
	const suffix = model.indexOf('[');
	if (suffix >= 0 && model.endsWith("]"))
		model = model[0 .. suffix];
	if (model.length && model.all!isAlpha)
		return Nullable!string(model);
	if (model.startsWith("claude-"))
		foreach (component; model["claude-".length .. $].split("-"))
			if (component.length && component.all!isAlpha)
				return Nullable!string(component);
	return Nullable!string.init;
}

private PlanUsageRow claudeLimitRow(string id)
{
	PlanUsageRow row;
	row.id = id;
	switch (id)
	{
		case "five_hour":
			row.label = "5h";
			row.period = 5.hours;
			break;
		case "seven_day":
			row.label = "Week";
			row.period = 7.days;
			break;
		case "seven_day_opus":
			row.label = "Opus weekly";
			row.models = ["opus"];
			row.period = 7.days;
			break;
		case "seven_day_sonnet":
			row.label = "Sonnet weekly";
			row.models = ["sonnet"];
			row.period = 7.days;
			break;
		default:
			assert(0, "Unknown Claude usage row " ~ id);
	}
	return row;
}

PlanUsageReport toPlanUsageReport(ClaudeUsageReport report)
{
	if (!report.rate_limits_available || report.rate_limits.isNull)
		return PlanUsageReport.init;

	auto limits = report.rate_limits.get;
	PlanUsageReport normalized;
	static foreach (id; ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"])
	{{
		auto observed = __traits(getMember, limits, id);
		if (!observed.isNull)
		{
			auto row = claudeLimitRow(id);
			normalizePollRow(row, observed.get.utilization, observed.get.resets_at);
			normalized.rows ~= row;
		}
	}}

	normalized.complete = !limits.model_scoped.isNull;
	if (normalized.complete)
		foreach (model; limits.model_scoped.get)
		{
			auto family = claudeModelFamily(model.display_name);
			enforce(!family.isNull, "Unknown Claude usage model " ~ model.display_name);
			PlanUsageRow row;
			row.id = "model_scoped:" ~ model.display_name;
			row.label = model.display_name ~ " weekly";
			row.models = [family.get];
			row.period = 7.days;
			normalizePollRow(row, model.utilization, model.resets_at);
			normalized.rows ~= row;
		}

	validate(normalized);
	return normalized;
}

PlanUsageReport toPlanUsageReport(RateLimitInfo info, bool resetPresent = false)
{
	const hasReset = resetPresent || !isNaN(info.resetsAt);
	enforce(!hasReset || (info.resetsAt >= long.min && info.resetsAt < cast(double) long.max),
		"Unrepresentable Claude usage reset");
	switch (info.rateLimitType)
	{
		case "five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet": break;
		default: return PlanUsageReport.init;
	}

	auto row = claudeLimitRow(info.rateLimitType);
	if (isFinite(info.utilization))
	{
		auto percent = info.utilization;
		if (percent >= 0 && percent <= 1)
			percent *= 100;
		row.measure.utilization = clamp(percent, 0.0, 100.0);
	}
	if (hasReset)
	{
		const whole = cast(long) info.resetsAt;
		row.resetsAt = roundResetUp(whole, info.resetsAt > whole);
	}
	if (info.status.length != 0)
		switch (info.status)
		{
			case "allowed": row.status = PlanUsageStatus.allowed; break;
			case "allowed_warning": row.status = PlanUsageStatus.warning; break;
			case "rejected": row.status = PlanUsageStatus.rejected; break;
			default: throw new Exception("Unknown Claude usage status " ~ info.status);
		}

	PlanUsageReport normalized;
	if (!row.measure.utilization.isNull || !row.resetsAt.isNull || !row.status.isNull)
		normalized.rows = [row];
	validate(normalized);
	return normalized;
}

private void normalizePollRow(ref PlanUsageRow row, Nullable!double utilization,
	Nullable!string resetsAt)
{
	if (!utilization.isNull)
		row.measure.utilization = clamp(utilization.get, 0.0, 100.0);
	if (!resetsAt.isNull)
	{
		auto reset = SysTime.fromISOExtString(resetsAt.get);
		const whole = reset.toUnixTime!long;
		row.resetsAt = roundResetUp(whole, reset > SysTime.fromUnixTime(whole, UTC()));
	}
}

private long roundResetUp(long truncatedSeconds, bool positiveFraction)
{
	// Truncation already rounds a negative fractional Unix instant up.
	return truncatedSeconds + (positiveFraction ? 1 : 0);
}

unittest
{
	import std.exception : assertThrown;

	auto duplicate = parseClaudeUsageReport(`{"rate_limits_available":true,"rate_limits":{"model_scoped":[
		{"display_name":"Fable","utilization":10,"resets_at":null},
		{"display_name":"Fable","utilization":20,"resets_at":null}
	]}}`);
	assertThrown!Exception(toPlanUsageReport(duplicate));
}

unittest
{
	foreach (example; [
		["2030-01-01T00:00:00.500Z", "1893456000.5", "1893456001"],
		["1970-01-01T00:00:00.0000001Z", "0.0000001", "1"],
		["2030-01-01T00:00:00Z", "1893456000", "1893456000"],
		["1969-12-31T23:59:58.500Z", "-1.5", "-1"],
	])
	{
		import std.conv : to;

		auto poll = toPlanUsageReport(parseClaudeUsageReport(
			`{"rate_limits_available":true,"rate_limits":{"five_hour":
				{"utilization":25,"resets_at":"` ~ example[0] ~ `"}}}`));
		auto push = toPlanUsageReport(jsonParse!RateLimitInfo(
			`{"rateLimitType":"five_hour","utilization":0.25,"resetsAt":` ~ example[1] ~ `}`));
		assert(poll.rows[0].resetsAt.get == example[2].to!long);
		assert(push.rows[0].resetsAt == poll.rows[0].resetsAt);
	}
}

unittest
{
	auto report = toPlanUsageReport(parseClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{
			"five_hour":{"utilization":10,"resets_at":null},
			"seven_day":{"utilization":20,"resets_at":null},
			"seven_day_opus":{"utilization":30,"resets_at":null},
			"seven_day_sonnet":{"utilization":40,"resets_at":null},
			"model_scoped":[{"display_name":"Fable","utilization":50,"resets_at":null}]
		}}`));
	assert(report.complete && report.rows.length == 5);
	foreach (i, id; ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "model_scoped:Fable"])
	{
		auto row = report.rows[i];
		assert(row.id == id);
		assert(row.label == ["5h", "Week", "Opus weekly", "Sonnet weekly", "Fable weekly"][i]);
		assert(row.period.get == (i == 0 ? 5.hours : 7.days));
		assert(row.measure.utilization.get == (i + 1) * 10);
		if (i < 2)
			assert(row.models.isNull);
		else
			assert(row.models.get == [["opus"], ["sonnet"], ["fable"]][i - 2]);
		if (i < 4)
		{
			auto push = toPlanUsageReport(jsonParse!RateLimitInfo(
				`{"rateLimitType":"` ~ id ~ `","utilization":0.5}`));
			assert(!push.complete && push.rows.length == 1);
			assert(push.rows[0].id == row.id && push.rows[0].models == row.models);
		}
	}
	foreach (type; ["seven_day_overage_included", "overage"])
		assert(toPlanUsageReport(jsonParse!RateLimitInfo(
			`{"rateLimitType":"` ~ type ~ `","status":"rejected"}`)) == PlanUsageReport.init);
}

unittest
{
	foreach (modelScoped; ["", `,"model_scoped":[]`])
	{
		auto report = toPlanUsageReport(parseClaudeUsageReport(
			`{"rate_limits_available":true,"rate_limits":{"seven_day":{"utilization":25,"resets_at":null}`
			~ modelScoped ~ "}}"));
		assert(report.complete == (modelScoped.length != 0));
		assert(report.rows.length == 1 && report.rows[0].id == "seven_day");
	}
	foreach (json; [
		`{"rate_limits_available":false,"rate_limits":{"seven_day":{"utilization":25,"resets_at":null}}}`,
		`{"rate_limits_available":true,"rate_limits":null}`,
		`{"rate_limits_available":true,"rate_limits":{}}`,
	])
		assert(toPlanUsageReport(parseClaudeUsageReport(json)) == PlanUsageReport.init);
}
