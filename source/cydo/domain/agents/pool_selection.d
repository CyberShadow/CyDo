module cydo.domain.agents.pool_selection;

import djinja.ast.node : TemplateNode;
import uninode.node : UniNode;

import std.conv : to;
import std.datetime : SysTime;
import std.exception : enforce;
import std.format : format;
import std.math : isFinite;
import std.string : strip;
import std.typecons : Nullable;

import cydo.domain.usage.plan_usage : PlanUsageStatus, PlanUsageWindow, PlanWindowScope, planAccountWindows;
import cydo.foundation.text.template_functions : TemplateHelpers, loadTemplate, parseTemplateOverride, renderStrictTemplate;
import cydo.runtime.config : AgentDriver, AgentsConfig, PoolStrategy;

struct MemberFacts
{
	string member;
	string driver;
	Nullable!long lastUsedStdTime;
	string modelClass, model;
	PlanUsageWindow[] windows;
	Nullable!long[string] observedAt;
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

	PreparedConfig prepare(const ref AgentsConfig agents, long nowUnix)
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
				foreach (member; spec.members)
				{
					const driver = agents.runnable[member].driver.value;
					evaluate(formula, trialFacts(member, driver, nowUnix, false), nowUnix);
					evaluate(formula, trialFacts(member, driver, nowUnix, true), nowUnix);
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

	string allocate(string pool, scope MemberFacts delegate(string member) facts, long nowUnix)
	{
		auto members = members_[pool];
		if (auto cursor = pool in cursors_)
			return members[(*cursor)++ % members.length];

		string winner;
		if (auto formula = pool in formulas_)
		{
			double best = -double.infinity;
			foreach (member; members)
			{
				auto context = facts(member);
				double score;
				try
					score = evaluate(*formula, context, nowUnix);
				catch (Exception e)
					throw new PoolScoreError(format!"Pool %s: score_formula failed for member %s: %s"(pool, member, e.msg));
				if (score > best)
				{
					winner = member;
					best = score;
				}
			}
		}
		else
		{
			long oldest = long.max;
			foreach (member; members)
			{
				auto lastUsedStdTime = facts(member).lastUsedStdTime;
				if (lastUsedStdTime.isNull)
					return member;
				if (winner is null || lastUsedStdTime.get < oldest)
				{
					winner = member;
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
		"now": true, "last_used": true, "windows": true];
}

private MemberFacts trialFacts(string member, AgentDriver driver, long nowUnix, bool known)
{
	MemberFacts facts;
	facts.member = member;
	facts.driver = driver.to!string;
	if (known)
		facts.lastUsedStdTime = SysTime.fromUnixTime(nowUnix - 60).stdTime;
	foreach (spec; planAccountWindows(driver))
	{
		auto window = PlanUsageWindow(spec.id, spec.label, PlanWindowScope.account, spec.length);
		if (known)
		{
			window.utilization = 50;
			window.resetsAt = nowUnix + 3600;
			window.status = PlanUsageStatus.allowed;
			facts.observedAt[spec.id] = nowUnix;
		}
		facts.windows ~= window;
	}
	return facts;
}

private double evaluate(TemplateNode formula, MemberFacts facts, long nowUnix)
{
	UniNode[string] windows;
	foreach (ref window; facts.windows)
		windows[window.id] = UniNode([
			"label": UniNode(window.label),
			"scope": UniNode(window.scope_.to!string),
			"length": UniNode(window.length.total!"seconds"),
			"utilization": nullableNode(window.utilization),
			"resets_at": nullableNode(window.resetsAt),
			"status": UniNode(window.status.isNull ? "unknown" : window.status.get.to!string),
			"observed_at": nullableNode(facts.observedAt.get(window.id, Nullable!long.init)),
		]);

	auto data = UniNode([
		"member": UniNode(facts.member),
		"driver": UniNode(facts.driver),
		"model_class": UniNode(facts.modelClass),
		"model": UniNode(facts.model),
		"now": UniNode(nowUnix),
		"last_used": facts.lastUsedStdTime.isNull ? UniNode.init
			: UniNode(SysTime(facts.lastUsedStdTime.get).toUnixTime),
		"windows": UniNode(windows),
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
{%- set w5 = windows.five_hour -%}
{%- set w7 = windows.seven_day -%}
{%- set h5 = 0 if w5.status == 'rejected' else 100 - (w5.utilization | default(0)) -%}
{%- set h7 = 0 if w7.status == 'rejected' else 100 - (w7.utilization | default(0)) -%}
{%- set h = min(h5, h7) -%}
{%- set r5 = (w5.resets_at | default(now + 604800)) if h5 <= 0 else now -%}
{%- set r7 = (w7.resets_at | default(now + 604800)) if h7 <= 0 else now -%}
{{ h if h > 0 else now - max(r5, r7) }}
EOS";

version (unittest) private enum opusScoreExample = q"EOS
{%- set w5 = windows.five_hour -%}
{%- set w7 = windows.seven_day -%}
{%- set h5 = 0 if w5.status == 'rejected' else 100 - (w5.utilization | default(0)) -%}
{%- set h7 = 0 if w7.status == 'rejected' else 100 - (w7.utilization | default(0)) -%}
{%- set ho = 100 - (windows['model:Opus'].utilization | default(0)) if ('opus' in model) and ('model:Opus' in windows) else 100 -%}
{{ min(h5, h7, ho) }}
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

unittest // README account-window formula scores headroom and the last blocking reset.
{
	enum now = 1000L;
	auto formula = loadTemplate(accountScoreExample);
	auto a = trialFacts("a", AgentDriver.claude, now, false);
	auto b = trialFacts("b", AgentDriver.claude, now, false);
	assert(evaluate(formula, a, now) == 100);
	a.windows[0].utilization = 80;
	a.windows[1].utilization = 10;
	assert(evaluate(formula, a, now) == 20);

	auto agents = allocatorTestConfig(PoolStrategy.score, ["a", "b"], accountScoreExample);
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, now));
	assert(allocator.allocate("pool", name => name == "a" ? a : b, now) == "b");
	assert(allocator.allocate("pool", _ => b, now) == "a");

	a.windows[0].status = PlanUsageStatus.rejected;
	a.windows[0].resetsAt = now + 3600;
	assert(evaluate(formula, a, now) == -3600);
	a.windows[1].status = PlanUsageStatus.rejected;
	a.windows[1].resetsAt = now + 7200;
	assert(evaluate(formula, a, now) == -7200);
	b.windows[0].status = PlanUsageStatus.rejected;
	b.windows[0].resetsAt = now + 3600;
	assert(allocator.allocate("pool", name => name == "a" ? a : b, now) == "b");
}

unittest // README model-window formula applies Opus usage only to an Opus launch.
{
	auto facts = trialFacts("a", AgentDriver.claude, 1000, false);
	facts.windows[0].utilization = 20;
	facts.windows[1].utilization = 30;
	PlanUsageWindow opus;
	opus.id = "model:Opus";
	opus.scope_ = PlanWindowScope.model;
	opus.utilization = 90;
	facts.windows ~= opus;
	auto formula = loadTemplate(opusScoreExample);
	facts.model = "claude-opus-4";
	assert(evaluate(formula, facts, 1000) == 10);
	facts.model = "claude-sonnet-4";
	assert(evaluate(formula, facts, 1000) == 70);
	facts.model = "claude-opus-4";
	facts.windows = facts.windows[0 .. $ - 1];
	assert(evaluate(formula, facts, 1000) == 70);
}

unittest // Invalid formulas fail during preparation, including names behind a branch.
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	enum unguarded = "{{ 100 - windows.five_hour.utilization }}";
	assert(evaluate(loadTemplate(unguarded), trialFacts("a", AgentDriver.claude, 1000, true), 1000) == 50);
	foreach (formula; [
		unguarded,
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
	auto facts = trialFacts("a", AgentDriver.claude, 1000, false);
	assert(evaluate(loadTemplate("{{ 1 if windows.five_hour.status == 'unknown' else 0 }}"),
		facts, 1000) == 1);
}

unittest // A missing model window fails allocation with the pool and member in the error.
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	auto agents = allocatorTestConfig(PoolStrategy.score, ["a", "b"],
		"{{ windows['model:Opus'].utilization if model == 'opus' else 0 }}");
	auto allocator = new PoolAllocator;
	allocator.commit(allocator.prepare(agents, 1000));
	auto error = collectException!PoolScoreError(allocator.allocate("pool", (string name) {
		auto facts = trialFacts(name, AgentDriver.claude, 1000, false);
		facts.model = name == "b" ? "opus" : "sonnet";
		return facts;
	}, 1000));
	assert(error !is null && error.msg.canFind("Pool pool") && error.msg.canFind("member b"));
}
