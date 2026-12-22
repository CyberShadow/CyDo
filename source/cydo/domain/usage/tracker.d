module cydo.domain.usage.tracker;

import core.time : MonoTime;
import std.math : fabs;
import std.typecons : Nullable;

import cydo.foundation.json : toJson;

import cydo.domain.usage.plan_usage : PlanUsageReport, PlanUsageRow, PlanUsageStatus, validate;
import cydo.protocol : AgentUsageMeasureMessage, AgentUsageMessage, AgentUsageRowMessage;

enum PlanUsageObservation { poll, push }

struct EffectiveUsageRow
{
	PlanUsageRow row;
	long observedAtUnix;
}

private struct Stamp
{
	MonoTime at;
	long unix;

	int opCmp(ref const Stamp other) const
	{
		if (at != other.at)
			return at < other.at ? -1 : 1;
		if (unix != other.unix)
			return unix < other.unix ? -1 : 1;
		return 0;
	}
}

// Sparse observations merge independently by field. With distinct stamps, no
// rollover and no epsilon-close values, these registers converge by timestamp.
private struct RowState
{
	PlanUsageRow row;
	Stamp utilizationAt;
	Stamp resetsAtAt;
	Stamp statusAt;

	Stamp newest() const
	{
		import std.algorithm : max;

		return max(utilizationAt, resetsAtAt, statusAt);
	}

	bool observe(PlanUsageRow incoming, Stamp stamp, bool allFields, bool suppressSmallDelta)
	{
		auto previous = row;
		auto utilization = incoming.measure.utilization;
		if (suppressSmallDelta && !utilization.isNull && !row.measure.utilization.isNull
			&& fabs(utilization.get - row.measure.utilization.get) <= 0.0001)
			utilization = row.measure.utilization;

		writeField(row.measure.utilization, utilizationAt, utilization, stamp, allFields);
		writeField(row.resetsAt, resetsAtAt, incoming.resetsAt, stamp, allFields);
		writeField(row.status, statusAt, incoming.status, stamp, allFields);
		return row != previous;
	}
}

private void writeField(T)(ref Nullable!T value, ref Stamp current, Nullable!T incoming,
	Stamp stamp, bool allFields)
{
	if (stamp.at >= current.at && (allFields || !incoming.isNull))
	{
		value = incoming;
		current = stamp;
	}
}

private struct UsageError
{
	string message;
	PlanUsageObservation origin;
}

private struct AgentUsage
{
	long updatedAt;
	string accountLabel;
	RowState[string] rows;
	string[] rowOrder;
	MonoTime completeReportAt;
	string credentialExpiresAt;
	Nullable!UsageError error;
}

class AgentUsageTracker
{
	private AgentUsage[string] usageByAgent;
	private string delegate(string) accountLabel_;

	this(string delegate(string) accountLabel)
	{
		accountLabel_ = accountLabel;
	}

	string[] snapshotMessages(long nowUnix)
	{
		string[] payloads;
		foreach (agent, ref state; usageByAgent)
			if (state.updatedAt != 0)
				payloads ~= toJson(buildAgentUsageMessage(agent, state, nowUnix));
		return payloads;
	}

	string[] accountLabelChanges(long nowUnix)
	{
		string[] payloads;
		foreach (agent, ref state; usageByAgent)
		{
			if (state.updatedAt == 0)
				continue;
			auto label = accountLabel_(agent);
			if (label == state.accountLabel)
				continue;
			state.accountLabel = label;
			payloads ~= toJson(buildAgentUsageMessage(agent, state, nowUnix));
		}
		return payloads;
	}

	EffectiveUsageRow[] rowsFor(string agent, long nowUnix)
	{
		auto state = agent in usageByAgent;
		return state is null ? null : effectiveRows(*state, nowUnix);
	}

	Nullable!long nextRollover(long nowUnix)
	{
		Nullable!long next;
		foreach (ref state; usageByAgent)
			foreach (ref entry; state.rows)
			{
				auto reset = entry.row.resetsAt;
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
		foreach (agent, ref state; usageByAgent)
			if (state.rows.byValue.any!(entry =>
				rolledOver(entry.row.resetsAt, nowUnix) && entry.row.resetsAt.get >= deadline))
				payloads ~= toJson(buildAgentUsageMessage(agent, state, nowUnix));
		return payloads;
	}

	string recordError(string agent, string message, PlanUsageObservation origin, long nowUnix)
	{
		auto state = &usageByAgent.require(agent);
		auto error = UsageError(message, origin);
		if (!state.error.isNull && state.error.get == error)
			return null;
		state.error = error;
		state.updatedAt = nowUnix;
		state.accountLabel = accountLabel_(agent);
		return toJson(buildAgentUsageMessage(agent, *state, nowUnix));
	}

	string recordUnavailable(string agent, string reason, long nowUnix)
	{
		auto state = &usageByAgent.require(agent);
		auto error = UsageError(reason, PlanUsageObservation.poll);
		if (state.rows.length == 0 && state.credentialExpiresAt.length == 0
			&& !state.error.isNull && state.error.get == error)
			return null;

		*state = AgentUsage(updatedAt: nowUnix, accountLabel: accountLabel_(agent), error: Nullable!UsageError(error));
		return toJson(buildAgentUsageMessage(agent, *state, nowUnix));
	}

	bool applyReport(string agent, PlanUsageReport report, MonoTime observedAt, long nowUnix,
		out string payload, PlanUsageObservation observation = PlanUsageObservation.poll)
	{
		validate(report);
		auto state = agent in usageByAgent;
		bool changed = state !is null && !state.error.isNull
			&& (observation == PlanUsageObservation.poll || state.error.get.origin == PlanUsageObservation.push);
		if (changed)
			state.error.nullify();
		if (!changed && report.rows.length == 0 && !report.complete && report.credentialExpiresAt.length == 0)
			return false;

		if (state is null)
			state = &usageByAgent.require(agent);
		if (observedAt >= state.completeReportAt)
		{
			const stamp = Stamp(observedAt, nowUnix);
			string[] order;
			bool[string] listed;
			foreach (ref row; report.rows)
			{
				if (!report.complete && row.measure.utilization.isNull
					&& row.resetsAt.isNull && row.status.isNull)
					continue;

				auto entry = row.id in state.rows;
				if (entry is null)
				{
					auto initial = PlanUsageRow(row.id, row.label, row.models);
					initial.period = row.period;
					initial.measure.kind = row.measure.kind;
					entry = &state.rows.require(row.id, RowState(initial));
					changed = true;
					if (!report.complete)
						state.rowOrder ~= row.id;
				}

				if (report.complete)
				{
					order ~= row.id;
					listed[row.id] = true;
					changed |= entry.row.label != row.label || entry.row.models != row.models
						|| entry.row.period != row.period || entry.row.measure.kind != row.measure.kind;
					entry.row.label = row.label;
					entry.row.models = row.models;
					entry.row.period = row.period;
					entry.row.measure.kind = row.measure.kind;
				}

				const expired = rolledOver(entry.row.resetsAt, nowUnix);
				changed |= entry.observe(row, stamp, report.complete || expired,
					!report.complete && !expired && observation == PlanUsageObservation.push);
			}

			if (report.complete)
			{
				state.completeReportAt = observedAt;
				foreach (id; state.rowOrder)
				{
					if (id in listed)
						continue;
					auto entry = &state.rows[id];
					changed |= entry.observe(PlanUsageRow.init, stamp, true, false);
					if (entry.newest.at > observedAt)
						order ~= id;
					else
						state.rows.remove(id);
				}
				changed |= order != state.rowOrder;
				state.rowOrder = order;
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
			state.accountLabel = accountLabel_(agent);
			payload = toJson(buildAgentUsageMessage(agent, *state, nowUnix));
		}
		return changed;
	}

	private AgentUsageMessage buildAgentUsageMessage(string agent, ref AgentUsage state, long nowUnix)
	{
		AgentUsageMessage msg;
		msg.agent = agent;
		msg.provider_account_label = state.accountLabel;
		msg.updated_at = state.updatedAt;
		msg.credential_expires_at = state.credentialExpiresAt;
		if (!state.error.isNull)
			msg.error = state.error.get.message;
		foreach (usage; effectiveRows(state, nowUnix))
		{
			auto row = usage.row;
			Nullable!long periodSeconds;
			if (!row.period.isNull)
				periodSeconds = row.period.get.total!"seconds";
			msg.rows ~= AgentUsageRowMessage(row.id, row.label, row.models,
				AgentUsageMeasureMessage(row.measure.kind, row.measure.utilization),
				row.resetsAt, periodSeconds, row.status, usage.observedAtUnix);
		}
		return msg;
	}
}

private bool rolledOver(Nullable!long resetsAt, long nowUnix)
{
	return !resetsAt.isNull && resetsAt.get <= nowUnix;
}

private EffectiveUsageRow[] effectiveRows(ref AgentUsage state, long nowUnix)
{
	EffectiveUsageRow[] rows;
	foreach (id; state.rowOrder)
	{
		auto entry = &state.rows[id];
		auto usage = EffectiveUsageRow(entry.row, entry.newest.unix);
		if (rolledOver(usage.row.resetsAt, nowUnix))
		{
			usage.row.measure.utilization = Nullable!double.init;
			usage.row.status = Nullable!PlanUsageStatus.init;
		}
		rows ~= usage;
	}
	return rows;
}


version (unittest)
{
	import cydo.foundation.json : jsonParse;
	import cydo.domain.usage.claude_usage : ClaudeUsageReport, toPlanUsageReport;
	import cydo.protocol : RateLimitInfo;

	private auto byId(AgentUsageMessage message, string id)
	{
		import std.algorithm : find;
		return message.rows.find!(window => window.id == id)[0];
	}

	private auto wireRow(string payload, string id)
	{
		import std.algorithm : find;
		return parseJSON(payload)["rows"].array.find!(window => window["id"].str == id)[0];
	}
	import std.json : parseJSON;
}

version (unittest)
{
	import cydo.domain.usage.claude_usage : parseClaudeUsageReport;

	private PlanUsageRow testRow(string id, string label, int utilization = -1,
		long reset = 0, Nullable!PlanUsageStatus status = Nullable!PlanUsageStatus.init)
	{
		auto row = PlanUsageRow(id, label);
		if (utilization >= 0)
			row.measure.utilization = utilization;
		if (reset != 0)
			row.resetsAt = reset;
		row.status = status;
		return row;
	}

	private struct TestObservation
	{
		PlanUsageReport report;
		PlanUsageObservation kind;
	}

	private enum push = PlanUsageObservation.push;
}

unittest // An all-null partial cannot create a row.
{
	import core.time : seconds;

	const t = MonoTime.currTime;
	auto empty = toPlanUsageReport(parseClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":null,"resets_at":null}}}`));
	assert(empty.rows.length == 1 && !empty.complete);
	auto complete = PlanUsageReport([testRow("five_hour", "5h", 68)], true);

	foreach (emptyFirst; [true, false])
	{
		auto tracker = new AgentUsageTracker(name => name);
		string payload;
		if (emptyFirst)
		{
			assert(!tracker.applyReport("work", empty, t + 3.seconds, 103, payload));
			assert(payload is null && tracker.snapshotMessages(110).length == 0);
		}
		assert(tracker.applyReport("work", complete, t + 2.seconds, 102, payload));
		if (!emptyFirst)
		{
			assert(!tracker.applyReport("work", empty, t + 3.seconds, 103, payload));
			assert(payload is null);
		}
		auto row = jsonParse!AgentUsageMessage(tracker.snapshotMessages(110)[0]).rows[0];
		assert(row.measure.utilization.get == 68 && row.observed_at == 102);
	}
}

unittest // A complete poll supplies fields omitted by the newer sparse push (64302).
{
	import core.time : seconds;

	const t = MonoTime.currTime;
	auto oldPush = toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"seven_day_opus","utilization":1,"resetsAt":120,"status":"rejected"}`));
	auto complete = toPlanUsageReport(parseClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{"seven_day_opus":{"utilization":20,"resets_at":"1970-01-01T00:05:00Z"},"model_scoped":[]}}`));
	auto newPush = toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"seven_day_opus","utilization":0.63}`));
	assert(complete.complete);

	foreach (latePoll; [false, true])
	{
		auto tracker = new AgentUsageTracker(name => name);
		string payload;
		tracker.applyReport("claude", oldPush, t, 100, payload, push);
		if (!latePoll)
			tracker.applyReport("claude", complete, t + 1.seconds, 101, payload);
		tracker.applyReport("claude", newPush, t + 2.seconds, 102, payload, push);
		if (latePoll)
			tracker.applyReport("claude", complete, t + 1.seconds, 103, payload);
		auto beforeReset = jsonParse!AgentUsageMessage(tracker.snapshotMessages(110)[0]).rows[0];
		auto afterOldReset = jsonParse!AgentUsageMessage(tracker.snapshotMessages(121)[0]).rows[0];
		assert(beforeReset.measure.utilization.get == 63 && beforeReset.resets_at.get == 300
			&& beforeReset.status.isNull && beforeReset.observed_at == 102);
		assert(afterOldReset.measure.utilization.get == 63);
	}
}

unittest // All 8! arrival orders converge to the expected rows and wire order.
{
	import core.time : seconds;
	import std.algorithm : nextPermutation;

	const t = MonoTime.currTime;
	auto fable = testRow("model_scoped:Fable", "Fable weekly", 50, 5000);
	fable.models = ["fable"];
	auto opus = testRow("seven_day_opus", "Opus weekly", 30);
	opus.models = ["opus"];
	auto emptyOpus = opus;
	emptyOpus.measure.utilization.nullify();
	auto warning = Nullable!PlanUsageStatus(PlanUsageStatus.warning);
	auto rejected = Nullable!PlanUsageStatus(PlanUsageStatus.rejected);
	TestObservation[] observations = [
		TestObservation(PlanUsageReport([testRow("five_hour", "5h", 5, 900),
			testRow("seven_day_sonnet", "Sonnet weekly", 10, 900)], true)),
		TestObservation(PlanUsageReport([testRow("five_hour", "5h", 100, 1200, rejected)]), push),
		TestObservation(PlanUsageReport([testRow("seven_day_sonnet", "Sonnet weekly", -1, 0, warning)]), push),
		TestObservation(PlanUsageReport([testRow("five_hour", "5h", 20, 3000),
			testRow("seven_day", "Week", 40, 5000), fable], true)),
		TestObservation(PlanUsageReport([testRow("five_hour", "5h", 63)]), push),
		TestObservation(PlanUsageReport([testRow("five_hour", "5h"), emptyOpus])),
		TestObservation(PlanUsageReport([opus]), push),
		TestObservation(PlanUsageReport([testRow("seven_day", "Week", -1, 6000, warning)]), push),
	];
	auto expected = [
		EffectiveUsageRow(testRow("five_hour", "5h", 63, 3000), 105),
		EffectiveUsageRow(testRow("seven_day", "Week", 40, 6000, warning), 108),
		EffectiveUsageRow(fable, 104),
		EffectiveUsageRow(opus, 107),
	];
	int[] order = [0, 1, 2, 3, 4, 5, 6, 7];
	AgentUsageRowMessage[] expectedWire;
	int permutations;
	do
	{
		auto tracker = new AgentUsageTracker(name => name);
		string payload;
		foreach (index; order)
		{
			auto observation = observations[index];
			tracker.applyReport("work", observation.report, t + (index + 1).seconds,
				101 + index, payload, observation.kind);
		}
		assert(tracker.rowsFor("work", 200) == expected);
		auto wire = jsonParse!AgentUsageMessage(tracker.snapshotMessages(200)[0]).rows;
		if (permutations == 0)
			expectedWire = wire;
		assert(wire == expectedWire);
		++permutations;
	}
	while (nextPermutation(order));
	assert(permutations == 40_320);
}

unittest // A kept unlisted row loses older fields.
{
	import core.time : seconds;

	const t = MonoTime.currTime;
	auto reset = PlanUsageReport([testRow("seven_day_opus", "Opus weekly", -1, 900)]);
	auto utilized = PlanUsageReport([testRow("seven_day_opus", "Opus weekly", 30)]);
	auto complete = PlanUsageReport([testRow("five_hour", "5h", 68)], true);
	auto reports = [reset, complete, utilized];
	foreach (order; [[0, 2, 1], [1, 0, 2]])
	{
		auto tracker = new AgentUsageTracker(name => name);
		string payload;
		foreach (index; order)
			tracker.applyReport("work", reports[index], t + index.seconds, 100 + index, payload);
		auto found = tracker.rowsFor("work", 110)[1];
		assert(found == EffectiveUsageRow(utilized.rows[0], 102));
	}
}

unittest // Epsilon suppression advances the utilization register.
{
	import core.time : seconds;

	const t = MonoTime.currTime;
	auto tracker = new AgentUsageTracker(name => name);
	string payload;
	auto report = PlanUsageReport([testRow("five_hour", "5h", 42)]);
	assert(tracker.applyReport("work", report, t, 100, payload, push));
	report.rows[0].measure.utilization = 42.00005;
	assert(!tracker.applyReport("work", report, t + 2.seconds, 102, payload, push));
	assert(payload is null);
	report.rows[0].measure.utilization = 50;
	assert(!tracker.applyReport("work", report, t + 1.seconds, 103, payload));
	assert(payload is null);
	auto row = tracker.rowsFor("work", 110)[0];
	assert(row.row.measure.utilization.get == 42 && row.observedAtUnix == 102);
}

unittest // Observation age follows the newest field, even when wall-clock order differs.
{
	import core.time : seconds;

	const t = MonoTime.currTime;
	auto tracker = new AgentUsageTracker(name => name);
	string payload;
	auto complete = PlanUsageReport([testRow("five_hour", "5h", 42)], true);
	auto status = PlanUsageReport([testRow("five_hour", "5h", -1, 0,
		Nullable!PlanUsageStatus(PlanUsageStatus.warning))]);
	assert(tracker.applyReport("work", complete, t, 101, payload));
	assert(tracker.applyReport("work", status, t + 2.seconds, 102, payload, push));
	auto row = jsonParse!AgentUsageMessage(payload).rows[0];
	assert(row.measure.utilization.get == 42 && row.observed_at == 102);
	complete.rows[0].measure.utilization = 50;
	assert(tracker.applyReport("work", complete, t + 1.seconds, 103, payload));
	row = jsonParse!AgentUsageMessage(payload).rows[0];
	assert(row.measure.utilization.get == 50 && row.observed_at == 102);
	assert(row.status.get == PlanUsageStatus.warning);
}

unittest // A stale rollover observation cannot clear a newer reset.
{
	import core.time : seconds;

	const t = MonoTime.currTime;
	auto tracker = new AgentUsageTracker(name => name);
	string payload;
	auto reset = PlanUsageReport([testRow("five_hour", "5h", 42, 102)]);
	auto status = PlanUsageReport([testRow("five_hour", "5h", -1, 0,
		Nullable!PlanUsageStatus(PlanUsageStatus.warning))]);
	assert(tracker.applyReport("work", reset, t + 1.seconds, 101, payload, push));
	assert(tracker.applyReport("work", status, t, 103, payload, push));
	auto active = tracker.rowsFor("work", 101)[0];
	assert(active.row.status.get == PlanUsageStatus.warning && active.observedAtUnix == 101);
	auto expired = tracker.rowsFor("work", 103)[0];
	assert(expired.row.resetsAt.get == 102 && expired.row.measure.utilization.isNull
		&& expired.row.status.isNull);
}

unittest
{
	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker(name => name);
	const receivedAt = MonoTime.currTime;
	string payload;

	assert(tracker.applyReport("claude", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.42,"resetsAt":1000,"status":"allowed"}`)),
		receivedAt, nowUnix, payload));
	auto msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").measure.utilization.get == 42);

	assert(tracker.applyReport("claude", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"seven_day","utilization":0.715}`)), receivedAt, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").measure.utilization.get == 42);
	assert(byId(msg, "seven_day").measure.utilization.get == 71.5);

	assert(tracker.applyReport("claude", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","resetsAt":2000,"status":"allowed_warning"}`)),
		receivedAt, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").measure.utilization.get == 42);
	assert(byId(msg, "five_hour").resets_at.get == 2000);
	assert(byId(msg, "five_hour").status.get == PlanUsageStatus.warning);

	assert(tracker.applyReport("claude", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"seven_day","status":"allowed"}`)), receivedAt, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "seven_day").measure.utilization.get == 71.5);
	assert(byId(msg, "seven_day").status.get == PlanUsageStatus.allowed);

}

unittest
{
	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker(name => name);
	const receivedAt = MonoTime.currTime;
	string payload;
	assert(tracker.snapshotMessages(nowUnix).length == 0);

	assert(tracker.applyReport("personal", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.2,"status":"allowed"}`)),
		receivedAt, nowUnix, payload));
	auto msg = jsonParse!AgentUsageMessage(payload);
	assert(msg.agent == "personal");
	assert(byId(msg, "five_hour").measure.utilization.get == 20);

	assert(tracker.applyReport("work", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.8}`)), receivedAt, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(msg.agent == "work");
	assert(byId(msg, "five_hour").measure.utilization.get == 80);
	assert(byId(msg, "five_hour").status.isNull);

	auto snapshots = tracker.snapshotMessages(nowUnix);
	assert(snapshots.length == 2);
	AgentUsageMessage[string] byAgent;
	foreach (snapshot; snapshots)
	{
		msg = jsonParse!AgentUsageMessage(snapshot);
		byAgent[msg.agent] = msg;
	}
	assert(byId(byAgent["personal"], "five_hour").measure.utilization.get == 20);
	assert(byId(byAgent["personal"], "five_hour").status.get == PlanUsageStatus.allowed);
	assert(byId(byAgent["work"], "five_hour").measure.utilization.get == 80);
}

unittest
{
	import core.time : seconds;

	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker(name => name);
	const earlier = MonoTime.currTime;
	const later = earlier + 1.seconds;
	string payload;
	auto newest = jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.8}`);
	auto stale = jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.2}`);

	assert(tracker.applyReport("personal", toPlanUsageReport(newest), later, nowUnix, payload));
	assert(!tracker.applyReport("personal", toPlanUsageReport(stale), earlier, nowUnix, payload));
	assert(tracker.applyReport("work", toPlanUsageReport(stale), earlier, nowUnix, payload));

	stale.rateLimitType = "seven_day";
	assert(tracker.applyReport("personal", toPlanUsageReport(stale), earlier, nowUnix, payload));
	auto msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").measure.utilization.get == 80);
	assert(byId(msg, "seven_day").measure.utilization.get == 20);

	assert(!tracker.applyReport("personal", toPlanUsageReport(newest), later + 1.seconds, nowUnix, payload));
	stale.rateLimitType = "five_hour";
	assert(!tracker.applyReport("personal", toPlanUsageReport(stale), later, nowUnix, payload));
}

unittest
{
	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker(name => name);
	string payload;
	enum expiry = "2026-11-12T12:31:33Z";
	enum updatedExpiry = "2026-11-13T12:31:33Z";

	assert(!tracker.applyReport("work", PlanUsageReport(null, false, ""), MonoTime.init, nowUnix, payload));
	assert(tracker.snapshotMessages(nowUnix).length == 0);
	assert(tracker.applyReport("personal", PlanUsageReport(null, false, expiry), MonoTime.init, nowUnix, payload));
	auto msg = jsonParse!AgentUsageMessage(payload);
	assert(msg.agent == "personal");
	assert(msg.rows.length == 0);
	assert(msg.credential_expires_at == expiry);
	assert(!tracker.applyReport("personal", PlanUsageReport(null, false, expiry), MonoTime.init, nowUnix, payload));

	assert(tracker.applyReport("work", PlanUsageReport(null, false, expiry), MonoTime.init, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(msg.agent == "work");
	assert(msg.credential_expires_at == expiry);
	assert(tracker.applyReport("personal", PlanUsageReport(null, false, updatedExpiry), MonoTime.init, nowUnix, payload));
	assert(!tracker.applyReport("personal", PlanUsageReport(null, false, ""), MonoTime.init, nowUnix, payload));

	auto snapshots = tracker.snapshotMessages(nowUnix);
	assert(snapshots.length == 2);
	string[string] expiryByAgent;
	foreach (snapshot; snapshots)
	{
		msg = jsonParse!AgentUsageMessage(snapshot);
		expiryByAgent[msg.agent] = msg.credential_expires_at;
	}
	assert(expiryByAgent["personal"] == updatedExpiry);
	assert(expiryByAgent["work"] == expiry);
}

unittest // An older partial fills fields the newer push did not carry.
{
	import core.time : seconds;

	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker(name => name);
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
	assert(byId(msg, "five_hour").measure.utilization.get == 42);
	assert(byId(msg, "five_hour").resets_at.get == 1_795_737_600);
	assert(byId(msg, "five_hour").status.get == PlanUsageStatus.allowed);
	assert(byId(msg, "seven_day").measure.utilization.get == 100);
	assert(byId(msg, "seven_day").resets_at.get == 1_795_737_600);

	assert(tracker.applyReport("work", toPlanUsageReport(report), t3, nowUnix, payload));
	msg = jsonParse!AgentUsageMessage(payload);
	assert(byId(msg, "five_hour").measure.utilization.get == 0.5);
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
	assert(byId(msg, "five_hour").measure.utilization.get == 10);
	assert("resets_at" !in wireRow(payload, "five_hour"));
}

unittest
{
	import core.time : seconds;

	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker(name => name);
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
	assert(modelReport.rows[$ - 1].id == "model_scoped:Fable");
	modelReport.rows[$ - 1].status = PlanUsageStatus.warning;
	assert(tracker.applyReport("work", modelReport, t1, nowUnix, payload));
	auto msg = jsonParse!AgentUsageMessage(payload);
	assert(msg.rows.length == 1);
	assert(byId(msg, "model_scoped:Fable").label == "Fable weekly");
	assert(byId(msg, "model_scoped:Fable").measure.utilization.get == 42.5);
	assert(byId(msg, "model_scoped:Fable").resets_at.get == 1_795_737_600);
	assert(byId(msg, "model_scoped:Fable").status.get == PlanUsageStatus.warning);

	assert(tracker.nextRollover(nowUnix).get == 1_795_737_600);
	auto rolledOver = tracker.rolloverMessages(1_795_737_600, 1_795_737_600);
	assert(rolledOver == tracker.snapshotMessages(1_795_737_600));
	auto rolledOverModel = wireRow(rolledOver[0], "model_scoped:Fable");
	assert(rolledOverModel["resets_at"].integer == 1_795_737_600);
	assert("utilization" !in rolledOverModel["measure"]);
	assert("status" !in rolledOverModel);

	assert(!tracker.applyReport("work", toPlanUsageReport(jsonParse!ClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{}}`)), t2, nowUnix, payload));
	assert(jsonParse!AgentUsageMessage(tracker.snapshotMessages(nowUnix)[0]).rows.length == 1);

	auto empty = jsonParse!ClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{"model_scoped":[]}}`);
	assert(tracker.applyReport("work", toPlanUsageReport(empty), t2, nowUnix, payload));
	assert(jsonParse!AgentUsageMessage(payload).rows.length == 0);
	assert(!tracker.applyReport("work", toPlanUsageReport(fable), t1, nowUnix, payload));
	assert(tracker.applyReport("work", toPlanUsageReport(fable), t2, nowUnix, payload));
}

unittest
{
	enum nowUnix = 100;
	auto tracker = new AgentUsageTracker(name => name);
	const receivedAt = MonoTime.currTime;
	string payload;
	RateLimitInfo warning;
	warning.rateLimitType = "five_hour";
	warning.utilization = 0.94;
	warning.resetsAt = nowUnix + 3600;
	warning.status = "allowed_warning";
	assert(tracker.applyReport("claude", toPlanUsageReport(warning), receivedAt, nowUnix, payload));

	const afterReset = nowUnix + 3601;
	auto expired = wireRow(tracker.snapshotMessages(afterReset)[0], "five_hour");
	assert("utilization" !in expired["measure"]);
	assert("status" !in expired);
	assert(expired["resets_at"] == wireRow(payload, "five_hour")["resets_at"]);
}

unittest
{
	import core.time : seconds;

	enum nowUnix = 10_000;
	auto tracker = new AgentUsageTracker(name => name);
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
	assert("utilization" !in wireRow(snapshots[0], "five_hour")["measure"]);
	assert(window.resets_at.get == allowed.resetsAt);
	assert(window.status.get == PlanUsageStatus.allowed);
}

unittest
{
	import core.time : seconds;
	import cydo.domain.usage.claude_usage : parseClaudeUsageReport;

	auto tracker = new AgentUsageTracker(name => name);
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
	assert(message["rows"].array.length == 2, payload);
	auto row = wireRow(payload, "model_scoped:Fable");
	assert("utilization" !in row["measure"] && "resets_at" !in row, payload);
	auto account = byId(jsonParse!AgentUsageMessage(payload), "five_hour");
	assert(account.measure.utilization.get == 30);
	assert(account.resets_at.isNull);
}

unittest
{
	auto tracker = new AgentUsageTracker(name => name);
	string payload;
	assert(tracker.applyReport("personal", toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.42,"resetsAt":120.75,"status":"allowed"}`)),
		MonoTime(1), 100, payload));

	assert(tracker.nextRollover(120).get == 121);
	auto active = byId(jsonParse!AgentUsageMessage(tracker.snapshotMessages(120)[0]), "five_hour");
	assert(active.measure.utilization.get == 42);
	assert(active.status.get == PlanUsageStatus.allowed);
	assert(active.resets_at.get == 121);

	auto expired = wireRow(tracker.snapshotMessages(121)[0], "five_hour");
	assert("utilization" !in expired["measure"] && "status" !in expired);
	assert(expired["resets_at"].integer == 121);
	assert(tracker.nextRollover(121).isNull);
}

unittest
{
	import core.time : seconds;

	auto tracker = new AgentUsageTracker(name => name);
	auto firstTime = MonoTime.currTime;
	string payload;
	auto lower = PlanUsageRow("model_scoped:fable", "fable");
	auto upper = PlanUsageRow("model_scoped:Fable", "Fable");
	upper.measure.utilization = 42;
	upper.resetsAt = 200;
	upper.status = PlanUsageStatus.warning;
	assert(tracker.applyReport("work", PlanUsageReport([lower, upper], true), firstTime, 100, payload));

	upper = PlanUsageRow(upper.id, upper.label);
	assert(tracker.applyReport("work", PlanUsageReport([lower, upper], true),
		firstTime + 1.seconds, 101, payload));
	auto message = jsonParse!AgentUsageMessage(payload);
	assert(message.rows.length == 2, payload);
	assert(message.rows[0].id == lower.id && message.rows[1].id == upper.id, payload);
	auto surviving = message.rows[1];
	assert(surviving.measure.utilization.isNull && surviving.resets_at.isNull && surviving.status.isNull, payload);
}

unittest
{
	import core.time : seconds;

	auto tracker = new AgentUsageTracker(name => name);
	auto firstTime = MonoTime.currTime;
	string payload;
	auto lower = PlanUsageRow("model_scoped:fable", "fable");
	auto upper = PlanUsageRow("model_scoped:Fable", "Fable");
	assert(tracker.applyReport("work", PlanUsageReport([upper, lower], true), firstTime, 100, payload));

	assert(tracker.applyReport("work", PlanUsageReport([lower, upper], true),
		firstTime + 1.seconds, 101, payload));
	auto message = jsonParse!AgentUsageMessage(payload);
	assert(message.rows.length == 2, payload);
	assert(message.rows[0].id == lower.id && message.rows[1].id == upper.id, payload);
}

unittest
{
	import core.time : seconds;

	auto tracker = new AgentUsageTracker(name => name);
	auto firstTime = MonoTime.currTime;
	string payload;
	auto window = PlanUsageRow("five_hour", "5h");
	window.measure.utilization = 42;
	auto report = PlanUsageReport([window]);
	assert(tracker.applyReport("work", report, firstTime, 100, payload, PlanUsageObservation.push));
	auto initial = jsonParse!AgentUsageMessage(payload);

	report.rows[0].measure.utilization = 42.00005;
	assert(!tracker.applyReport("work", report, firstTime + 1.seconds, 101, payload, PlanUsageObservation.push));
	assert(payload.length == 0);
	auto snapshot = jsonParse!AgentUsageMessage(tracker.snapshotMessages(101)[0]);
	assert(byId(snapshot, window.id).measure.utilization.get == 42);
	assert(snapshot.updated_at == initial.updated_at);

	assert(tracker.applyReport("work", report, firstTime + 2.seconds, 102, payload));
	auto polled = jsonParse!AgentUsageMessage(payload);
	assert(byId(polled, window.id).measure.utilization.get == 42.00005);
	assert(polled.updated_at == 102);
}

unittest // Allocation sees effective rows and their original wall-clock observation times.
{
	auto tracker = new AgentUsageTracker(name => name);
	assert(tracker.rowsFor("unknown", 100).length == 0);
	auto fiveHour = PlanUsageRow(id: "five_hour", label: "5h");
	fiveHour.measure.utilization = 80;
	fiveHour.resetsAt = 200;
	fiveHour.status = PlanUsageStatus.rejected;
	auto weekly = PlanUsageRow(id: "seven_day", label: "Week");
	weekly.measure.utilization = 10;
	string payload;
	tracker.applyReport("a", PlanUsageReport([fiveHour, weekly]), MonoTime.currTime, 100, payload);
	fiveHour.measure.utilization = 10;
	tracker.applyReport("b", PlanUsageReport([fiveHour]), MonoTime.currTime, 110, payload);

	auto before = tracker.rowsFor("a", 199);
	assert(before[0].row.id == "five_hour" && before[1].row.id == "seven_day");
	assert(before[0].row.measure.utilization.get == 80 && before[0].row.status.get == PlanUsageStatus.rejected);
	assert(before[0].observedAtUnix == 100 && before[1].observedAtUnix == 100);
	auto after = tracker.rowsFor("a", 200)[0];
	assert(after.row.measure.utilization.isNull && after.row.status.isNull);
	assert(after.row.resetsAt.get == 200 && after.observedAtUnix == 100);
	auto other = tracker.rowsFor("b", 199)[0];
	assert(other.row.measure.utilization.get == 10 && other.observedAtUnix == 110);
}

unittest // Complete reports remove omitted rows, preserve newer observations and set the order.
{
	import core.time : seconds;
	import std.algorithm : map, equal;

	auto tracker = new AgentUsageTracker(name => name);
	const t = MonoTime.currTime;
	string payload;
	auto fiveHour = PlanUsageRow(id: "five_hour", label: "5h");
	auto week = PlanUsageRow(id: "seven_day", label: "Week");
	auto opus = PlanUsageRow(id: "seven_day_opus", label: "Opus weekly");
	opus.models = ["opus"];
	auto sonnet = PlanUsageRow(id: "seven_day_sonnet", label: "Sonnet weekly");
	sonnet.models = ["sonnet"];
	sonnet.measure.utilization = 10;

	assert(tracker.applyReport("work", PlanUsageReport([fiveHour, week, opus], true), t, 100, payload));
	assert(tracker.applyReport("work", PlanUsageReport([sonnet]), t + 3.seconds, 103, payload));
	assert(tracker.applyReport("work", PlanUsageReport([opus, week], true), t + 2.seconds, 102, payload));
	assert(equal(jsonParse!AgentUsageMessage(payload).rows.map!(row => row.id),
		[opus.id, week.id, sonnet.id]));

	fiveHour.measure.utilization = 20;
	opus.measure.utilization = 30;
	assert(!tracker.applyReport("work", PlanUsageReport([fiveHour, opus]), t + 1.seconds, 104, payload));
	auto rows = tracker.rowsFor("work", 104);
	assert(equal(rows.map!(usage => usage.row.id), [opus.id, week.id, sonnet.id]));
	assert(rows[0].row.measure.utilization.isNull);
}

unittest // Only a complete report replaces row metadata.
{
	import core.time : hours, seconds;

	auto tracker = new AgentUsageTracker(name => name);
	const t = MonoTime.currTime;
	string payload;
	auto original = PlanUsageRow(id: "opaque", label: "Original");
	original.models = ["opus"];
	original.period = 5.hours;
	original.measure.utilization = 20;
	auto updated = PlanUsageRow(id: "opaque", label: "Updated");
	updated.models = ["sonnet"];
	updated.period = 7.hours;
	updated.measure.utilization = 40;
	auto other = PlanUsageRow(id: "other", label: "Other");

	assert(tracker.applyReport("work", PlanUsageReport([original, other], true), t, 100, payload));
	assert(tracker.applyReport("work", PlanUsageReport([updated]), t + 1.seconds, 101, payload));
	auto partial = jsonParse!AgentUsageMessage(payload).rows;
	assert(partial.length == 2 && partial[1].id == other.id);
	assert(partial[0].label == original.label && partial[0].models == original.models);
	assert(partial[0].period_seconds.get == 18_000 && partial[0].measure.utilization.get == 40);

	assert(tracker.applyReport("work", PlanUsageReport([updated], true), t + 2.seconds, 102, payload));
	auto complete = jsonParse!AgentUsageMessage(payload).rows;
	assert(complete.length == 1 && complete[0].id == original.id);
	assert(complete[0].label == updated.label && complete[0].models == updated.models);
	assert(complete[0].period_seconds.get == 25_200 && complete[0].measure.utilization.get == 40);
}

unittest // An all-null Claude poll after rollover leaves the reset and timestamps intact.
{
	import core.time : seconds;
	import cydo.domain.usage.claude_usage : parseClaudeUsageReport;

	auto tracker = new AgentUsageTracker(name => name);
	const t = MonoTime.currTime;
	string payload;
	auto known = toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.68,"resetsAt":102,"status":"allowed"}`));
	auto emptyPatch = toPlanUsageReport(parseClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":null,"resets_at":null}}}`));

	assert(tracker.applyReport("work", known, t, 100, payload));
	assert(!tracker.applyReport("work", emptyPatch, t + 3.seconds, 103, payload));
	auto snapshot = jsonParse!AgentUsageMessage(tracker.snapshotMessages(103)[0]);
	auto row = byId(snapshot, "five_hour");
	assert(snapshot.updated_at == 100 && row.observed_at == 100);
	assert(row.resets_at.get == 102);
	assert(row.measure.utilization.isNull && row.status.isNull);
}

unittest // An all-null Claude poll does not keep an omitted row in a complete report.
{
	import core.time : seconds;
	import cydo.domain.usage.claude_usage : parseClaudeUsageReport;

	auto tracker = new AgentUsageTracker(name => name);
	const t = MonoTime.currTime;
	string payload;
	auto known = toPlanUsageReport(parseClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":68,"resets_at":null},"model_scoped":[]}}`));
	auto emptyPatch = toPlanUsageReport(parseClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":null,"resets_at":null}}}`));
	auto omission = toPlanUsageReport(parseClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{"model_scoped":[]}}`));

	assert(tracker.applyReport("work", known, t, 100, payload));
	assert(!tracker.applyReport("work", emptyPatch, t + 3.seconds, 103, payload));
	assert(tracker.applyReport("work", omission, t + 2.seconds, 104, payload));
	assert(jsonParse!AgentUsageMessage(payload).rows.length == 0);
}

unittest // A late complete report supplies metadata for a newer partial observation.
{
	import core.time : hours, seconds;

	auto tracker = new AgentUsageTracker(name => name);
	const t = MonoTime.currTime;
	string payload;
	auto push = PlanUsageRow(id: "limit", label: "Limit");
	push.measure.utilization = 95;
	push.resetsAt = 300;
	push.status = PlanUsageStatus.warning;
	auto poll = PlanUsageRow(id: push.id, label: "Fable weekly");
	poll.models = ["fable"];
	poll.period = 7.hours;
	poll.measure.utilization = 30;
	poll.resetsAt = 200;

	assert(tracker.applyReport("work", PlanUsageReport([push]), t + 3.seconds, 103, payload,
		PlanUsageObservation.push));
	assert(tracker.applyReport("work", PlanUsageReport([poll], true), t + 2.seconds, 104, payload));
	auto row = byId(jsonParse!AgentUsageMessage(payload), push.id);
	assert(row.label == poll.label && row.models == poll.models && row.period_seconds.get == 25_200);
	assert(row.measure.utilization.get == 95 && row.resets_at.get == 300);
	assert(row.status.get == PlanUsageStatus.warning && row.observed_at == 103);
}
