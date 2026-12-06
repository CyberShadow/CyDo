module cydo.domain.usage.tracker;

import core.time : MonoTime;
import std.math : fabs;
import std.typecons : Nullable;

import ae.utils.json : toJson;

import cydo.domain.usage.plan_usage : PlanUsageReport, PlanUsageStatus, PlanUsageWindow, PlanWindowScope;
import cydo.protocol : AgentUsageMessage, AgentUsageWindowMessage;

enum PlanUsageObservation { poll, push }

private struct WindowState
{
	PlanUsageWindow window;
	MonoTime observedAt;
	Nullable!long observedAtUnix;
}

private struct ProfileUsage
{
	long updatedAt;
	WindowState[string] windows;
	string[] modelOrder;
	MonoTime completeModelReportAt;
	string credentialExpiresAt;
}

struct EffectiveUsageWindows
{
	PlanUsageWindow[] windows;
	Nullable!long[string] observedAt;
}

class AgentUsageTracker
{
	private ProfileUsage[string] usageByProfile;

	string[] snapshotMessages(long nowUnix)
	{
		string[] payloads;
		foreach (profile, ref state; usageByProfile)
			if (state.updatedAt != 0)
				payloads ~= toJson(buildAgentUsageMessage(profile, state, nowUnix));
		return payloads;
	}

	EffectiveUsageWindows windowsFor(string profile, long nowUnix)
	{
		EffectiveUsageWindows result;
		if (auto state = profile in usageByProfile)
			foreach (id, ref entry; state.windows)
			{
				result.windows ~= effectiveWindow(entry.window, nowUnix);
				result.observedAt[id] = entry.observedAtUnix;
			}
		return result;
	}

	Nullable!long nextRollover(long nowUnix)
	{
		Nullable!long next;
		foreach (ref state; usageByProfile)
			foreach (ref entry; state.windows)
			{
				auto reset = entry.window.resetsAt;
				if (!reset.isNull && !rolledOver(reset, nowUnix)
					&& (next.isNull || reset.get < next.get))
					next = reset;
			}
		return next;
	}

	string[] rolloverMessages(long deadline, long nowUnix)
	{
		import std.algorithm : any;

		string[] payloads;
		foreach (profile, ref state; usageByProfile)
			if (state.windows.byValue.any!(entry =>
				rolledOver(entry.window.resetsAt, nowUnix) && entry.window.resetsAt.get >= deadline))
				payloads ~= toJson(buildAgentUsageMessage(profile, state, nowUnix));
		return payloads;
	}

	bool applyReport(string profile, PlanUsageReport report, MonoTime observedAt, long nowUnix,
		out string payload, PlanUsageObservation observation = PlanUsageObservation.poll)
	{
		if (report.windows.length == 0 && !report.modelScopedComplete
			&& report.credentialExpiresAt.length == 0)
			return false;

		auto state = &usageByProfile.require(profile);
		bool changed;
		const replaceModels = report.modelScopedComplete && observedAt >= state.completeModelReportAt;
		if (replaceModels)
		{
			state.completeModelReportAt = observedAt;
			string[] order;
			bool[string] listed;
			foreach (ref window; report.windows)
				if (window.scope_ == PlanWindowScope.model)
				{
					order ~= window.id;
					listed[window.id] = true;
				}
			foreach (id; state.modelOrder)
			{
				if (id in listed)
					continue;
				if (state.windows[id].observedAt > observedAt)
					order ~= id;
				else
					state.windows.remove(id);
			}
			changed = order != state.modelOrder;
			state.modelOrder = order;
		}

		foreach (ref window; report.windows)
		{
			const replace = replaceModels && window.scope_ == PlanWindowScope.model;
			if (window.scope_ == PlanWindowScope.model && observedAt < state.completeModelReportAt)
				continue;
			auto entry = window.id in state.windows;
			if (entry is null)
			{
				const hasObservation = window.scope_ == PlanWindowScope.model
					|| !window.utilization.isNull || !window.resetsAt.isNull || !window.status.isNull;
				state.windows[window.id] = WindowState(window, hasObservation ? observedAt : MonoTime.init,
					hasObservation ? Nullable!long(nowUnix) : Nullable!long.init);
				if (window.scope_ == PlanWindowScope.model && !replace)
					state.modelOrder ~= window.id;
				changed = true;
			}
			else if (observedAt >= entry.observedAt
				&& (window.scope_ == PlanWindowScope.model || !window.utilization.isNull
					|| !window.resetsAt.isNull || !window.status.isNull))
			{
				auto merged = window;
				const expired = rolledOver(entry.window.resetsAt, nowUnix);
				if (!replace && !expired)
				{
					auto previousUtilization = entry.window.utilization;
					if (merged.utilization.isNull || (observation == PlanUsageObservation.push
						&& !previousUtilization.isNull
						&& fabs(merged.utilization.get - previousUtilization.get) <= 0.0001))
						merged.utilization = previousUtilization;
					if (merged.resetsAt.isNull)
						merged.resetsAt = entry.window.resetsAt;
					if (merged.status.isNull)
						merged.status = entry.window.status;
				}
				changed |= (!replace && expired) || merged != entry.window;
				*entry = WindowState(merged, observedAt, Nullable!long(nowUnix));
			}
		}

		if (report.credentialExpiresAt.length != 0 && report.credentialExpiresAt != state.credentialExpiresAt)
		{
			state.credentialExpiresAt = report.credentialExpiresAt;
			changed = true;
		}
		if (changed)
		{
			state.updatedAt = nowUnix;
			payload = toJson(buildAgentUsageMessage(profile, *state, nowUnix));
		}
		return changed;
	}
}

private bool rolledOver(Nullable!long resetsAt, long nowUnix)
{
	return !resetsAt.isNull && resetsAt.get <= nowUnix;
}

private AgentUsageMessage buildAgentUsageMessage(string profile, ref ProfileUsage state, long nowUnix)
{
	import std.algorithm : sort;

	AgentUsageMessage msg;
	msg.profile = profile;
	msg.updated_at = state.updatedAt;
	msg.credential_expires_at = state.credentialExpiresAt;
	foreach (ref entry; state.windows)
		if (entry.window.scope_ == PlanWindowScope.account)
			msg.windows ~= usageWindowMessage(entry.window, nowUnix);
	msg.windows.sort!((a, b) => a.id < b.id);
	foreach (id; state.modelOrder)
		msg.windows ~= usageWindowMessage(state.windows[id].window, nowUnix);
	return msg;
}

private PlanUsageWindow effectiveWindow(PlanUsageWindow window, long nowUnix)
{
	if (rolledOver(window.resetsAt, nowUnix))
	{
		window.utilization = Nullable!double.init;
		window.status = Nullable!PlanUsageStatus.init;
	}
	return window;
}

private AgentUsageWindowMessage usageWindowMessage(PlanUsageWindow window, long nowUnix)
{
	window = effectiveWindow(window, nowUnix);
	return AgentUsageWindowMessage(window.id, window.label, window.scope_,
		window.length.total!"seconds", window.utilization, window.resetsAt, window.status);
}

version (unittest)
{
	import ae.utils.json : jsonParse;
	import cydo.domain.usage.claude_usage : ClaudeUsageReport, toPlanUsageReport;
	import cydo.protocol : RateLimitInfo;

	private auto byId(AgentUsageMessage message, string id)
	{
		import std.algorithm : find;
		return message.windows.find!(window => window.id == id)[0];
	}

	private auto wireWindow(string payload, string id)
	{
		import std.algorithm : find;
		return parseJSON(payload)["windows"].array.find!(window => window["id"].str == id)[0];
	}
	import std.json : parseJSON;
}

unittest
{
	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker();
	const receivedAt = MonoTime.currTime;
	string payload;

	assert(tracker.applyReport("claude", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.42,"resetsAt":1000,"status":"allowed"}`)),
		receivedAt, nowUnix, payload));
	auto msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").utilization.get == 42);

	assert(tracker.applyReport("claude", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"seven_day","utilization":71.5}`)), receivedAt, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").utilization.get == 42);
	assert(byId(msg, "seven_day").utilization.get == 71.5);

	assert(tracker.applyReport("claude", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","resetsAt":2000,"status":"allowed_warning"}`)),
		receivedAt, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").utilization.get == 42);
	assert(byId(msg, "five_hour").resets_at.get == 2000);
	assert(byId(msg, "five_hour").status.get == PlanUsageStatus.warning);

	assert(tracker.applyReport("claude", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"seven_day","status":"allowed"}`)), receivedAt, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "seven_day").utilization.get == 71.5);
	assert(byId(msg, "seven_day").status.get == PlanUsageStatus.allowed);

}

unittest
{
	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker();
	const receivedAt = MonoTime.currTime;
	string payload;
	assert(tracker.snapshotMessages(nowUnix).length == 0);

	assert(tracker.applyReport("personal", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":20,"status":"allowed"}`)),
		receivedAt, nowUnix, payload));
	auto msg = jsonParse!AgentUsageMessage(payload);
	assert(msg.profile == "personal");
	assert(byId(msg, "five_hour").utilization.get == 20);

	assert(tracker.applyReport("work", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":80}`)), receivedAt, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(msg.profile == "work");
	assert(byId(msg, "five_hour").utilization.get == 80);
	assert(byId(msg, "five_hour").status.isNull);

	auto snapshots = tracker.snapshotMessages(nowUnix);
	assert(snapshots.length == 2);
	AgentUsageMessage[string] byProfile;
	foreach (snapshot; snapshots)
	{
		msg = jsonParse!AgentUsageMessage(snapshot);
		byProfile[msg.profile] = msg;
	}
	assert(byId(byProfile["personal"], "five_hour").utilization.get == 20);
	assert(byId(byProfile["personal"], "five_hour").status.get == PlanUsageStatus.allowed);
	assert(byId(byProfile["work"], "five_hour").utilization.get == 80);
}

unittest
{
	import core.time : seconds;

	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker();
	const earlier = MonoTime.currTime;
	const later = earlier + 1.seconds;
	string payload;
	auto newest = jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":80}`);
	auto stale = jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":20}`);

	assert(tracker.applyReport("personal", toPlanUsageReport(newest), later, nowUnix, payload));
	assert(!tracker.applyReport("personal", toPlanUsageReport(stale), earlier, nowUnix, payload));
	assert(tracker.applyReport("work", toPlanUsageReport(stale), earlier, nowUnix, payload));

	stale.rateLimitType = "seven_day";
	assert(tracker.applyReport("personal", toPlanUsageReport(stale), earlier, nowUnix, payload));
	auto msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").utilization.get == 80);
	assert(byId(msg, "seven_day").utilization.get == 20);

	assert(!tracker.applyReport("personal", toPlanUsageReport(newest), later + 1.seconds, nowUnix, payload));
	stale.rateLimitType = "five_hour";
	assert(!tracker.applyReport("personal", toPlanUsageReport(stale), later, nowUnix, payload));
}

unittest
{
	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker();
	string payload;
	enum expiry = "2026-11-12T12:31:33Z";
	enum updatedExpiry = "2026-11-13T12:31:33Z";

	assert(!tracker.applyReport("work", PlanUsageReport(null, false, ""), MonoTime.init, nowUnix, payload));
	assert(tracker.snapshotMessages(nowUnix).length == 0);
	assert(tracker.applyReport("personal", PlanUsageReport(null, false, expiry), MonoTime.init, nowUnix, payload));
	auto msg = jsonParse!AgentUsageMessage(payload);
	assert(msg.profile == "personal");
	assert(msg.windows.length == 0);
	assert(msg.credential_expires_at == expiry);
	assert(!tracker.applyReport("personal", PlanUsageReport(null, false, expiry), MonoTime.init, nowUnix, payload));

	assert(tracker.applyReport("work", PlanUsageReport(null, false, expiry), MonoTime.init, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(msg.profile == "work");
	assert(msg.credential_expires_at == expiry);
	assert(tracker.applyReport("personal", PlanUsageReport(null, false, updatedExpiry), MonoTime.init, nowUnix, payload));
	assert(!tracker.applyReport("personal", PlanUsageReport(null, false, ""), MonoTime.init, nowUnix, payload));

	auto snapshots = tracker.snapshotMessages(nowUnix);
	assert(snapshots.length == 2);
	string[string] expiryByProfile;
	foreach (snapshot; snapshots)
	{
		msg = jsonParse!AgentUsageMessage(snapshot);
		expiryByProfile[msg.profile] = msg.credential_expires_at;
	}
	assert(expiryByProfile["personal"] == updatedExpiry);
	assert(expiryByProfile["work"] == expiry);
}

unittest
{
	import core.time : seconds;

	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker;
	auto t1 = MonoTime.currTime;
	auto t2 = t1 + 1.seconds;
	auto t3 = t2 + 1.seconds;
	string payload;
	assert(tracker.applyReport("work", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.42,"status":"allowed"}`)), t2, nowUnix, payload));
	auto report = jsonParse!ClaudeUsageReport(`{
		"rate_limits_available":true,
		"rate_limits":{
			"five_hour":{"utilization":0.5,"resets_at":"2026-11-27T00:00:00Z"},
			"seven_day":{"utilization":150,"resets_at":"2026-11-27T00:00:00.000Z"}
		}
	}`);
	assert(tracker.applyReport("work", toPlanUsageReport(report), t1, nowUnix, payload));
	auto msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").utilization.get == 42);
	assert(byId(msg, "five_hour").resets_at.isNull);
	assert(byId(msg, "seven_day").utilization.get == 100);
	assert(byId(msg, "seven_day").resets_at.get == 1_795_737_600);

	assert(tracker.applyReport("work", toPlanUsageReport(report), t3, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").utilization.get == 0.5);
	assert(byId(msg, "five_hour").resets_at == byId(msg, "seven_day").resets_at);
	assert(byId(msg, "five_hour").status.get == PlanUsageStatus.allowed);

	auto snapshot = tracker.snapshotMessages(nowUnix);
	foreach (noInformation; [
		`{"rate_limits_available":false,"rate_limits":{"five_hour":{"utilization":99,"resets_at":null}}}`,
		`{"rate_limits_available":true,"rate_limits":null}`,
		`{"rate_limits_available":true,"rate_limits":{}}`,
		`{"rate_limits_available":true,"rate_limits":{"five_hour":null}}`,
		`{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":null,"resets_at":null}}}`,
	])
	{
		assert(!tracker.applyReport("work", toPlanUsageReport(jsonParse!ClaudeUsageReport(noInformation)), t3, nowUnix, payload));
		assert(payload is null);
		assert(tracker.snapshotMessages(nowUnix) == snapshot);
	}
	assert(tracker.applyReport("work", toPlanUsageReport(jsonParse!ClaudeUsageReport(`{
		"rate_limits_available":true,
		"rate_limits":{"five_hour":{"utilization":10,"resets_at":null}}
	}`)), t3, 1_795_737_601, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").utilization.get == 10);
	assert("resets_at" !in wireWindow(payload, "five_hour"));
}

unittest
{
	import core.time : seconds;

	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker;
	auto t1 = MonoTime.currTime;
	auto t2 = t1 + 1.seconds;
	string payload;
	auto fable = jsonParse!ClaudeUsageReport(`{
		"rate_limits_available":true,
		"rate_limits":{"model_scoped":[
			{"display_name":"Fable","utilization":42.5,"resets_at":"2026-11-27T00:00:00.000Z"}
		]}
	}`);
	auto modelReport = toPlanUsageReport(fable);
	assert(modelReport.windows[$ - 1].id == "model:Fable");
	modelReport.windows[$ - 1].status = PlanUsageStatus.warning;
	assert(tracker.applyReport("work", modelReport, t1, nowUnix, payload));
	auto msg = jsonParse!AgentUsageMessage(payload);
	assert(msg.windows.length == 3);
	assert(byId(msg, "model:Fable").label == "Fable");
	assert(byId(msg, "model:Fable").utilization.get == 42.5);
	assert(byId(msg, "model:Fable").resets_at.get == 1_795_737_600);
	assert(byId(msg, "model:Fable").status.get == PlanUsageStatus.warning);

	assert(tracker.nextRollover(nowUnix).get == 1_795_737_600);
	auto rolledOver = tracker.rolloverMessages(1_795_737_600, 1_795_737_600);
	assert(rolledOver == tracker.snapshotMessages(1_795_737_600));
	auto rolledOverModel = wireWindow(rolledOver[0], "model:Fable");
	assert(rolledOverModel["resets_at"].integer == 1_795_737_600);
	assert("utilization" !in rolledOverModel);
	assert("status" !in rolledOverModel);

	assert(!tracker.applyReport("work", toPlanUsageReport(jsonParse!ClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{}}`)), t2, nowUnix, payload));
	assert(jsonParse!AgentUsageMessage(tracker.snapshotMessages(nowUnix)[0]).windows.length == 3);

	auto empty = jsonParse!ClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{"model_scoped":[]}}`);
	assert(tracker.applyReport("work", toPlanUsageReport(empty), t2, nowUnix, payload));
	assert(jsonParse!AgentUsageMessage(payload).windows.length == 2);
	assert(!tracker.applyReport("work", toPlanUsageReport(fable), t1, nowUnix, payload));
	assert(tracker.applyReport("work", toPlanUsageReport(fable), t2, nowUnix, payload));
}

unittest
{
	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker();
	const receivedAt = MonoTime.currTime;
	string payload;
	RateLimitInfo warning;
	warning.rateLimitType = "five_hour";
	warning.utilization = 0.94;
	warning.resetsAt = nowUnix + 3600;
	warning.status = "allowed_warning";
	assert(tracker.applyReport("claude", toPlanUsageReport(warning), receivedAt, nowUnix, payload));

	const afterReset = nowUnix + 3601;
	auto expired = wireWindow(tracker.snapshotMessages(afterReset)[0], "five_hour");
	assert("utilization" !in expired);
	assert("status" !in expired);
	assert(expired["resets_at"] == wireWindow(payload, "five_hour")["resets_at"]);
}

unittest
{
	import core.time : seconds;

	enum nowUnix = 10_000;
	auto tracker = new AgentUsageTracker();
	const receivedAt = MonoTime.currTime;
	string payload;
	RateLimitInfo warning;
	warning.rateLimitType = "five_hour";
	warning.utilization = 0.94;
	warning.resetsAt = nowUnix - 3600;
	warning.status = "allowed_warning";
	assert(tracker.applyReport("claude", toPlanUsageReport(warning), receivedAt, nowUnix, payload));

	RateLimitInfo allowed;
	allowed.rateLimitType = "five_hour";
	allowed.resetsAt = nowUnix + 18000;
	allowed.status = "allowed";
	assert(tracker.applyReport("claude", toPlanUsageReport(allowed), receivedAt + 1.seconds, nowUnix + 1, payload));

	auto snapshots = tracker.snapshotMessages(nowUnix + 1);
	assert(snapshots == [payload]);
	auto msg = jsonParse!AgentUsageMessage(snapshots[0]);
	auto window = byId(msg, "five_hour");
	assert("utilization" !in wireWindow(snapshots[0], "five_hour"));
	assert(window.resets_at.get == allowed.resetsAt);
	assert(window.status.get == PlanUsageStatus.allowed);
}

unittest
{
	import core.time : seconds;
	import cydo.domain.usage.claude_usage : parseClaudeUsageReport;

	auto tracker = new AgentUsageTracker;
	auto firstTime = MonoTime.currTime;
	string payload;
	auto first = toPlanUsageReport(parseClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{
			"five_hour":{"utilization":25,"resets_at":"2026-11-27T00:00:00Z"},
			"model_scoped":[
			{"display_name":"Fable","utilization":42,"resets_at":"2026-11-27T00:00:00Z"},
			{"display_name":"Opus","utilization":77,"resets_at":"2026-11-27T00:00:00Z"}]}}`));
	auto second = toPlanUsageReport(parseClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{
			"five_hour":{"utilization":30,"resets_at":null},
			"model_scoped":[
			{"display_name":"Fable","utilization":null,"resets_at":null}]}}`));
	assert(tracker.applyReport("work", first, firstTime, 100, payload));
	assert(tracker.applyReport("work", second, firstTime + 1.seconds, 101, payload));
	auto message = parseJSON(payload);
	assert(message["windows"].array.length == 3, payload);
	auto row = wireWindow(payload, "model:Fable");
	assert("utilization" !in row && "resets_at" !in row, payload);
	auto account = byId(jsonParse!AgentUsageMessage(payload), "five_hour");
	assert(account.utilization.get == 30);
	assert(account.resets_at.get == 1_795_737_600);
}

unittest
{
	auto tracker = new AgentUsageTracker;
	string payload;
	assert(tracker.applyReport("personal", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.42,"resetsAt":120.75,"status":"allowed"}`)),
		MonoTime(1), 100, payload));

	assert(tracker.nextRollover(120).get == 121);
	auto active = byId(jsonParse!AgentUsageMessage(tracker.snapshotMessages(120)[0]), "five_hour");
	assert(active.utilization.get == 42);
	assert(active.status.get == PlanUsageStatus.allowed);
	assert(active.resets_at.get == 121);

	auto expired = wireWindow(tracker.snapshotMessages(121)[0], "five_hour");
	assert("utilization" !in expired && "status" !in expired);
	assert(expired["resets_at"].integer == 121);
	assert(tracker.nextRollover(121).isNull);
}

unittest
{
	import core.time : hours, seconds;

	auto tracker = new AgentUsageTracker;
	auto firstTime = MonoTime.currTime;
	string payload;
	auto lower = PlanUsageWindow("model:fable", "fable", PlanWindowScope.model, 7.hours);
	auto upper = PlanUsageWindow("model:Fable", "Fable", PlanWindowScope.model, 7.hours);
	upper.utilization = 42;
	upper.resetsAt = 200;
	upper.status = PlanUsageStatus.warning;
	assert(tracker.applyReport("work", PlanUsageReport([lower, upper], true), firstTime, 100, payload));

	upper = PlanUsageWindow(upper.id, upper.label, upper.scope_, upper.length);
	assert(tracker.applyReport("work", PlanUsageReport([lower, upper], true),
		firstTime + 1.seconds, 101, payload));
	auto message = jsonParse!AgentUsageMessage(payload);
	assert(message.windows.length == 2, payload);
	assert(message.windows[0].id == lower.id && message.windows[1].id == upper.id, payload);
	auto surviving = message.windows[1];
	assert(surviving.utilization.isNull && surviving.resets_at.isNull && surviving.status.isNull, payload);
}

unittest
{
	import core.time : hours, seconds;

	auto tracker = new AgentUsageTracker;
	auto firstTime = MonoTime.currTime;
	string payload;
	auto lower = PlanUsageWindow("model:fable", "fable", PlanWindowScope.model, 7.hours);
	auto upper = PlanUsageWindow("model:Fable", "Fable", PlanWindowScope.model, 7.hours);
	assert(tracker.applyReport("work", PlanUsageReport([upper, lower], true), firstTime, 100, payload));

	assert(tracker.applyReport("work", PlanUsageReport([lower, upper], true),
		firstTime + 1.seconds, 101, payload));
	auto message = jsonParse!AgentUsageMessage(payload);
	assert(message.windows.length == 2, payload);
	assert(message.windows[0].id == lower.id && message.windows[1].id == upper.id, payload);
}

unittest
{
	import core.time : hours, seconds;

	auto tracker = new AgentUsageTracker;
	auto firstTime = MonoTime.currTime;
	string payload;
	auto window = PlanUsageWindow("five_hour", "5h", PlanWindowScope.account, 5.hours);
	window.utilization = 42;
	auto report = PlanUsageReport([window]);
	assert(tracker.applyReport("work", report, firstTime, 100, payload, PlanUsageObservation.push));
	auto initial = jsonParse!AgentUsageMessage(payload);

	report.windows[0].utilization = 42.00005;
	assert(!tracker.applyReport("work", report, firstTime + 1.seconds, 101, payload, PlanUsageObservation.push));
	assert(payload.length == 0);
	auto snapshot = jsonParse!AgentUsageMessage(tracker.snapshotMessages(101)[0]);
	assert(byId(snapshot, window.id).utilization.get == 42);
	assert(snapshot.updated_at == initial.updated_at);

	assert(tracker.applyReport("work", report, firstTime + 2.seconds, 102, payload));
	auto polled = jsonParse!AgentUsageMessage(payload);
	assert(byId(polled, window.id).utilization.get == 42.00005);
	assert(polled.updated_at == 102);
}

unittest // Allocation sees effective windows and their original wall-clock observation times.
{
	import std.algorithm : filter;

	auto tracker = new AgentUsageTracker;
	assert(tracker.windowsFor("unknown", 100).windows.length == 0);
	PlanUsageWindow fiveHour;
	fiveHour.id = "five_hour";
	fiveHour.utilization = 80;
	fiveHour.resetsAt = 200;
	fiveHour.status = PlanUsageStatus.rejected;
	PlanUsageWindow weekly;
	weekly.id = "seven_day";
	string payload;
	tracker.applyReport("a", PlanUsageReport([fiveHour, weekly]), MonoTime.currTime, 100, payload);
	fiveHour.utilization = 10;
	tracker.applyReport("b", PlanUsageReport([fiveHour]), MonoTime.currTime, 110, payload);

	auto before = tracker.windowsFor("a", 199);
	auto window = before.windows.filter!(w => w.id == "five_hour").front;
	assert(window.utilization.get == 80 && window.status.get == PlanUsageStatus.rejected);
	assert(before.observedAt["five_hour"].get == 100);
	assert(before.observedAt["seven_day"].isNull);
	auto after = tracker.windowsFor("a", 200);
	window = after.windows.filter!(w => w.id == "five_hour").front;
	assert(window.utilization.isNull && window.status.isNull);
	assert(window.resetsAt.get == 200 && after.observedAt["five_hour"].get == 100);
	assert(tracker.windowsFor("b", 199).windows[0].utilization.get == 10);
	assert(tracker.windowsFor("b", 199).observedAt["five_hour"].get == 110);
}
