module cydo.server.runtime_state;

import cydo.agent.contract : Agent;
import cydo.domain.agents.pool_selection : PoolAllocator;
import cydo.runtime.config : CydoConfig;
import cydo.runtime.launch.types : AgentScopeHost;
import cydo.workflow.history.native_history : PreparedNativeHistoryEnv;
import std.typecons : Nullable;

package(cydo):

struct RuntimeStateHost
{
	void delegate(Agent agent) wireAgentTools;
}

final class RuntimeState
{
	private string configDir;
	private RuntimeStateHost host;
	private Agent[string] agentsByName;
	PoolAllocator poolAllocator;
	CydoConfig config;
	PreparedNativeHistoryEnv nativeHistoryEnv;
	Nullable!AgentScopeHost agentScopeHost;
	version (linux)
		package(cydo.server) string pauseUnavailableReason_;
	else
		private enum pauseUnavailableReason_ =
			"Pausing a running agent needs Linux and CyDo running as a systemd user service";

	string pauseUnavailableReason() const
	{
		return pauseUnavailableReason_;
	}

	this(string configDir, RuntimeStateHost host)
	{
		this.configDir = configDir;
		this.host = host;
	}

	Agent registeredAgent(string name)
	{
		return agentsByName.get(name, null);
	}

	auto registeredAgents()
	{
		import std.algorithm : map;

		return agentsByName.byValue.map!(agent => agent);
	}

	void adoptAgent(string name, Agent agent)
	{
		agentsByName[name] = agent;
	}

	void replaceAgents(Agent[string] agents)
	{
		agentsByName = agents;
	}

	void prepareNativeHistoryEnv()
	{
		nativeHistoryEnv = PreparedNativeHistoryEnv(config, agentsByName);
	}

	version (unittest)
	{
		ref CydoConfig testConfig() return => config;
		ref Agent[string] testAgentsByName() return => agentsByName;
	}
}
