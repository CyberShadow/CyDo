module cydo.agent.drivers.registry;

import cydo.agent.contract : Agent;

struct AgentRegistration
{
	string name;         // "claude", "codex", "copilot"
	string displayName;  // "Claude Code", "Codex", "Copilot"
	Agent function() create;
}

/// The agent registry. To add a new agent, add an entry here.
immutable agentRegistry = [
	AgentRegistration("claude", "Claude Code",
		function Agent() { import cydo.agent.drivers.claude : ClaudeCodeAgent; return new ClaudeCodeAgent(); },
	),
	AgentRegistration("codex", "Codex",
		function Agent() { import cydo.agent.drivers.codex : CodexAgent; return new CodexAgent(); },
	),
	AgentRegistration("copilot", "Copilot",
		function Agent() { import cydo.agent.drivers.copilot : CopilotAgent; return new CopilotAgent(); },
	),
	AgentRegistration("pi", "Pi",
		function Agent() { import cydo.agent.drivers.pi : PiAgent; return new PiAgent(); },
	),
	AgentRegistration("agy", "Antigravity",
		function Agent() { import cydo.agent.drivers.agy : AgyAgent; return new AgyAgent(); },
	),
	AgentRegistration("opencode", "OpenCode",
		function Agent() { import cydo.agent.drivers.opencode : OpencodeAgent; return new OpencodeAgent(); },
	),
];

bool isRegisteredAgent(string name)
{
	foreach (ref registration; agentRegistry)
		if (registration.name == name)
			return true;
	return false;
}
