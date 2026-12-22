module cydo.domain.usage.model_keys;

import std.algorithm : canFind, endsWith, startsWith;
import std.exception : enforce;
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

/// The driver whose parser produces the row ID. This needs no configured agent,
/// so it also covers imported accounts.
AgentDriver usageRowDriver(string rowId) pure
{
	if (rowId == "five_hour" || rowId.startsWith("seven_day") || rowId.startsWith("model_scoped:"))
		return AgentDriver.claude;
	if (rowId.startsWith("model:"))
		return AgentDriver.agy;
	enforce(rowId.endsWith(":primary") || rowId.endsWith(":secondary"), "Unknown plan usage row " ~ rowId);
	return AgentDriver.codex;
}

private bool appliesTo(scope const(string)[] models, Nullable!string modelKey)
{
	return !modelKey.isNull && models.canFind(modelKey.get);
}

bool appliesTo(ref const PlanUsageRow row, Nullable!string modelKey)
{
	return row.models.isNull || appliesTo(row.models.get, modelKey);
}

/// Whether the tokens of a recorded model count towards a stored plan row.
bool tokenAppliesTo(string rowId, ref const Nullable!(string[]) models, string model)
{
	return models.isNull || appliesTo(models.get, usageModelKey(usageRowDriver(rowId), model));
}

unittest // Each documented row ID maps to its driver.
{
	import std.exception : assertThrown;

	foreach (rowId, driver; [
		"five_hour": AgentDriver.claude, "seven_day": AgentDriver.claude,
		"seven_day_opus": AgentDriver.claude, "seven_day_sonnet": AgentDriver.claude,
		"model_scoped:Fable": AgentDriver.claude,
		"model:gemini-weekly": AgentDriver.agy, "model:3p-5h": AgentDriver.agy,
		"codex:primary": AgentDriver.codex, "codex_spark:secondary": AgentDriver.codex,
	])
		assert(usageRowDriver(rowId) == driver, rowId);
	assertThrown(usageRowDriver("seven"));
}

unittest // A model-specific row counts only its own model's tokens.
{
	const fable = Nullable!(string[])(["fable"]);
	assert(tokenAppliesTo("model_scoped:Fable", fable, "claude-fable-5-2"));
	assert(!tokenAppliesTo("model_scoped:Fable", fable, "claude-opus-5-5"));
	assert(!tokenAppliesTo("model_scoped:Fable", fable, ""));
	const spark = Nullable!(string[])(["gpt-5.3-codex-spark"]);
	assert(tokenAppliesTo("codex_spark:primary", spark, "gpt-5.3-codex-spark"));
	assert(!tokenAppliesTo("codex_spark:primary", spark, "gpt-5.3-codex"));
	Nullable!(string[]) unscoped;
	assert(tokenAppliesTo("five_hour", unscoped, ""));
}

unittest // Antigravity token models match the quota family of the row.
{
	const gemini = Nullable!(string[])(["gemini"]);
	const thirdParty = Nullable!(string[])(["3p"]);
	assert(tokenAppliesTo("model:gemini-5h", gemini, "gemini-4-neon"));
	assert(!tokenAppliesTo("model:gemini-5h", gemini, "claude-opus-5-5"));
	assert(tokenAppliesTo("model:3p-5h", thirdParty, "claude-opus-5-5"));
	assert(!tokenAppliesTo("model:3p-5h", thirdParty, "gemini-4-neon"));
	assert(!tokenAppliesTo("model:gemini-5h", gemini, ""));
	assert(!tokenAppliesTo("model:3p-5h", thirdParty, ""));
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
