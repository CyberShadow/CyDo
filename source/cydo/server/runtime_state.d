module cydo.server.runtime_state;

import std.algorithm : sort, uniq;
import std.exception : enforce;
import std.typecons : Nullable;

import cydo.agent.contract : Agent;
import cydo.agent.resolver : agentMembers, createConfiguredAgent, displayNameForDriver, isPoolName, tryCreateConfiguredAgent;
import cydo.domain.agents.pool_selection : PoolAllocator;
import cydo.protocol : AgentAvailability, AgentInfoEntry, ModelChoice, PoolStrategy;
import cydo.runtime.config : AgentConfig, CydoConfig, ModelSpec, SandboxConfig, driverSupportsEffort;
import cydo.runtime.launch.sandbox : resolveExecutablePath;
import cydo.runtime.launch.sandbox_resolver : renderResolvedEnv, resolveIsolationFlags;
import cydo.runtime.launch.types : AgentScopeHost, ResolvedSandbox, TaskIsolationOverrides;
import cydo.workflow.history.native_history : PreparedNativeHistoryEnv;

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

	Agent tryAgentByName(string name)
	{
		if (auto agent = registeredAgent(name))
			return agent;
		auto a = tryCreateConfiguredAppAgent(name);
		if (!a)
			return null;
		adoptAgent(name, a);
		return a;
	}

	private Agent decorateConfiguredAgent(Agent a, ref AgentConfig ac)
	{
		a.setModelAliases(ac.model_aliases);
		host.wireAgentTools(a);
		return a;
	}

	Agent createConfiguredAppAgent(ref CydoConfig config, string agentName)
	{
		auto ac = agentName in config.agents;
		assert(ac !is null);
		return decorateConfiguredAgent(createConfiguredAgent(config, agentName), *ac);
	}

	/// Create an Agent by user-chosen agent name (config.agents key).
	/// Returns null if the name isn't in config.agents.
	Agent tryCreateConfiguredAppAgent(string agentName)
	{
		auto ac = agentName in config.agents;
		if (!ac)
			return null;
		return decorateConfiguredAgent(tryCreateConfiguredAgent(config, agentName), *ac);
	}

	ModelSpec describeModelClass(string agentName, Agent view, string modelClass)
	{
		enforce(view !is null, "Unknown configured agent: " ~ agentName);
		if (!isPoolName(config, agentName))
			return view.resolveModelSpec(modelClass);

		ModelSpec agreed;
		try
		{
			foreach (index, member; agentMembers(config, agentName))
			{
				auto spec = tryAgentByName(member).resolveModelSpec(modelClass);
				if (index == 0)
					agreed = spec;
				else if (agreed != spec)
					return ModelSpec.init;
			}
		}
		catch (Exception)
			return ModelSpec.init;
		return agreed;
	}

	AgentInfoEntry[] snapshotAgentEntries()
	{
		import std.conv : to;
		import std.algorithm : find;

		AgentInfoEntry[] entries;
		size_t[string] memberIndices;
		foreach (name, ref ac; config.agents)
		{
			// Build merged env: global sandbox.env → per-agent sandbox.env
			// (per-agent layered on top, matching resolveSandbox launch logic).
			ResolvedSandbox sandbox;
			foreach (k, v; config.sandbox.env)
				sandbox.env[k] = v;
			foreach (k, v; ac.sandbox.env)
				sandbox.env[k] = v;

			auto driver = ac.driver.value;  // SetInfo: post-overlay always set
			auto a = registeredAgent(name);
			if (a is null)
				a = createConfiguredAppAgent(config, name);

			auto availability = AgentAvailability.unavailable;
			string reason;
			try
				renderResolvedEnv(sandbox.env);
			catch (Exception e)
				reason = e.msg;
			if (reason is null)
			{
				resolveIsolationFlags(sandbox, config.sandbox, ac.sandbox,
					SandboxConfig.init, TaskIsolationOverrides.init);
				reason = a.unavailableReason(sandbox);
				if (reason is null)
				{
					auto executable = a.executableName(sandbox.env);
					if (resolveExecutablePath(executable, sandbox.env).length)
						availability = AgentAvailability.available;
					else
					{
						availability = AgentAvailability.not_installed;
						reason = executable ~ " was not found";
					}
				}
			}

			// Display name resolution priority:
			//   1. ac.display_name (user-configured override)
			//   2. driver registry's display name (e.g. "Claude Code")
			string displayName = displayNameForDriver(driver);
			if (ac.display_name.length > 0)
				displayName = ac.display_name;

			ModelChoice[] models;
			foreach (modelName; sort(["small", "medium", "large"] ~ ac.model_aliases.keys).uniq)
			{
				auto model = a.resolveModelSpec(modelName);
				models ~= ModelChoice(modelName, model.model is null ? "" : model.model,
					model.effort is null ? "" : model.effort);
			}

			memberIndices[name] = entries.length;
			entries ~= AgentInfoEntry(
				name,
				to!string(driver),
				displayName,
				availability,
				reason,
				driverSupportsEffort(driver),
				a.supportsLiveModelChange,
				models,
			);
		}
		foreach (name, ref pool; config.agents.pools)
		{
			auto members = pool.pool.members;
			auto unavailable = members.find!(member =>
				entries[memberIndices[member]].availability != AgentAvailability.available);
			auto availability = AgentAvailability.available;
			string reason;
			if (unavailable.length)
			{
				auto member = entries[memberIndices[unavailable[0]]];
				availability = member.availability;
				reason = member.name ~ ": " ~ member.unavailable_reason;
			}
			auto agent = tryAgentByName(members[0]);
			string[] classes = ["small", "medium", "large"];
			foreach (member; members)
				classes ~= config.agents[member].model_aliases.keys;
			ModelChoice[] models;
			foreach (modelClass; classes.sort.uniq)
			{
				auto spec = describeModelClass(name, agent, modelClass);
				models ~= ModelChoice(modelClass, spec.model is null ? "" : spec.model,
					spec.effort is null ? "" : spec.effort);
			}
			entries ~= AgentInfoEntry(
				name,
				agent.driver.to!string,
				pool.display_name.length ? pool.display_name : name,
				availability,
				reason,
				driverSupportsEffort(agent.driver),
				agent.supportsLiveModelChange,
				models,
				members,
				Nullable!PoolStrategy(pool.pool.strategy),
			);
		}

		return entries;
	}

	version (unittest)
	{
		ref CydoConfig testConfig() return => config;
		ref Agent[string] testAgentsByName() return => agentsByName;
	}
}

@("An unavailable Pi executable is disabled in the picker")
unittest
{
	import cydo.foundation.testing : ScopedEnv, TestDir;
	import std.path : buildPath;
	import cydo.server.config_resolution : resolveConfig;
	import std.algorithm : find;

	auto scratch = TestDir("pi-picker");
	auto state = new RuntimeState(scratch.path, RuntimeStateHost(wireAgentTools: (Agent) {}));
	resolveConfig(state.config);
	foreach (overridePath; [null, buildPath(scratch.path, "missing-pi")])
	{
		auto missing = ScopedEnv(["CYDO_PI_BIN": overridePath, "PATH": scratch.path]);
		auto pi = state.snapshotAgentEntries().find!(agent => agent.name == "pi");
		assert(pi.length > 0);
		assert(pi[0].driver == "pi" && pi[0].availability == AgentAvailability.not_installed);
		assert(state.config.default_agent == "claude");
	}
}

@("Agent snapshots report rendered driver reasons and pools report their first unavailable member")
unittest
{
	import cydo.foundation.testing : ScopedEnv, TestDir;
	import std.path : buildPath;
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.server.config_resolution : resolveConfig;
	import cydo.workflow.sessions.task_runner : AvailabilityTestAgent;
	import std.algorithm : find;
	import std.range : front;

	enum reason = "This agent is disabled by configuration";
	auto scratch = TestDir("agent-availability");
	auto state = new RuntimeState(scratch.path, RuntimeStateHost(wireAgentTools: (Agent) {}));
	resolveConfig(state.config);
	state.config.agents["blocked"] = state.config.agents["claude"];
	state.config.agents["blocked"].sandbox.env = [
		"CYDO_TEST_AGENT_UNAVAILABLE_REASON": "{{ env.CYDO_TEST_AVAILABILITY_MESSAGE }}",
	];
	state.agentsByName["blocked"] = new AvailabilityTestAgent;
	state.config.agents.pools["rotation"] = AgentPoolConfig(null,
		PoolSpec(["blocked", "claude"], PoolStrategy.round_robin));
	auto env = ScopedEnv([
		"CYDO_TEST_AVAILABILITY_MESSAGE": reason,
		"CYDO_CLAUDE_BIN": buildPath(scratch.path, "missing-claude"),
	]);

	auto entries = state.snapshotAgentEntries();
	auto blocked = entries.find!(entry => entry.name == "blocked").front;
	assert(blocked.availability == AgentAvailability.unavailable);
	assert(blocked.unavailable_reason == reason);
	auto missing = entries.find!(entry => entry.name == "claude").front;
	assert(missing.availability == AgentAvailability.not_installed);
	auto pool = entries.find!(entry => entry.name == "rotation").front;
	assert(pool.availability == AgentAvailability.unavailable);
	assert(pool.unavailable_reason == "blocked: " ~ reason);
}

unittest // Configured agent lookups cache successful results and honor adoption.
{
	import std.file : write;
	import cydo.foundation.testing : TestDir;
	import cydo.runtime.config : configPath;
	import cydo.server.config_resolution : loadRuntimeConfig;

	auto scratch = TestDir("runtime-state-registry");
	write(configPath(scratch.path), "workspaces: {}\n"
		~ "agents: {worker: {driver: claude}}\n");

	Agent[] wired;
	auto state = new RuntimeState(scratch.path,
		RuntimeStateHost(wireAgentTools: (Agent agent) { wired ~= agent; }));
	state.testConfig = loadRuntimeConfig(scratch.path);
	assert(state.registeredAgent("worker") is null);

	auto first = state.tryAgentByName("worker");
	assert(first !is null);
	assert(state.registeredAgent("worker") is first);
	assert(state.tryAgentByName("worker") is first);
	assert(wired.length == 1 && wired[0] is first);

	assert(state.tryAgentByName("missing") is null);
	assert("missing" !in state.agentsByName);
	assert(state.agentsByName.length == 1);
	assert(wired.length == 1);

	auto replacement = state.createConfiguredAppAgent(state.testConfig, "worker");
	assert(replacement !is null && replacement !is first);
	state.adoptAgent("worker", replacement);
	assert(state.registeredAgent("worker") is replacement);
	assert(state.tryAgentByName("worker") is replacement);
}
