module cydo.server.runtime_state;

import std.algorithm : sort, uniq;
import std.exception : enforce;
import std.logger : infof, warningf;
import std.typecons : Nullable;

import cydo.agent.contract : Agent;
import cydo.agent.resolver : agentMembers, createConfiguredAgent, displayNameForDriver, isConfiguredAgentName, isPoolName, tryCreateConfiguredAgent;
import cydo.domain.agents.pool_selection : PoolAllocator;
import cydo.protocol : AgentAvailability, AgentInfoEntry, ModelChoice, PoolStrategy;
import cydo.runtime.config : AgentConfig, CydoConfig, ModelSpec, SandboxConfig, configPath, driverSupportsEffort, agentLimitsConfigured;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
import cydo.runtime.image.converter : HeicConverter, createHeicConverter;
import cydo.runtime.launch.sandbox : resolveExecutablePath;
import cydo.foundation.platform.process : mergeProcessEnvironment;
import cydo.runtime.launch.sandbox_resolver : globalUsesBwrap, renderResolvedEnv, resolveIsolationFlags;
import cydo.runtime.launch.types : AgentScopeHost, ResolvedSandbox, RuntimeDirBase, TaskIsolationOverrides;
import cydo.server.config_resolution : loadRuntimeConfig;
import cydo.web.snapshots : buildServerStatus;
import cydo.workflow.history.native_history : PreparedNativeHistoryEnv;

version (linux) import cydo.runtime.launch.agent_scope :
	AgentScopeProbeRequest, agentScopeProbeRequest, probeAgentScopeHost;

package(cydo):

struct RuntimeStateHost
{
	void delegate(string path) watchCustomCss;
	void delegate(const(string)[] delegate(string) candidate,
		bool delegate(string) keepsAgentKind) checkTaskTypeAgents;
	bool delegate() authEnabled;
	string delegate() webDistDir;
	RuntimeDirBase delegate() runtimeBase;
	void delegate(string payload) broadcast;
}

struct ConfigReload
{
	string rejection;
	bool authLifetimeChanged;
	bool pauseUnavailableReasonChanged;
}

final class RuntimeState
{
	private string configDir;
	private RuntimeStateHost host;
	private Agent[string] agentsByName;
	private HeicConverter heicConverter_;
	PoolAllocator poolAllocator;
	CydoConfig config;
	PreparedNativeHistoryEnv nativeHistoryEnv;
	Nullable!AgentScopeHost agentScopeHost;
	version (linux)
		private string pauseUnavailableReason_;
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

	void loadConfig()
	{
		config = loadRuntimeConfig(configDir);
	}

	PoolAllocator.PreparedConfig preparePools(ref CydoConfig candidate)
	{
		import std.datetime : Clock;

		if (poolAllocator is null)
			poolAllocator = new PoolAllocator;
		try
			return poolAllocator.prepare(candidate.agents, Clock.currTime.toUnixTime);
		catch (Exception e)
			throw new ConfigFileException(ConfigErrorKind.invalid, configPath(configDir), e.msg);
	}

	version (linux) void probeAgentScopes()
	{
		const requireHost = agentLimitsConfigured(config);
		auto probe = probeScopes(config, requireHost);
		agentScopeHost = probe.host;
		pauseUnavailableReason_ = probe.reason;
		if (probe.host.isNull)
			infof("Agent scopes unavailable: %s", probe.reason);
		else if (requireHost)
			infof("Agent limits use %s (bound to %s)", probe.host.get.slice, probe.host.get.boundUnit);
		else
			infof("Agent scopes use %s (bound to %s)", probe.host.get.slice, probe.host.get.boundUnit);
	}

	version (linux) private immutable(AgentScopeProbeRequest) buildScopeProbeRequest(
		const ref CydoConfig candidate, bool requireHost, out string unavailableReason)
	{
		try
			return agentScopeProbeRequest(configDir, candidate, requireHost);
		catch (Exception e)
		{
			if (requireHost)
				throw e;
			unavailableReason = e.msg;
			return AgentScopeProbeRequest.init;
		}
	}

	version (linux) private auto probeScopes(const ref CydoConfig candidate, bool requireHost)
	{
		string unavailableReason;
		auto request = buildScopeProbeRequest(candidate, requireHost, unavailableReason);
		if (unavailableReason.length)
		{
			typeof(probeAgentScopeHost(request)) result;
			result.reason = unavailableReason;
			return result;
		}
		return probeAgentScopeHost(request);
	}

	void createAgents()
	{
		foreach (name, ref ac; config.agents)
			agentsByName[name] = createConfiguredAppAgent(config, name);
		nativeHistoryEnv = PreparedNativeHistoryEnv(config, agentsByName);
	}

	void configureHeicConverter()
	{
		HeicConverter converter;
		converter = createHeicConverter(globalUsesBwrap(config.sandbox), host.runtimeBase(), {
			if (heicConverter_ is converter)
				broadcastServerStatus();
		});
		auto previous = heicConverter_;
		heicConverter_ = converter;
		if (previous !is null)
			previous.retire();
	}

	HeicConverter heicConverter() => heicConverter_;

	string serverStatusMessage()
	{
		return buildServerStatus(
			host.authEnabled(),
			config.dev_mode,
			host.webDistDir(),
			config.ui,
			heicConverter.status,
		);
	}

	void broadcastServerStatus()
	{
		host.broadcast(serverStatusMessage());
	}

	ConfigReload reload()
	{
		CydoConfig candidate;
		Nullable!AgentScopeHost candidateHost;
		version (linux)
			string candidatePauseUnavailableReason;
		Agent[string] planned;
		string[] reused;
		PoolAllocator.PreparedConfig pools;
		try
		{
			candidate = loadRuntimeConfig(configDir, host.watchCustomCss);
			host.checkTaskTypeAgents(name => agentMembers(candidate, name),
				name => isConfiguredAgentName(config, name) == isConfiguredAgentName(candidate, name)
					&& isPoolName(config, name) == isPoolName(candidate, name));
			pools = preparePools(candidate);
			foreach (name, ref ac; candidate.agents)
			{
				auto existing = name in agentsByName;
				auto old = name in config.agents;
				if (existing && old && old.driver.value == ac.driver.value
					&& old.sandbox.env == ac.sandbox.env)
				{
					planned[name] = *existing;
					reused ~= name;
				}
				else
					planned[name] = createConfiguredAppAgent(candidate, name);
			}
			version (linux)
			{
				try
				{
					const requireHost = agentLimitsConfigured(candidate);
					auto probe = probeScopes(candidate, requireHost);
					if (requireHost && !probe.host.isNull)
						infof("Agent limits use %s (bound to %s)", probe.host.get.slice, probe.host.get.boundUnit);
					candidateHost = probe.host;
					candidatePauseUnavailableReason = probe.reason;
				}
				catch (Exception e)
					throw new ConfigFileException(ConfigErrorKind.invalid, configPath(configDir), e.msg);
			}
		}
		catch (ConfigFileException e)
		{
			warningf("Config reload rejected; keeping the current config: %s", e.msg);
			return ConfigReload(rejection: e.msg);
		}

		const jailChanged = globalUsesBwrap(config.sandbox) != globalUsesBwrap(candidate.sandbox);
		auto result = ConfigReload(
			authLifetimeChanged: candidate.auth.lifetimeSeconds() != config.auth.lifetimeSeconds());
		auto historyEnv = PreparedNativeHistoryEnv(candidate, planned);
		config = candidate;
		nativeHistoryEnv = historyEnv;
		poolAllocator.commit(pools);
		if (jailChanged)
			configureHeicConverter();
		agentScopeHost = candidateHost;
		version (linux)
		{
			if (candidatePauseUnavailableReason != pauseUnavailableReason_)
			{
				pauseUnavailableReason_ = candidatePauseUnavailableReason;
				if (pauseUnavailableReason_.length)
					infof("Agent scopes unavailable: %s", pauseUnavailableReason_);
				result.pauseUnavailableReasonChanged = true;
			}
		}
		foreach (name; reused)
		{
			planned[name].setModelAliases(config.agents[name].model_aliases);
			planned[name].setSystemKeyword(config.system_keyword);
		}
		agentsByName = planned;
		return result;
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
			mergeProcessEnvironment(sandbox.env, config.sandbox.env);
			mergeProcessEnvironment(sandbox.env, ac.sandbox.env);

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
					version (Windows) auto resolved = resolveExecutablePath(executable, sandbox.env, reason);
					else auto resolved = resolveExecutablePath(executable, sandbox.env);
					if (resolved.length)
						availability = AgentAvailability.available;
					else if (reason is null)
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
				a.supportsSteering,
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
				agent.supportsSteering,
				models,
				members,
				Nullable!PoolStrategy(pool.pool.strategy),
			);
		}

		return entries;
	}

	version (unittest)
	{
		ref HeicConverter testHeicConverter() return => heicConverter_;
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
	auto state = new RuntimeState(scratch.path, RuntimeStateHost());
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
	auto state = new RuntimeState(scratch.path, RuntimeStateHost());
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

	auto state = new RuntimeState(scratch.path, RuntimeStateHost());
	state.testConfig = loadRuntimeConfig(scratch.path);
	assert(state.registeredAgent("worker") is null);

	auto first = state.tryAgentByName("worker");
	assert(first !is null);
	assert(state.registeredAgent("worker") is first);
	assert(state.tryAgentByName("worker") is first);

	assert(state.tryAgentByName("missing") is null);
	assert("missing" !in state.agentsByName);
	assert(state.agentsByName.length == 1);

	auto replacement = state.createConfiguredAppAgent(state.testConfig, "worker");
	assert(replacement !is null && replacement !is first);
	state.adoptAgent("worker", replacement);
	assert(state.registeredAgent("worker") is replacement);
	assert(state.tryAgentByName("worker") is replacement);
}

unittest // Rejected reloads preserve the accepted config, agents, and native history environment.
{
	import std.algorithm : canFind;
	import std.file : write;
	import cydo.foundation.testing : TestDir;
	import cydo.runtime.config : configPath;
	import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;

	enum agents = "workspaces: {}\nagents: {worker: {driver: claude}}\n";
	auto scratch = TestDir("runtime-state-rejection");
	auto path = configPath(scratch.path);
	write(path, agents ~ "default_agent: worker\nsandbox: {env: {HOME: /old-home}}\n");

	size_t validationCalls;
	auto state = new RuntimeState(scratch.path, RuntimeStateHost(
		watchCustomCss: (string cssPath) {},
		checkTaskTypeAgents: (const(string)[] delegate(string) candidate, bool delegate(string) keepsAgentKind)
		{
			++validationCalls;
			throw new ConfigFileException(ConfigErrorKind.invalid, path, "Task type rejected the candidate");
		}));
	state.loadConfig();
	state.createAgents();
	auto acceptedConfig = state.config;
	auto acceptedAgents = state.agentsByName.dup;
	auto acceptedHistoryEnv = state.nativeHistoryEnv;

	void assertUnchanged()
	{
		assert(state.config == acceptedConfig);
		assert(state.agentsByName.length == acceptedAgents.length);
		foreach (name, agent; acceptedAgents)
			assert(state.registeredAgent(name) is agent, name);
		assert(state.nativeHistoryEnv == acceptedHistoryEnv);
	}

	write(path, agents ~ "default_agent: missing\nsandbox: {env: {HOME: /new-home}}\n");
	auto invalidConfig = state.reload();
	assert(invalidConfig.rejection.canFind("default_agent"));
	assert(validationCalls == 0);
	assertUnchanged();

	write(path, agents ~ "default_agent: worker\nsandbox: {env: {HOME: /new-home}}\n");
	auto invalidTaskType = state.reload();
	assert(invalidTaskType.rejection.canFind("Task type rejected the candidate"));
	assert(validationCalls == 1);
	assertUnchanged();
}

unittest // Reload reuses, replaces, removes, and adds agents according to the candidate.
{
	import cydo.foundation.json : jsonParse;
	import cydo.protocol : ItemStartedEvent, translatedEventHead;
	import std.file : write;
	import cydo.foundation.testing : TestDir;
	import cydo.runtime.config : AgentDriver, configPath;

	enum original = "workspaces: {}\ndefault_agent: retained\nsystem_keyword: SYSTEM\nagents:\n"
		~ "  retained: {driver: copilot, model_aliases: {large: before}}\n"
		~ "  changed-driver: {driver: claude}\n"
		~ "  changed-env: {driver: claude, sandbox: {env: {RELOAD_ENV: before}}}\n"
		~ "  removed: {driver: claude}\n";
	enum candidate = "workspaces: {}\ndefault_agent: retained\nsystem_keyword: CYDO\nagents:\n"
		~ "  retained: {driver: copilot, model_aliases: {large: after}}\n"
		~ "  changed-driver: {driver: codex}\n"
		~ "  changed-env: {driver: claude, sandbox: {env: {RELOAD_ENV: after}}}\n"
		~ "  added: {driver: claude}\n";
	auto scratch = TestDir("runtime-state-agent-planning");
	auto path = configPath(scratch.path);
	write(path, original);
	auto state = new RuntimeState(scratch.path, RuntimeStateHost(
		watchCustomCss: (string cssPath) {},
		checkTaskTypeAgents: (const(string)[] delegate(string) members, bool delegate(string) keepsAgentKind) {}));
	state.loadConfig();
	state.createAgents();

	auto retained = state.registeredAgent("retained");
	auto oldDriver = state.registeredAgent("changed-driver");
	auto oldEnv = state.registeredAgent("changed-env");
	assert(state.registeredAgent("removed") !is null);
	assert(state.registeredAgent("added") is null);
	assert(retained.resolveModelSpec("large").model == "before");

	// Copilot excludes system-framed messages from its replayed user turn boundaries.
	void assertUserBoundary(string expected)
	{
		auto replay = retained.createHistoryReplay();
		string[] anchors;
		foreach (lineNum, line; [
			`{"type":"user.message","id":"system","data":{"content":"[SYSTEM: bootstrap]"}}`,
			`{"type":"user.message","id":"cydo","data":{"content":"[CYDO: bootstrap]"}}`])
		{
			foreach (row; replay.translateHistoryLine(line, cast(int) lineNum + 1))
			{
				if (translatedEventHead(row.translated).type != "item/started")
					continue;
				auto boundary = jsonParse!ItemStartedEvent(row.translated).history_boundary;
				if (boundary.anchor.length)
					anchors ~= boundary.anchor;
			}
		}
		assert(anchors == [expected]);
	}
	assertUserBoundary("cydo");

	write(path, candidate);
	auto result = state.reload();
	assert(result.rejection is null, result.rejection);
	assert(state.registeredAgent("retained") is retained);
	assert(retained.resolveModelSpec("large").model == "after");
	assertUserBoundary("system");

	auto changedDriver = state.registeredAgent("changed-driver");
	assert(changedDriver !is null && changedDriver !is oldDriver);
	assert(changedDriver.driver == AgentDriver.codex);
	auto changedEnv = state.registeredAgent("changed-env");
	assert(changedEnv !is null && changedEnv !is oldEnv);
	auto added = state.registeredAgent("added");
	assert(added !is null);
	assert("removed" !in state.agentsByName);
}

unittest // Reload reports changes to effective auth lifetime.
{
	import std.file : write;
	import cydo.foundation.testing : TestDir;
	import cydo.runtime.config : configPath;

	enum base = "workspaces: {}\nagents: {worker: {driver: claude}}\n";
	enum shortLifetime = "auth: {session_lifetime: {hours: 2}}\n";
	enum longLifetime = "auth: {session_lifetime: {hours: 3}}\n";
	auto scratch = TestDir("runtime-state-reload-flags");
	auto path = configPath(scratch.path);
	write(path, base ~ shortLifetime);
	auto state = new RuntimeState(scratch.path, RuntimeStateHost(
		watchCustomCss: (string cssPath) {},
		checkTaskTypeAgents: (const(string)[] delegate(string) candidate, bool delegate(string) keepsAgentKind) {}));
	state.loadConfig();
	state.createAgents();

	void assertAuthLifetimeChanged(string options, bool authChanged)
	{
		write(path, base ~ options);
		auto result = state.reload();
		assert(result.rejection is null, result.rejection);
		assert(result.authLifetimeChanged == authChanged, options);
	}

	assertAuthLifetimeChanged(longLifetime, true);
	assertAuthLifetimeChanged(longLifetime, false);
}

unittest // Server status reflects the host, loaded config, and current HEIC converter.
{
	import cydo.foundation.json : jsonParse;
	import std.file : write;
	import cydo.foundation.testing : TestDir;
	import cydo.protocol : ServerStatusMessage;
	import cydo.runtime.config : configPath;
	import cydo.runtime.image.converter : HeicConversionStatus, UnavailableHeicConverter;

	auto scratch = TestDir("runtime-state-server-status");
	auto dist = scratch.path ~ "/";
	write(dist ~ "index.html", `<script src="/_/assets/index-fixture.js"></script>`);
	write(configPath(scratch.path), "workspaces: {}\nagents: {worker: {driver: claude}}\n"
		~ "dev_mode: true\nui: {history: {initial_events: 50}}\n");
	string[] broadcasts;
	auto state = new RuntimeState(scratch.path, RuntimeStateHost(
		authEnabled: () => true,
		webDistDir: () => dist,
		broadcast: (string payload) { broadcasts ~= payload; }));
	state.loadConfig();
	state.createAgents();
	state.testHeicConverter() = new UnavailableHeicConverter("x");

	auto message = state.serverStatusMessage();
	auto status = message.jsonParse!ServerStatusMessage;
	assert(status.type == "server_status");
	assert(status.auth_enabled);
	assert(status.dev_mode);
	assert(status.build_id == "fixture");
	assert(status.ui.history.initial_events == 50);
	assert(status.heic_conversion == HeicConversionStatus(false, "x"));

	state.broadcastServerStatus();
	assert(broadcasts == [message]);
}

unittest // Reload replaces and retires the HEIC converter only when effective jail use changes.
{
	import ae.utils.promise : Promise;
	import std.file : write;
	import cydo.foundation.testing : ScopedEnv, TestDir;
	import cydo.runtime.config : configPath;
	import cydo.runtime.image.converter : HeicConversionStatus, HeicConverter, UnavailableHeicConverter;
	import cydo.runtime.launch.types : RuntimeDirBase;

	final class RecordingConverter : HeicConverter
	{
		size_t retireCalls;

		override @property HeicConversionStatus status()
		{
			return HeicConversionStatus(true);
		}

		override void retire() { ++retireCalls; }

		override Promise!(immutable(ubyte)[]) toJpeg(immutable(ubyte)[] input)
		{
			assert(0, "Reload should not submit a conversion");
		}
	}

	enum base = "workspaces: {}\nagents: {worker: {driver: claude}}\n";
	enum stillJailed = "sandbox: {isolate_filesystem: false, isolate_processes: true}\n";
	enum unjailed = "sandbox: {isolate_filesystem: false, isolate_processes: false}\n";
	auto scratch = TestDir("runtime-state-heic-reload");
	auto path = configPath(scratch.path);
	write(path, base);
	auto state = new RuntimeState(scratch.path, RuntimeStateHost(
		watchCustomCss: (string cssPath) {},
		checkTaskTypeAgents: (const(string)[] delegate(string) candidate, bool delegate(string) keepsAgentKind) {},
		runtimeBase: () => RuntimeDirBase(scratch.path, "runtime")));
	state.loadConfig();
	state.createAgents();
	auto previous = new RecordingConverter;
	state.testHeicConverter() = previous;

	// Force the converter factory's unavailable path regardless of installed tools.
	auto env = ScopedEnv(["PATH": scratch.path]);
	write(path, base ~ stillJailed);
	auto result = state.reload();
	assert(result.rejection is null, result.rejection);
	assert(state.heicConverter is previous);
	assert(previous.retireCalls == 0);

	write(path, base ~ unjailed);
	result = state.reload();
	assert(result.rejection is null, result.rejection);
	auto replacement = state.heicConverter;
	assert(cast(UnavailableHeicConverter) replacement !is null);
	assert(previous.retireCalls == 1);

	result = state.reload();
	assert(result.rejection is null, result.rejection);
	assert(state.heicConverter is replacement);
	assert(previous.retireCalls == 1);
}
