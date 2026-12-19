module cydo.server.config_resolution_windows_test;

version (unittest):

import cydo.foundation.platform.features : Platform;
import cydo.foundation.testing : TestDir;
import cydo.runtime.config : AgentDriver, configPath;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
import cydo.server.config_resolution : loadRuntimeConfig;
import std.exception : collectException;
import std.file : write;
import std.string : startsWith, endsWith;

private enum isolationOff =
	"{isolate_filesystem: false, isolate_processes: false, isolate_environment: false}";
private enum supportedConfig = "default_agent: codex\nsandbox: " ~ isolationOff ~ "\n";

private void rejectsConfig(string yaml, string source)
{
	auto scratch = TestDir("wc");
	auto path = configPath(scratch.path);
	write(path, yaml);
	auto error = collectException!ConfigFileException(loadRuntimeConfig(scratch.path, null, Platform.windows));
	assert(error !is null, "Expected Windows config rejection at " ~ source);
	assert(error.kind == ConfigErrorKind.invalid && error.path == path, error.msg);
	assert(error.msg.startsWith(path ~ ": invalid: " ~ source ~ ": "), error.msg);
	assert(error.msg.endsWith(" is unsupported on Windows"), error.msg);
}

@("The HEIC helper still requires global filesystem and process isolation to be off on Windows")
unittest
{
	foreach (field; ["isolate_filesystem", "isolate_processes"])
	{
		auto global = field == "isolate_filesystem"
			? "{isolate_filesystem: true, isolate_processes: false}"
			: "{isolate_filesystem: false, isolate_processes: true}";
		rejectsConfig("default_agent: codex\nsandbox: " ~ global ~ "\n"
			~ "agents: {codex: {sandbox: " ~ isolationOff ~ "}}\n"
			~ "workspaces: {local: {root: /tmp, sandbox: " ~ isolationOff ~ "}}\n",
			"sandbox." ~ field);
	}
}

@("Inherited isolation errors name the global key on Windows")
unittest
{
	rejectsConfig("default_agent: codex\nworkspaces: {}\n", "sandbox.isolate_filesystem");
	foreach (environmentSetting; ["", ", isolate_environment: true"])
		rejectsConfig("default_agent: codex\nworkspaces: {}\n"
			~ "sandbox: {isolate_filesystem: false, isolate_processes: false"
			~ environmentSetting ~ "}\n"
			~ "agents: {codex: {}}\n", "sandbox.isolate_environment");
}

@("Unsupported Windows resource limits report the configured scope")
unittest
{
	enum limits = "{memory: {max: 8G}}";
	enum agents = "agents: {codex: {sandbox: {limits: " ~ limits ~ "}}}\n";
	rejectsConfig(supportedConfig ~ "workspaces: {}\ntotal_agent_limits: " ~ limits ~ "\n",
		"total_agent_limits");
	rejectsConfig("default_agent: codex\nworkspaces: {}\nsandbox: "
		~ isolationOff[0 .. $ - 1] ~ ", limits: " ~ limits ~ "}\n", "sandbox.limits");
	rejectsConfig(supportedConfig ~ "workspaces: {}\n" ~ agents, "agents['codex'].sandbox.limits");
	rejectsConfig(supportedConfig ~ "workspaces: {local: {root: /tmp, sandbox: {limits: " ~ limits ~ "}}}\n",
		"workspaces['local'].sandbox.limits");
}

@("Unavailable registered agent references report their configuration keys on Windows")
unittest
{
	rejectsConfig("default_agent: claude\nsandbox: " ~ isolationOff ~ "\nworkspaces: {}\n",
		"default_agent (claude)");
	rejectsConfig(supportedConfig ~ "workspaces: {local: {root: /tmp, default_agent: copilot}}\n",
		"workspaces['local'].default_agent (copilot)");
	rejectsConfig(supportedConfig ~ "workspaces: {local: {root: /tmp, allowed_agents: [codex, pi]}}\n",
		"workspaces['local'].allowed_agents (pi)");
}

@("Windows rejects OpenCode driver entries and references at their configuration keys")
unittest
{
	rejectsConfig(supportedConfig ~ "workspaces: {}\nagents: {work: {driver: opencode}}\n",
		"agents['work'].driver (opencode)");
	rejectsConfig(supportedConfig ~ "workspaces: {}\nagents: {opencode: {}}\n",
		"agents['opencode'].driver (opencode)");
	rejectsConfig("default_agent: opencode\nsandbox: " ~ isolationOff ~ "\nworkspaces: {}\n",
		"default_agent (opencode)");
	rejectsConfig(supportedConfig ~ "workspaces: {local: {root: /tmp, default_agent: opencode}}\n",
		"workspaces['local'].default_agent (opencode)");
	rejectsConfig(supportedConfig ~ "workspaces: {local: {root: /tmp, allowed_agents: [codex, opencode]}}\n",
		"workspaces['local'].allowed_agents (opencode)");
}

@("Driver synthesis includes OpenCode on Linux and only Codex on Windows")
unittest
{
	auto scratch = TestDir("wc");
	write(configPath(scratch.path), supportedConfig ~ "workspaces: {}\n");

	auto linuxConfig = loadRuntimeConfig(scratch.path, null, Platform.linux);
	assert("opencode" in linuxConfig.agents);
	assert(linuxConfig.agents["opencode"].driver.value == AgentDriver.opencode);

	auto windowsConfig = loadRuntimeConfig(scratch.path, null, Platform.windows);
	assert(windowsConfig.agents.length == 1);
	assert("codex" in windowsConfig.agents);
}

@("Windows requires an explicit default agent when the implicit Claude driver is unavailable")
unittest
{
	rejectsConfig("sandbox: " ~ isolationOff ~ "\nworkspaces: {}\n", "Set default_agent explicitly");
}

@("Windows runtime config loads with isolation off and accepts a configured Codex alias")
unittest
{
	auto scratch = TestDir("wc");
	auto path = configPath(scratch.path);
	write(path, supportedConfig ~ "workspaces: {}\n");
	auto config = loadRuntimeConfig(scratch.path, null, Platform.windows);
	assert(config.default_agent == "codex");
	assert(config.agents["codex"].driver.value == AgentDriver.codex);

	write(path, "sandbox: " ~ isolationOff ~ "\ndefault_agent: claude\n"
		~ "agents: {claude: {driver: codex}}\n"
		~ "workspaces: {local: {root: /tmp, default_agent: claude, allowed_agents: [claude]}}\n");
	config = loadRuntimeConfig(scratch.path, null, Platform.windows);
	assert(config.default_agent == "claude");
	assert(config.agents["claude"].driver.value == AgentDriver.codex);
	assert(config.workspaces[0].default_agent == "claude");
	assert(config.workspaces[0].allowed_agents.value == ["claude"]);
}

@("Windows pool validation identifies an unavailable registered driver member")
unittest
{
	import cydo.protocol : PoolStrategy;
	import cydo.runtime.config : AgentConfig, AgentPoolConfig, CydoConfig, PoolSpec;
	import cydo.server.config_resolution : resolveConfig;

	foreach (member, displayName; ["pi": "Pi", "opencode": "OpenCode"])
	{
		CydoConfig config;
		config.default_agent = "codex";
		config.agents["codex"] = AgentConfig.init;
		config.agents.pools["reviewers"] = AgentPoolConfig(null, PoolSpec(["codex", member], PoolStrategy.round_robin));
		auto error = collectException(resolveConfig(config, Platform.windows));
		assert(error !is null);
		assert(error.msg == "agents[reviewers].pool.members: member '" ~ member ~ "': "
			~ displayName ~ " agent driver is unsupported on Windows", error.msg);
	}
}
