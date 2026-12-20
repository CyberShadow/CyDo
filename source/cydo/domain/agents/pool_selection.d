module cydo.domain.agents.pool_selection;

import cydo.protocol : PoolStrategy;

import core.time : hours, days;

import djinja.ast.node : TemplateNode;
import uninode.node : UniNode;

import std.conv : to;
import std.datetime : SysTime;
import std.exception : enforce;
import std.format : format;
import std.math : isFinite;
import std.string : strip;
import std.typecons : Nullable;

import cydo.domain.usage.plan_usage : PlanUsageRow, PlanUsageStatus;
import cydo.domain.usage.tracker : EffectiveUsageRow;
import cydo.foundation.text.template_functions : TemplateHelpers, loadTemplate, parseTemplateOverride, renderStrictTemplate;
import cydo.runtime.config : AgentDriver, AgentsConfig;

struct MemberFacts
{
	string member;
	string driver;
	Nullable!long lastUsedStdTime;
	string modelClass, model;
	EffectiveUsageRow[] rows;
}

class PoolScoreError : Exception
{
	this(string message)
	{
		super(message);
	}
}

final class PoolAllocator
{
	private size_t[string] cursors_;
	private const(string)[][string] members_;
	private TemplateNode[string] formulas_;

	struct PreparedConfig
	{
		private PoolStrategy[string] strategies;
		private const(string)[][string] members;
		private TemplateNode[string] formulas;
	}

	static PreparedConfig prepare(const ref AgentsConfig agents, long nowUnix)
	{
		PreparedConfig prepared;
		auto knownNames = scoreNames();
		foreach (name, ref pool; agents.pools)
		{
			auto spec = pool.pool;
			prepared.members[name] = spec.members;
			prepared.strategies[name] = spec.strategy;
			if (spec.strategy != PoolStrategy.score)
				continue;
			try
			{
				auto formula = loadTemplate(spec.score_formula.value);
				auto parsed = parseTemplateOverride(formula);
				parsed.validateNames(knownNames, TemplateHelpers.common);
				foreach (member; agents.leaves(name))
				{
					const driver = agents.runnable[member].driver.value;
					foreach (rows; trialRows(nowUnix))
					{
						auto facts = MemberFacts(member: member, driver: driver.to!string, rows: rows);
						evaluate(formula, facts, nowUnix);
						facts.lastUsedStdTime = SysTime.fromUnixTime(nowUnix - 60).stdTime;
						evaluate(formula, facts, nowUnix);
					}
				}
				prepared.formulas[name] = formula;
			}
			catch (Exception e)
				throw new Exception(format!"agents[%s].pool.score_formula: %s"(name, e.msg));
		}
		return prepared;
	}

	void commit(PreparedConfig prepared)
	{
		size_t[string] cursors;
		foreach (name, strategy; prepared.strategies)
			if (strategy == PoolStrategy.round_robin)
				cursors[name] = members_.get(name, null) == prepared.members[name]
					? cursors_.get(name, 0) : 0;
		cursors_ = cursors;
		members_ = prepared.members;
		formulas_ = prepared.formulas;
	}

	string allocate(string pool, scope MemberFacts delegate(string member) facts, long nowUnix,
		scope void delegate(ref MemberFacts) populateScoreFacts = null)
	{
		struct CachedFacts
		{
			MemberFacts value;
			bool scored;
		}
		CachedFacts[string] cache;
		MemberFacts factsFor(string leaf, bool scoring)
		{
			auto cached = &cache.require(leaf, CachedFacts(facts(leaf)));
			if (scoring && populateScoreFacts !is null && !cached.scored)
			{
				populateScoreFacts(cached.value);
				cached.scored = true;
			}
			return cached.value;
		}

		Candidate[string] previews;
		auto chosen = candidate(pool, previews, &factsFor, nowUnix);
		foreach (name; chosen.advance)
			cursors_[name]++;
		return chosen.leaf;
	}

	private struct Candidate
	{
		string leaf;
		string[] advance;
	}

	private Candidate candidate(string pool, ref Candidate[string] previews,
		scope MemberFacts delegate(string, bool) facts, long nowUnix)
	{
		if (auto cached = pool in previews)
			return *cached;
		auto chosen = preview(pool, previews, facts, nowUnix);
		previews[pool] = chosen;
		return chosen;
	}

	private Candidate preview(string pool, ref Candidate[string] previews,
		scope MemberFacts delegate(string, bool) facts, long nowUnix)
	{
		auto members = members_[pool];
		Candidate of(string member)
		{
			return member in members_ ? candidate(member, previews, facts, nowUnix) : Candidate(member);
		}

		if (auto cursor = pool in cursors_)
		{
			auto chosen = of(members[*cursor % members.length]);
			chosen.advance ~= pool;
			return chosen;
		}

		Candidate winner;
		if (auto formula = pool in formulas_)
		{
			double best = -double.infinity;
			foreach (member; members)
			{
				auto preview = of(member);
				auto context = facts(preview.leaf, true);
				double score;
				try
					score = evaluate(*formula, context, nowUnix);
				catch (Exception e)
					throw new PoolScoreError(format!"Pool %s: score_formula failed for member %s: %s"(pool, preview.leaf, e.msg));
				if (score > best)
				{
					winner = preview;
					best = score;
				}
			}
		}
		else
		{
			long oldest = long.max;
			foreach (member; members)
			{
				auto preview = of(member);
				auto lastUsedStdTime = facts(preview.leaf, false).lastUsedStdTime;
				if (lastUsedStdTime.isNull)
					return preview;
				if (winner.leaf is null || lastUsedStdTime.get < oldest)
				{
					winner = preview;
					oldest = lastUsedStdTime.get;
				}
			}
		}
		return winner;
	}
}

private const(bool[string]) scoreNames()
{
	return ["member": true, "driver": true, "model_class": true, "model": true,
		"now": true, "last_used": true, "rows": true];
}

private EffectiveUsageRow[][] trialRows(long nowUnix)
{
	auto unknown = PlanUsageRow(id: "unknown", label: "Unknown");
	auto fiveHour = PlanUsageRow(id: "five_hour", label: "5h");
	fiveHour.period = 5.hours;
	fiveHour.measure.utilization = 50;
	fiveHour.resetsAt = nowUnix + 3600;
	fiveHour.status = PlanUsageStatus.allowed;
	auto week = PlanUsageRow(id: "seven_day", label: "Week");
	week.period = 7.days;
	week.measure.utilization = 25;
	week.resetsAt = nowUnix + 86400;
	week.status = PlanUsageStatus.warning;
	auto fable = PlanUsageRow(id: "model_scoped:Fable", label: "Fable weekly");
	fable.models = ["fable"];
	fable.measure.utilization = 99;
	fable.status = PlanUsageStatus.rejected;
	return [
		[],
		[EffectiveUsageRow(unknown, nowUnix)],
		[EffectiveUsageRow(fiveHour, nowUnix), EffectiveUsageRow(week, nowUnix), EffectiveUsageRow(fable, nowUnix)],
	];
}

private double evaluate(TemplateNode formula, MemberFacts facts, long nowUnix)
{
	UniNode[] rows;
	foreach (ref usage; facts.rows)
	{
		auto row = usage.row;
		auto utilization = row.measure.utilization;
		rows ~= UniNode([
			"id": UniNode(row.id),
			"label": UniNode(row.label),
			"kind": UniNode(row.measure.kind.to!string),
			"utilization": nullableNode(utilization),
			"headroom": utilization.isNull ? UniNode.init : UniNode(100 - utilization.get),
			"resets_at": nullableNode(row.resetsAt),
			"period": row.period.isNull ? UniNode.init : UniNode(row.period.get.total!"seconds"),
			"observed_age": UniNode(nowUnix - usage.observedAtUnix),
			"status": UniNode(row.status.isNull ? "unknown" : row.status.get.to!string),
		]);
	}

	auto data = UniNode([
		"member": UniNode(facts.member),
		"driver": UniNode(facts.driver),
		"model_class": UniNode(facts.modelClass),
		"model": UniNode(facts.model),
		"now": UniNode(nowUnix),
		"last_used": facts.lastUsedStdTime.isNull ? UniNode.init
			: UniNode(SysTime(facts.lastUsedStdTime.get).toUnixTime),
		"rows": UniNode(rows),
	]);
	const score = renderStrictTemplate(formula, data, null, TemplateHelpers.common,
		checkEvaluatedNames: false).strip.to!double;
	enforce(isFinite(score), "score must be finite");
	return score;
}

private UniNode nullableNode(T)(Nullable!T value)
{
	return value.isNull ? UniNode.init : UniNode(value.get);
}

version (unittest) private enum accountScoreExample = q"EOS
{%- set ns = namespace(headroom=100, blocked=now) -%}
{%- for r in rows -%}
  {%- set h = 0 if r.status == 'rejected' else r.headroom | default(100) -%}
  {%- set ns.headroom = min(ns.headroom, h) -%}
  {%- if h <= 0 -%}{%- set ns.blocked = max(ns.blocked, r.resets_at | default(now + 604800)) -%}{%- endif -%}
{%- endfor -%}
{{ ns.headroom if ns.headroom > 0 else now - ns.blocked }}
EOS";

version (unittest) private AgentsConfig allocatorTestConfig(PoolStrategy strategy,
	string[] members = ["a", "b"], string formula = null)
{
	import cydo.runtime.config : AgentConfig, AgentPoolConfig, PoolSpec;

	AgentsConfig agents;
	foreach (name; ["a", "b", "c"])
	{
		AgentConfig agent;
		agent.driver.value = AgentDriver.claude;
		agents.runnable[name] = agent;
	}
	PoolSpec spec;
	spec.members = members;
	spec.strategy = strategy;
	spec.score_formula.value = formula;
	agents.pools["pool"] = AgentPoolConfig(null, spec);
	return agents;
}

unittest // Round-robin advances on allocation and restarts at the first member.
{
	auto agents = allocatorTestConfig(PoolStrategy.round_robin);
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, 1000));
	assert(allocator.allocate("pool", null, 1000) == "a");
	assert(allocator.allocate("pool", null, 1000) == "b");
	assert(allocator.allocate("pool", null, 1000) == "a");

	auto restarted = new PoolAllocator;
	restarted.commit(restarted.prepare(agents, 1000));
	assert(restarted.allocate("pool", null, 1000) == "a");
}

unittest // Prepared configuration leaves the live cursor, membership and formula intact.
{
	auto agents = allocatorTestConfig(PoolStrategy.round_robin);
	auto score = allocatorTestConfig(PoolStrategy.score, ["a", "b"], "{{ 1 if member == 'b' else 0 }}");
	agents.pools["score"] = score.pools["pool"];
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, 1000));
	assert(allocator.allocate("pool", null, 1000) == "a");

	auto candidate = allocatorTestConfig(PoolStrategy.round_robin, ["c", "a"]);
	score = allocatorTestConfig(PoolStrategy.score, ["a", "b"], "{{ 1 if member == 'a' else 0 }}");
	candidate.pools["score"] = score.pools["pool"];
	auto prepared = allocator.prepare(candidate, 1000);
	assert(allocator.allocate("pool", null, 1000) == "b");
	assert(allocator.allocate("pool", null, 1000) == "a");
	assert(allocator.allocate("score", name => MemberFacts(name), 1000) == "b");
	allocator.commit(prepared);
	assert(allocator.allocate("pool", null, 1000) == "c");
	assert(allocator.allocate("score", name => MemberFacts(name), 1000) == "a");
}

unittest // Identical members retain the cursor, while reordering and removal reset it.
{
	auto agents = allocatorTestConfig(PoolStrategy.round_robin);
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, 1000));
	assert(allocator.allocate("pool", null, 1000) == "a");
	allocator.commit(allocator.prepare(agents, 1000));
	assert(allocator.allocate("pool", null, 1000) == "b");

	assert(allocator.allocate("pool", null, 1000) == "a");
	agents = allocatorTestConfig(PoolStrategy.round_robin, ["b", "a"]);
	allocator.commit(allocator.prepare(agents, 1000));
	assert(allocator.allocate("pool", null, 1000) == "b");

	AgentsConfig empty;
	allocator.commit(allocator.prepare(empty, 1000));
	allocator.commit(allocator.prepare(agents, 1000));
	assert(allocator.allocate("pool", null, 1000) == "b");
}

unittest // Least recently used prefers unused members, then older use, then member order.
{
	auto agents = allocatorTestConfig(PoolStrategy.least_recently_used);
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, 1000));
	Nullable!long[string] lastUsedStdTime;
	MemberFacts facts(string member)
	{
		MemberFacts result;
		result.lastUsedStdTime = lastUsedStdTime.get(member, Nullable!long.init);
		return result;
	}

	lastUsedStdTime["a"] = 20;
	assert(allocator.allocate("pool", &facts, 1000) == "b");
	lastUsedStdTime["b"] = 10;
	assert(allocator.allocate("pool", &facts, 1000) == "b");
	lastUsedStdTime["b"] = 20;
	assert(allocator.allocate("pool", &facts, 1000) == "a");

	// Both members are warm and both allocations fall within one Unix second.
	const second = SysTime.fromUnixTime(1000).stdTime;
	lastUsedStdTime["a"] = second + 1;
	lastUsedStdTime["b"] = second + 1;
	auto first = allocator.allocate("pool", &facts, 1000);
	assert(first == "a");
	lastUsedStdTime[first] = second + 2;
	assert(allocator.allocate("pool", &facts, 1000) == "b");
}

unittest // The config template's example formula scores the lowest headroom and the last blocking reset.
{
	enum now = 1000L;
	auto formula = loadTemplate(accountScoreExample);
	auto facts = MemberFacts("a");
	auto fiveHour = PlanUsageRow(id: "five_hour", label: "5h");
	fiveHour.measure.utilization = 75;
	auto week = PlanUsageRow(id: "seven_day", label: "Week");
	week.measure.utilization = 25.5;
	auto unknown = PlanUsageRow(id: "unknown", label: "Unknown");

	assert(evaluate(formula, facts, now) == 100);
	facts.rows = [EffectiveUsageRow(week, now)];
	assert(evaluate(formula, facts, now) == 74.5);
	facts.rows ~= EffectiveUsageRow(fiveHour, now);
	assert(evaluate(formula, facts, now) == 25);
	facts.rows = [EffectiveUsageRow(unknown, now)];
	assert(evaluate(formula, facts, now) == 100);

	unknown.status = PlanUsageStatus.rejected;
	unknown.resetsAt = now + 120;
	facts.rows = [EffectiveUsageRow(unknown, now)];
	assert(evaluate(formula, facts, now) == -120);
	fiveHour.measure.utilization = 100;
	fiveHour.resetsAt = now + 3600;
	unknown.resetsAt.nullify();
	facts.rows = [EffectiveUsageRow(fiveHour, now), EffectiveUsageRow(unknown, now)];
	assert(evaluate(formula, facts, now) == -604800);
}

unittest // Exhausted members are ranked by when their last blocking row resets.
{
	enum now = 1000L;
	auto agents = allocatorTestConfig(PoolStrategy.score, ["a", "b"], accountScoreExample);
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, now));
	auto fiveHour = PlanUsageRow(id: "five_hour", label: "5h");
	fiveHour.status = PlanUsageStatus.rejected;
	fiveHour.resetsAt = now + 3600;
	auto week = PlanUsageRow(id: "seven_day", label: "Week");
	week.status = PlanUsageStatus.rejected;
	week.resetsAt = now + 7200;
	auto a = MemberFacts(member: "a", rows: [EffectiveUsageRow(fiveHour, now), EffectiveUsageRow(week, now)]);
	auto b = MemberFacts(member: "b", rows: [EffectiveUsageRow(fiveHour, now)]);
	assert(allocator.allocate("pool", name => name == "a" ? a : b, now) == "b");
	assert(allocator.allocate("pool", _ => b, now) == "a");
}

unittest // The score formula sees only limits that apply to the candidate model.
{
	import std.algorithm : filter;
	import std.array : array;

	import cydo.domain.usage.model_keys : appliesTo, usageModelKey;

	enum now = 1000L;
	auto agents = allocatorTestConfig(PoolStrategy.score, ["a", "b"], accountScoreExample);
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, now));
	auto week = PlanUsageRow(id: "seven_day", label: "Week");
	week.measure.utilization = 25.5;
	auto opus = PlanUsageRow(id: "seven_day_opus", label: "Opus weekly");
	opus.models = ["opus"];
	opus.measure.utilization = 99;
	auto a = [EffectiveUsageRow(week, now), EffectiveUsageRow(opus, now)];
	week.measure.utilization = 50;
	auto b = [EffectiveUsageRow(week, now)];

	string allocate(string model)
	{
		auto key = usageModelKey(AgentDriver.claude, model);
		return allocator.allocate("pool", (string name) {
			auto rows = (name == "a" ? a : b).filter!(usage => appliesTo(usage.row, key)).array;
			return MemberFacts(member: name, model: model, rows: rows);
		}, now);
	}

	assert(allocate("claude-opus-5-5") == "b");
	assert(allocate("sonnet") == "a");
}

unittest // Invalid formulas fail during preparation, including names behind a branch.
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	foreach (formula; [
		"{{ 100 - rows[0].utilization }}",
		"{{ rows[0].utilization * 2 if rows else 0 }}",
		"{{ rows[0].utilization * 2 }}",
		"{{",
		"{{ absent if false else 100 }}",
		"{{ true }}",
		"{{ '' }}",
		"{{ windows.undeclared.utilization }}",
	])
	{
		auto agents = allocatorTestConfig(PoolStrategy.score, ["a", "b"], formula);
		auto allocator = new PoolAllocator;
		auto error = collectException(allocator.prepare(agents, 1000));
		assert(error !is null && error.msg.canFind("agents[pool].pool.score_formula"), formula);
	}
	auto facts = MemberFacts(member: "a", rows: [EffectiveUsageRow(PlanUsageRow(id: "unknown", label: "Unknown"), 1000)]);
	assert(evaluate(loadTemplate("{{ 1 if rows[0].status == 'unknown' else 0 }}"),
		facts, 1000) == 1);
}

unittest // A missing model row fails allocation with the pool and member in the error.
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	auto agents = allocatorTestConfig(PoolStrategy.score, ["a", "b"],
		"{{ rows[0].utilization if model == 'opus' else 0 }}");
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, 1000));
	auto error = collectException!PoolScoreError(allocator.allocate("pool", (string name) {
		auto facts = MemberFacts(name);
		facts.model = name == "b" ? "opus" : "sonnet";
		return facts;
	}, 1000));
	assert(error !is null && error.msg.canFind("Pool pool") && error.msg.canFind("member b"));
}

version (unittest) private AgentsConfig nestedAllocatorTestConfig(PoolStrategy outerStrategy,
	PoolStrategy innerStrategy = PoolStrategy.round_robin, string secondMember = "c",
	string outerFormula = null, string innerFormula = null)
{
	auto agents = allocatorTestConfig(outerStrategy, ["inner", secondMember], outerFormula);
	agents.pools["inner"] = allocatorTestConfig(innerStrategy, ["a", "b"], innerFormula).pools["pool"];
	return agents;
}

unittest // Round-robin follows the chosen path, including both routes to a shared leaf.
{
	foreach (second, expected; ["c": ["a", "c", "b", "c", "a"], "a": ["a", "a", "b", "a"]])
	{
		auto agents = nestedAllocatorTestConfig(PoolStrategy.round_robin, PoolStrategy.round_robin, second);
		auto allocator = new PoolAllocator;
		allocator.commit(allocator.prepare(agents, 1000));
		foreach (leaf; expected)
			assert(allocator.allocate("pool", null, 1000) == leaf);
	}
}

unittest // A round-robin preview advances only when it wins the outer LRU comparison.
{
	auto agents = nestedAllocatorTestConfig(PoolStrategy.least_recently_used);
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, 1000));
	Nullable!long[string] lastUsed;
	MemberFacts facts(string member)
	{
		return MemberFacts(member: member, lastUsedStdTime: lastUsed.get(member, Nullable!long.init));
	}

	lastUsed["a"] = 20;
	lastUsed["b"] = 10;
	assert(allocator.allocate("pool", &facts, 1000) == "c");
	lastUsed.remove("a");
	lastUsed["c"] = 30;
	assert(allocator.allocate("pool", &facts, 1000) == "a");
	assert(allocator.allocate("pool", &facts, 1000) == "b");
}

unittest // Score compares the inner LRU winner with the other candidate and reuses their facts.
{
	auto agents = nestedAllocatorTestConfig(PoolStrategy.score, PoolStrategy.least_recently_used, "c",
		"{{ 1 if member == 'b' and driver == 'claude' else 0 }}");
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, 1000));

	string[] readFacts, scored;
	MemberFacts facts(string member)
	{
		readFacts ~= member;
		return MemberFacts(member: member, lastUsedStdTime: Nullable!long(member == "b" ? 10 : 20));
	}
	void scoreFacts(ref MemberFacts facts)
	{
		scored ~= facts.member;
		facts.driver = "claude";
	}

	assert(allocator.allocate("pool", &facts, 1000, &scoreFacts) == "b");
	assert(readFacts == ["a", "b", "c"]);
	assert(scored == ["b", "c"]);
}

unittest // Shared score pools evaluate each member reference once per selection.
{
	enum levels = 8;
	auto agents = allocatorTestConfig(PoolStrategy.score, ["a", "b"], "{{ 1 if member == 'b' else 0 }}");
	auto scorePool = agents.pools["pool"];
	auto members = scorePool.pool.members;
	foreach (level; 0 .. levels)
	{
		// Both pools at this level refer to the same pair below them.
		auto names = [format!"left-%s"(level), format!"right-%s"(level)];
		scorePool.pool.members = members;
		foreach (name; names)
			agents.pools[name] = scorePool;
		members = names;
	}
	agents.pools["pool"].pool.members = members;

	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, 1000));
	size_t evaluations;
	MemberFacts facts(string member, bool scoring)
	{
		assert(scoring);
		evaluations++;
		return MemberFacts(member: member);
	}

	// Candidate selection requests facts once per formula evaluation.
	PoolAllocator.Candidate[string] previews;
	assert(allocator.candidate("pool", previews, &facts, 1000).leaf == "b");
	enum expectedEvaluations = 2 * (1 + 2 * levels);
	assert(evaluations == expectedEvaluations,
		format!"Expected %s score evaluations, got %s"(expectedEvaluations, evaluations));
}

unittest // Preparing a score pool evaluates its formula for nested leaves beyond the first candidate.
{
	import std.exception : collectException;

	auto agents = nestedAllocatorTestConfig(PoolStrategy.score, PoolStrategy.round_robin, "c",
		"{{ 'nan' if member == 'b' else 0 }}");
	auto allocator = new PoolAllocator;
	auto error = collectException(allocator.prepare(agents, 1000));
	assert(error !is null);
	assert(error.msg == "agents[pool].pool.score_formula: score must be finite", error.msg);
}

unittest // Reloading an inner member list resets its cursor and keeps the outer pool's turn.
{
	auto agents = nestedAllocatorTestConfig(PoolStrategy.round_robin);
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, 1000));
	assert(allocator.allocate("pool", null, 1000) == "a");

	agents.pools["inner"].pool.members = ["b", "a"];
	allocator.commit(allocator.prepare(agents, 1000));
	assert(allocator.allocate("pool", null, 1000) == "c");
	assert(allocator.allocate("pool", null, 1000) == "b");
}

unittest // A nested score failure identifies the scoring pool and the candidate leaf.
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	auto agents = nestedAllocatorTestConfig(PoolStrategy.round_robin, PoolStrategy.score, "c",
		null, "{{ rows[0].utilization if model == 'opus' else 0 }}");
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, 1000));
	auto error = collectException!PoolScoreError(allocator.allocate("pool", name => MemberFacts(name), 1000,
		(ref MemberFacts facts) { facts.model = facts.member == "b" ? "opus" : "sonnet"; }));
	assert(error !is null && error.msg.canFind("Pool inner: score_formula failed for member b:"));
}
