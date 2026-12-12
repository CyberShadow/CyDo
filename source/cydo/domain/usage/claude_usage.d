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

import cydo.foundation.json : JSONExtras, JSONOptional, JSONPartial, jsonParse;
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

ClaudeUsageReport parseClaudeUsageReport(const(char)[] json)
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

struct ClaudePushWindow
{
	double utilization;
	double resetsAt;
	@JSONOptional string status;
	@JSONOptional double surpassedThreshold;
	JSONExtras extras;
}

struct ClaudePushWindows
{
	@JSONOptional Nullable!ClaudePushWindow five_hour;
	@JSONOptional Nullable!ClaudePushWindow seven_day;
	@JSONOptional Nullable!ClaudePushWindow seven_day_overage_included;
	JSONExtras extras;
}

PlanUsageReport toPlanUsageReport(RateLimitInfo info, bool resetPresent = false,
	ClaudePushWindows windows = ClaudePushWindows.init)
{
	PlanUsageReport normalized;
	// Each window supplies its own measurements. The representative supplies
	// a missing status for its own window or a row if that window is absent.
	// seven_day_overage_included has no corresponding polled usage row.
	static foreach (id; ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"])
	{{
		const representative = id == info.rateLimitType;
		auto status = representative ? info.status : null;
		Nullable!ClaudePushWindow window;
		static if (__traits(hasMember, ClaudePushWindows, id))
			window = __traits(getMember, windows, id);
		if (!window.isNull)
		{
			auto observed = window.get;
			normalized.rows ~= claudePushRow(id, observed.utilization, observed.resetsAt,
				observed.status.length ? observed.status : status, true);
		}
		else if (representative)
		{
			auto row = claudePushRow(id, info.utilization, info.resetsAt, status,
				resetPresent || !isNaN(info.resetsAt));
			if (!row.measure.utilization.isNull || !row.resetsAt.isNull || !row.status.isNull)
				normalized.rows ~= row;
		}
	}}
	validate(normalized);
	return normalized;
}

private PlanUsageRow claudePushRow(string id, double utilization, double resetsAt,
	string status, bool hasReset)
{
	enforce(!hasReset || (resetsAt >= long.min && resetsAt < cast(double) long.max),
		"Unrepresentable Claude usage reset");

	auto row = claudeLimitRow(id);
	if (isFinite(utilization))
		row.measure.utilization = clamp(utilization * 100, 0.0, 100.0);
	if (hasReset)
	{
		const whole = cast(long) resetsAt;
		row.resetsAt = roundResetUp(whole, resetsAt > whole);
	}
	if (status.length != 0)
		switch (status)
		{
			case "allowed": row.status = PlanUsageStatus.allowed; break;
			case "allowed_warning": row.status = PlanUsageStatus.warning; break;
			case "rejected": row.status = PlanUsageStatus.rejected; break;
			default: throw new Exception("Unknown Claude usage status " ~ status);
		}

	return row;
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
	auto representative = jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","status":"allowed_warning","utilization":0.25,"resetsAt":1797063400}`);
	ClaudePushWindow fiveHour;
	fiveHour.utilization = 0.5;
	fiveHour.resetsAt = 1797063482.5;
	fiveHour.status = "allowed";
	ClaudePushWindows windows;
	windows.five_hour = fiveHour;

	auto report = toPlanUsageReport(representative, true, windows);
	assert(!report.complete && report.rows.length == 1);
	auto row = report.rows[0];
	assert(row.id == "five_hour");
	assert(row.measure.utilization.get == 50);
	assert(row.resetsAt.get == 1797063483);
	assert(row.status.get == PlanUsageStatus.allowed);
}

unittest
{
	import std.algorithm : find;
	import std.range.primitives : front;

	auto representative = jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","status":"allowed_warning","utilization":0.25,"resetsAt":1797063400}`);
	ClaudePushWindow sevenDay;
	sevenDay.utilization = 0.2;
	sevenDay.resetsAt = 1797063560;
	ClaudePushWindows windows;
	windows.seven_day = sevenDay;

	auto report = toPlanUsageReport(representative, true, windows);
	assert(!report.complete && report.rows.length == 2);
	auto fiveHour = report.rows.find!(row => row.id == "five_hour").front;
	assert(fiveHour.measure.utilization.get == 25);
	assert(fiveHour.resetsAt.get == 1797063400);
	assert(fiveHour.status.get == PlanUsageStatus.warning);
	auto weekly = report.rows.find!(row => row.id == "seven_day").front;
	assert(weekly.measure.utilization.get == 20);
	assert(weekly.resetsAt.get == 1797063560);
	assert(weekly.status.isNull);
}

unittest
{
	foreach (ratio; [1.0, 1.15])
	{
		RateLimitInfo representative;
		representative.rateLimitType = "five_hour";
		representative.utilization = ratio;

		ClaudePushWindows windows;
		windows.seven_day = ClaudePushWindow(ratio, 1797063482);

		auto report = toPlanUsageReport(representative, false, windows);
		assert(report.rows.length == 2);
		assert(report.rows[0].measure.utilization.get == 100);
		assert(report.rows[1].measure.utilization.get == 100);
	}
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
