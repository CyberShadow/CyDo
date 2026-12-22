module cydo.domain.usage.model_keys;

import std.algorithm : canFind, startsWith;
import std.typecons : Nullable;

import cydo.domain.usage.claude_usage : claudeModelFamily;
import cydo.domain.usage.plan_usage : PlanUsageRow;
import cydo.runtime.config : AgentDriver;

Nullable!string usageModelKey(AgentDriver driver, string model)
{
	if (model.length == 0)
		return Nullable!string.init;

	final switch (driver)
	{
		case AgentDriver.claude:
			return claudeModelFamily(model);
		case AgentDriver.codex:
			return Nullable!string(model);
		case AgentDriver.agy:
			// Antigravity has one quota family for Gemini and one for third-party models.
			return Nullable!string(model.startsWith("gemini-") ? "gemini" : "3p");
		case AgentDriver.copilot:
		case AgentDriver.pi:
		case AgentDriver.opencode:
			return Nullable!string.init;
	}
}

bool appliesTo(ref const PlanUsageRow row, Nullable!string modelKey)
{
	return row.models.isNull || (!modelKey.isNull && row.models.get.canFind(modelKey.get));
}

unittest // An omitted launch model has no usage key on any driver.
{
	import std.traits : EnumMembers;

	foreach (driver; EnumMembers!AgentDriver)
		assert(usageModelKey(driver, "").isNull);
}

unittest
{
	foreach (model, expected; [
		"opus": "opus", "claude-opus-5-5": "opus", "opus[1m]": "opus",
		"claude-3-5-sonnet-20241022": "sonnet", "Fable": "fable", "default": "default",
	])
		assert(usageModelKey(AgentDriver.claude, model).get == expected);
	assert(usageModelKey(AgentDriver.claude, "my-proxy").isNull);
	assert(usageModelKey(AgentDriver.codex, "gpt-5.6-sol").get == "gpt-5.6-sol");
	assert(usageModelKey(AgentDriver.copilot, "opus").isNull);
	assert(usageModelKey(AgentDriver.pi, "opus").isNull);
	foreach (model, expected; [
		"gemini-4-neon": "gemini", "gemini-pro-orchestrator": "gemini",
		"claude-opus-5-5": "3p",
	])
		assert(usageModelKey(AgentDriver.agy, model).get == expected);
}

unittest
{
	auto sharedRow = PlanUsageRow(id: "shared", label: "Shared");
	auto opus = PlanUsageRow(id: "opus", label: "Opus");
	opus.models = ["opus"];
	auto opusKey = Nullable!string("opus");
	auto sonnetKey = Nullable!string("sonnet");
	assert(appliesTo(sharedRow, opusKey) && appliesTo(sharedRow, sonnetKey));
	assert(appliesTo(sharedRow, Nullable!string.init));
	assert(appliesTo(opus, opusKey));
	assert(!appliesTo(opus, sonnetKey) && !appliesTo(opus, Nullable!string.init));
}

unittest // A Codex model-specific limit matches the full model slug.
{
	auto spark = PlanUsageRow(id: "codex_spark:primary", label: "Spark 5h");
	spark.models = ["gpt-5.3-codex-spark"];
	assert(appliesTo(spark, usageModelKey(AgentDriver.codex, "gpt-5.3-codex-spark")));
	assert(!appliesTo(spark, usageModelKey(AgentDriver.codex, "gpt-5.3-codex")));
}
