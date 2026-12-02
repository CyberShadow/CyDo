module cydo.server.config_resolution;

version (unittest) import cydo.foundation.testing : TestDir;

import configy.attributes : SetInfo;

import std.conv : to;

import cydo.agent.resolver : effectiveDefaultAgentName, isConfiguredAgentName;
import cydo.agent.drivers.registry : agentRegistry;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, configPath,
	effectiveDriver, loadConfig, ModelSpec, ModelSpecFields;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;

private AgentConfig makeAgyPreset(string displayName, string largeModel,
	string mediumModel, string smallModel)
{
	import core.time : Duration, minutes;

	AgentConfig ac;
	ac.driver = SetInfo!AgentDriver(AgentDriver.agy, true);
	ac.display_name = displayName;
	ac.model_aliases = [
		"large": ModelSpec(ModelSpecFields(largeModel)),
		"medium": ModelSpec(ModelSpecFields(mediumModel)),
		"small": ModelSpec(ModelSpecFields(smallModel)),
	];
	ac.usage_polling_period.value.turns = SetInfo!uint(1, true);
	ac.usage_polling_period.value.timespan = SetInfo!Duration(20.minutes, true);
	ac.usage_polling_period.set = true;
	ac.context_window = "900K";
	return ac;
}

void resolveConfig(ref CydoConfig config)
{
	// Pass 1: infer driver from the AA key when it matches a known driver name
	foreach (name, ref ac; config.agents)
	{
		if (!ac.driver.set)
		{
			auto driver = effectiveDriver(name, ac);
			if (driver.isNull)
				throw new Exception(
					"agents['" ~ name ~ "']: driver field is required (not a known driver name)");
			ac.driver = SetInfo!AgentDriver(driver.get, true);
		}
		if (ac.driver.set && ac.driver.value == AgentDriver.agy && ac.context_window.length == 0)
			ac.context_window = "900K";
	}

	// Pass 2: synthesize default entries for any driver not yet covered
	foreach (reg; agentRegistry)
	{
		auto driverEnum = to!AgentDriver(reg.name);
		bool covered = false;
		foreach (name, ref ac; config.agents)
		{
			if (name == reg.name) { covered = true; break; }
			if (ac.driver.set && ac.driver.value == driverEnum) { covered = true; break; }
		}
		if (!covered)
		{
			if (driverEnum == AgentDriver.agy)
			{
				config.agents["agy"] = makeAgyPreset(
					"Gemini (Antigravity)",
					"gemini-4-argon",
					"gemini-3.8-flash",
					"gemini-3.8-flash-low");
				config.agents["agy-claude"] = makeAgyPreset(
					"Claude (Antigravity)",
					"claude-opus-5-5",
					"claude-sonnet-5-5",
					"claude-sonnet-5-5-low");
				config.agents["agy-gpt-oss"] = makeAgyPreset(
					"GPT-OSS (Antigravity)",
					"gpt-oss-120b",
					"gpt-oss-120b",
					"gpt-oss-120b");
			}
			else
			{
				AgentConfig synthesized;
				synthesized.driver = SetInfo!AgentDriver(driverEnum, true);
				config.agents[reg.name] = synthesized;
			}
		}
	}

	if (config.default_agent.length > 0)
	{
		if (!isConfiguredAgentName(config, config.default_agent))
			throw new Exception("default_agent references unknown configured agent: "
				~ config.default_agent);
	}
	else
		config.default_agent = effectiveDefaultAgentName(config);

	foreach (ref ws; config.workspaces)
		if (ws.default_agent.length > 0 && !isConfiguredAgentName(config, ws.default_agent))
			throw new Exception("Workspace '" ~ ws.name
				~ "' default_agent references unknown configured agent: " ~ ws.default_agent);
}

CydoConfig loadRuntimeConfig(string configDir, scope void delegate(string) onCustomCssPath = null)
{
	auto config = loadConfig(configDir, onCustomCssPath);
	try
		resolveConfig(config);
	catch (Exception e)
		throw new ConfigFileException(ConfigErrorKind.invalid, configPath(configDir), e.msg);
	return config;
}

unittest
{
	CydoConfig config;
	resolveConfig(config);
	assert(config.agents.length == agentRegistry.length + 2);
	assert(config.default_agent == "claude");
	foreach (ref reg; agentRegistry)
	{
		assert((reg.name in config.agents) !is null);
		assert(config.agents[reg.name].driver.set);
		assert(config.agents[reg.name].driver.value == to!AgentDriver(reg.name));
	}
	assert(("agy-claude" in config.agents) !is null);
	assert(config.agents["agy-claude"].driver.value == AgentDriver.agy);
	assert(config.agents["agy-claude"].display_name == "Claude (Antigravity)");
	assert(("agy-gpt-oss" in config.agents) !is null);
	assert(config.agents["agy-gpt-oss"].driver.value == AgentDriver.agy);
	assert(config.agents["agy-gpt-oss"].display_name == "GPT-OSS (Antigravity)");
}

unittest
{
	CydoConfig config;
	config.agents["work-claude"] = AgentConfig.init;
	config.agents["work-claude"].driver = SetInfo!AgentDriver(AgentDriver.claude, true);

	resolveConfig(config);

	assert(("work-claude" in config.agents) !is null);
	assert(("claude" in config.agents) is null);
	assert(config.agents.length == agentRegistry.length + 2);
	assert(config.default_agent == "work-claude");
	assert(config.agents["work-claude"].driver.value == AgentDriver.claude);
	assert(config.agents["codex"].driver.value == AgentDriver.codex);
	assert(config.agents["copilot"].driver.value == AgentDriver.copilot);
	assert(config.agents["agy"].driver.value == AgentDriver.agy);
}

unittest
{
	CydoConfig config;
	config.agents["codex"] = AgentConfig.init;

	resolveConfig(config);

	assert(config.agents["codex"].driver.set);
	assert(config.agents["codex"].driver.value == AgentDriver.codex);
}

unittest
{
	CydoConfig config;
	config.agents["custom"] = AgentConfig.init;

	try
	{
		resolveConfig(config);
		assert(false, "expected resolveConfig to throw");
	}
	catch (Exception e)
		assert(e.msg == "agents['custom']: driver field is required (not a known driver name)");
}

unittest
{
	CydoConfig config;
	AgentConfig workClaude;
	workClaude.driver = typeof(workClaude.driver)(AgentDriver.claude, true);
	config.agents["work-claude"] = workClaude;
	config.default_agent = "claude";

	try
	{
		resolveConfig(config);
		assert(false, "expected resolveConfig to throw");
	}
	catch (Exception e)
		assert(e.msg == "default_agent references unknown configured agent: claude");
}

unittest
{
	CydoConfig config;
	AgentConfig workClaude;
	workClaude.driver = typeof(workClaude.driver)(AgentDriver.claude, true);
	config.agents["work-claude"] = workClaude;
	AgentConfig reviewClaude;
	reviewClaude.driver = typeof(reviewClaude.driver)(AgentDriver.claude, true);
	config.agents["review-claude"] = reviewClaude;

	try
	{
		resolveConfig(config);
		assert(false, "expected resolveConfig to throw");
	}
	catch (Exception e)
		assert(e.msg == "Multiple Claude-configured agents exist; set default_agent explicitly");
}

unittest // Unknown global and workspace default agents are invalid runtime config.
{
	import cydo.runtime.config : configPath;
	import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
	import std.algorithm : canFind;
	import std.exception : collectException;
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath, dirName;
	import std.process : environment;
	import std.uuid : randomUUID;

	auto rootScratch = TestDir("cr");
	auto root = buildPath(rootScratch.path, "cydo-config-resolution");
	auto path = configPath(root);
	mkdirRecurse(dirName(path));
	scope (exit)
	{
		rmdirRecurse(root);
	}

	foreach (yaml; ["workspaces: {}\ndefault_agent: nope\n",
		"workspaces: {local: {root: /tmp, default_agent: nope}}\n"])
	{
		write(path, yaml);
		auto error = collectException!ConfigFileException(loadRuntimeConfig(root));
		assert(error !is null, "expected an invalid default agent for " ~ yaml);
		assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
		assert(error.msg.canFind("default_agent") && error.msg.canFind("nope"), error.msg);
	}
}

// 27. End-to-end: parse → resolveConfig → createAgentByDriver → setModelAliases →
// resolveModelSpec, for both a configured and an unconfigured model_class.
unittest
{
	import cydo.runtime.config.yaml : parseYamlConfigString;
	import cydo.agent.resolver : createAgentByDriver, resolveConfiguredAgent;

	auto yaml = "workspaces:\n  local:\n    root: /tmp\n"
		~ "agents:\n  claude:\n    model_aliases:\n      large:\n        model: custom-model\n        effort: high\n";
	auto config = parseYamlConfigString!CydoConfig(yaml, "/dev/null");
	resolveConfig(config);

	auto resolved = resolveConfiguredAgent(config, "claude");
	auto agent = createAgentByDriver(resolved.driver);
	agent.setModelAliases(resolved.config.model_aliases);

	auto configured = agent.resolveModelSpec("large");
	assert(configured.model == "custom-model");
	assert(configured.effort == "high");

	auto unconfigured = agent.resolveModelSpec("medium");
	assert(unconfigured.model == "sonnet");
	assert(unconfigured.effort == "");
}
