module cydo.domain.task_types.definition_windows_test;

version (unittest):

import cydo.domain.task_types.definition : TaskTypeDef, TaskTypeLayerSource, byName, composeTaskTypeLayers, validateTaskTypes;
import cydo.foundation.platform.features : Platform;
import cydo.runtime.config.yaml : ConfigFileException;
import std.algorithm : canFind;
import std.array : join;
import std.exception : collectException;

private string catalogWithCommandPolicy(string policy)
{
	return "task_types: {review: {unsandboxed_command_execution: '" ~ policy ~ "'}}\n";
}

@("Windows rejects literal unsandboxed command grants in base and project task types")
unittest
{
	auto base = TaskTypeLayerSource("base.yaml", catalogWithCommandPolicy("no"));
	foreach (policy; ["yes", "ask"])
	{
		auto grant = TaskTypeLayerSource("base.yaml", catalogWithCommandPolicy(policy));
		auto overlay = TaskTypeLayerSource("project.yaml", catalogWithCommandPolicy(policy));
		foreach (layers; [[grant], [base, overlay]])
		{
			auto error = collectException!ConfigFileException(composeTaskTypeLayers(layers, Platform.windows));
			assert(error !is null, "Expected Windows rejection for " ~ policy);
			assert(error.msg.canFind("task_types['review'].unsandboxed_command_execution: "
				~ "unsandboxed command execution is unsupported on Windows"), error.msg);
		}
	}
}

@("Windows catalogs preserve literal no and defer templated unsandboxed command policy")
unittest
{
	foreach (policy; ["no", "{{ \"yes\" }}"])
	{
		auto config = composeTaskTypeLayers([
			TaskTypeLayerSource("base.yaml", catalogWithCommandPolicy("no")),
			TaskTypeLayerSource("project.yaml", catalogWithCommandPolicy(policy)),
		], Platform.windows);
		auto review = config.types.byName("review");
		assert(review !is null && review.unsandboxed_command_execution == policy);
	}
}

@("Windows task type validation identifies unsupported agents in literals and allowlists")
unittest
{
	import configy.attributes : SetInfo;

	foreach (driver, displayName; ["claude": "Claude", "opencode": "OpenCode"])
	{
		TaskTypeDef review;
		review.name = "review";
		review.agent = driver;
		review.allowed_agents = SetInfo!(string[])([driver, "copilot"], true);
		auto errors = validateTaskTypes([review], [], [],
			(string name) => cast(const(string)[]) null, null, Platform.windows);
		foreach (diagnostic; [
			"task_types['review'].agent (" ~ driver ~ "): " ~ displayName ~ " agent driver is unsupported on Windows",
			"task_types['review'].allowed_agents (" ~ driver ~ "): " ~ displayName ~ " agent driver is unsupported on Windows",
			"task_types['review'].allowed_agents (copilot): Copilot agent driver is unsupported on Windows",
		])
			assert(errors.canFind(diagnostic), errors.join("\n"));
	}
}

@("Windows rejects explicit WaitUntil grants in the effective task type catalog")
unittest
{
	enum omitted = "task_types: {review: {}}\n";
	enum enabled = "task_types: {review: {allow_wait_until: true}}\n";
	enum disabled = "task_types: {review: {allow_wait_until: false}}\n";

	auto baseOmitted = TaskTypeLayerSource("base.yaml", omitted);
	auto baseEnabled = TaskTypeLayerSource("base.yaml", enabled);
	auto baseDisabled = TaskTypeLayerSource("base.yaml", disabled);
	auto projectEnabled = TaskTypeLayerSource("project.yaml", enabled);
	auto projectDisabled = TaskTypeLayerSource("project.yaml", disabled);

	foreach (layers; [[baseEnabled], [baseOmitted, projectEnabled]])
	{
		auto error = collectException!ConfigFileException(composeTaskTypeLayers(layers, Platform.windows));
		assert(error !is null, "Expected Windows rejection for allow_wait_until: true");
		assert(error.msg.canFind("task_types['review'].allow_wait_until (WaitUntil): "
			~ "PTY terminal is unsupported on Windows"), error.msg);
	}

	auto windowsOmitted = composeTaskTypeLayers([baseOmitted], Platform.windows);
	auto review = windowsOmitted.types.byName("review");
	assert(review !is null && !review.allow_wait_until.set);

	foreach (layers; [[baseDisabled], [baseEnabled, projectDisabled]])
	{
		auto effective = composeTaskTypeLayers(layers, Platform.windows);
		auto disabledReview = effective.types.byName("review");
		assert(disabledReview !is null && disabledReview.allow_wait_until.set && !disabledReview.allow_wait_until.value);
	}

	auto linuxEnabled = composeTaskTypeLayers([baseEnabled], Platform.linux);
	auto enabledReview = linuxEnabled.types.byName("review");
	assert(enabledReview !is null && enabledReview.allow_wait_until.set && enabledReview.allow_wait_until.value);
}
