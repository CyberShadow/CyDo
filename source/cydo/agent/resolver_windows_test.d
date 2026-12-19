module cydo.agent.resolver_windows_test;

version (unittest):

import cydo.agent.resolver : resolveTaskAgentPolicy;
import cydo.domain.task_types.definition : TaskTypeDef;
import cydo.foundation.platform.features : Platform;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig;
import std.exception : collectException;

@("Windows task agent policy diagnoses rendered unsupported driver names")
unittest
{
	CydoConfig config;
	config.default_agent = "codex";
	config.agents["codex"] = AgentConfig.init;
	foreach (driver, displayName; ["claude": "Claude", "opencode": "OpenCode"])
	{
		TaskTypeDef review;
		review.name = "review";
		review.agent = "{{ '" ~ driver ~ "' }}";
		auto policy = resolveTaskAgentPolicy(config, &review, "local", Platform.windows);
		auto diagnostic = "task type 'review'.agent (" ~ driver ~ "): "
			~ displayName ~ " agent driver is unsupported on Windows";
		auto choice = collectException(policy.typeAgent(driver));
		assert(choice !is null);
		assert(choice.msg == diagnostic, choice.msg);
		auto explicitChoice = collectException(policy.requireAllowed(driver));
		assert(explicitChoice !is null);
		assert(explicitChoice.msg == diagnostic, explicitChoice.msg);
		auto entry = collectException(policy.entryDefault(config, "start-review"));
		assert(entry !is null);
		assert(entry.msg == "entry point 'start-review', " ~ diagnostic, entry.msg);
	}
}

@("Windows task agent policy accepts a configured Codex alias named after an unsupported driver")
unittest
{
	foreach (name; ["claude", "opencode"])
	{
		CydoConfig config;
		config.default_agent = name;
		AgentConfig aliasConfig;
		aliasConfig.driver = typeof(aliasConfig.driver)(AgentDriver.codex, true);
		config.agents[name] = aliasConfig;
		TaskTypeDef review;
		review.name = "review";
		review.agent = "{{ '" ~ name ~ "' }}";
		auto policy = resolveTaskAgentPolicy(config, &review, "local", Platform.windows);
		policy.requireAllowed(name);
		assert(policy.typeAgent(name) == name);
		assert(policy.entryDefault(config, "start-review") == name);
	}
}
