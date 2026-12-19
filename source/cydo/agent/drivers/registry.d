module cydo.agent.drivers.registry;

import cydo.foundation.platform.features : Feature, Platform, currentPlatform, registeredDriverFeature, supportsFeature;

import cydo.agent.contract : Agent;
import std.algorithm : filter;

struct AgentRegistration
{
	string name;         // "claude", "codex", "copilot"
	string displayName;  // "Claude Code", "Codex", "Copilot"
	Agent function() create;
	Feature feature;
}

private AgentRegistration registerDriver(string name)(string displayName, Agent function() create)
{
	enum feature = registeredDriverFeature(name);
	static assert(!feature.isNull, "Registered driver '" ~ name ~ "' is missing from the platform feature table");
	return AgentRegistration(name, displayName, create, feature.get);
}

/// The agent registry. To add a new agent, add an entry here.
immutable agentRegistry = [
	registerDriver!"claude"("Claude Code",
		function Agent() { import cydo.agent.drivers.claude : ClaudeCodeAgent; return new ClaudeCodeAgent(); },
	),
	registerDriver!"codex"("Codex",
		function Agent() { import cydo.agent.drivers.codex : CodexAgent; return new CodexAgent(); },
	),
	registerDriver!"copilot"("Copilot",
		function Agent() { import cydo.agent.drivers.copilot : CopilotAgent; return new CopilotAgent(); },
	),
	registerDriver!"pi"("Pi",
		function Agent() { import cydo.agent.drivers.pi : PiAgent; return new PiAgent(); },
	),
	registerDriver!"agy"("Antigravity",
		function Agent() { import cydo.agent.drivers.agy : AgyAgent; return new AgyAgent(); },
	),
	registerDriver!"opencode"("OpenCode",
		function Agent() { import cydo.agent.drivers.opencode : OpencodeAgent; return new OpencodeAgent(); },
	),
];

auto availableAgentDrivers(Platform platform = currentPlatform)
{
	return agentRegistry.filter!(entry => supportsFeature(entry.feature, platform));
}

bool isRegisteredAgent(string name)
{
	foreach (ref registration; agentRegistry)
		if (registration.name == name)
			return true;
	return false;
}
