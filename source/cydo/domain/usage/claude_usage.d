module cydo.domain.usage.claude_usage;

import core.time : days;
import std.algorithm : clamp;
import std.datetime.systime : SysTime;
import std.datetime.timezone : UTC;
import std.math : isFinite, isNaN;
import std.exception : enforce;
import std.json : JSONType, JSONValue, parseJSON;
import std.typecons : Nullable;

import ae.utils.json : JSONOptional, JSONPartial, jsonParse;
import cydo.domain.usage.plan_usage : PlanUsageReport, PlanUsageStatus, PlanUsageWindow,
	PlanWindowScope, planAccountWindows;
import cydo.protocol : RateLimitInfo;
import cydo.runtime.config : AgentDriver;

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
		foreach (name; ["five_hour", "seven_day"])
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

PlanUsageReport toPlanUsageReport(ClaudeUsageReport report)
{
	if (!report.rate_limits_available || report.rate_limits.isNull)
		return PlanUsageReport.init;

	auto limits = report.rate_limits.get;
	PlanUsageReport normalized;
	normalized.windows = claudeAccountUsageWindows();
	bool hasUsage;
	foreach (ref window; normalized.windows)
	{
		Nullable!ClaudeUsageWindow observed;
		switch (window.id)
		{
			case "five_hour": observed = limits.five_hour; break;
			case "seven_day": observed = limits.seven_day; break;
			default: assert(0, "Missing Claude poll field for " ~ window.id);
		}
		if (!observed.isNull)
		{
			normalizePollWindow(window, observed.get.utilization, observed.get.resets_at);
			hasUsage |= !window.utilization.isNull || !window.resetsAt.isNull;
		}
	}

	normalized.modelScopedComplete = !limits.model_scoped.isNull;
	if (normalized.modelScopedComplete)
	{
		bool[string] modelIds;
		foreach (model; limits.model_scoped.get)
		{
			auto window = PlanUsageWindow("model:" ~ model.display_name,
				model.display_name, PlanWindowScope.model, 7.days);
			enforce(window.id !in modelIds, "Duplicate Claude usage window " ~ window.id);
			modelIds[window.id] = true;
			normalizePollWindow(window, model.utilization, model.resets_at);
			normalized.windows ~= window;
			hasUsage = true;
		}
	}

	if (!hasUsage)
		normalized.windows = null;
	return normalized;
}

PlanUsageReport toPlanUsageReport(RateLimitInfo info, bool resetPresent = false)
{
	const hasReset = resetPresent || !isNaN(info.resetsAt);
	enforce(!hasReset || (info.resetsAt >= long.min && info.resetsAt < cast(double) long.max),
		"Unrepresentable Claude usage reset");
	auto windows = claudeAccountUsageWindows();
	foreach (ref window; windows)
	{
		if (window.id != info.rateLimitType)
			continue;

		if (isFinite(info.utilization))
		{
			auto percent = info.utilization;
			if (percent >= 0 && percent <= 1)
				percent *= 100;
			window.utilization = clamp(percent, 0.0, 100.0);
		}
		if (hasReset)
		{
			const whole = cast(long) info.resetsAt;
			window.resetsAt = roundResetUp(whole, info.resetsAt > whole);
		}
		if (info.status.length != 0)
			switch (info.status)
			{
				case "allowed": window.status = PlanUsageStatus.allowed; break;
				case "allowed_warning": window.status = PlanUsageStatus.warning; break;
				case "rejected": window.status = PlanUsageStatus.rejected; break;
				default: throw new Exception("Unknown Claude usage status " ~ info.status);
			}
		if (!window.utilization.isNull || !window.resetsAt.isNull || !window.status.isNull)
			return PlanUsageReport(windows);
		break;
	}
	return PlanUsageReport.init;
}

private PlanUsageWindow[] claudeAccountUsageWindows()
{
	PlanUsageWindow[] windows;
	foreach (spec; planAccountWindows(AgentDriver.claude))
		windows ~= PlanUsageWindow(spec.id, spec.label, PlanWindowScope.account, spec.length);
	return windows;
}

private void normalizePollWindow(ref PlanUsageWindow window, Nullable!double utilization,
	Nullable!string resetsAt)
{
	if (!utilization.isNull)
		window.utilization = clamp(utilization.get, 0.0, 100.0);
	if (!resetsAt.isNull)
	{
		auto reset = SysTime.fromISOExtString(resetsAt.get);
		const whole = reset.toUnixTime!long;
		window.resetsAt = roundResetUp(whole, reset > SysTime.fromUnixTime(whole, UTC()));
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
		assert(poll.windows[0].resetsAt.get == example[2].to!long);
		assert(push.windows[0].resetsAt == poll.windows[0].resetsAt);
	}
}
