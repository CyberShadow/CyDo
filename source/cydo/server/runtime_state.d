module cydo.server.runtime_state;

import std.algorithm : sort, uniq;
import std.exception : enforce;
import std.logger : infof, warningf;
import std.typecons : Nullable;

import ae.net.asockets : onNextTick, socketManager;
import ae.utils.promise : Promise, resolve;
import ae.utils.statequeue : StateQueue;

import cydo.agent.contract : Agent;
import cydo.agent.resolver : agentLeaves, createConfiguredAgent, displayNameForDriver, isConfiguredAgentName, isPoolName, tryCreateConfiguredAgent;
import cydo.domain.agents.pool_selection : PoolAllocator;
import cydo.domain.storage.persistence : Persistence;
import cydo.protocol : AgentAvailability, AgentInfoEntry, ModelChoice, PoolStrategy;
import cydo.runtime.config : AgentConfig, CydoConfig, ModelSpec, SandboxConfig, configPath, driverSupportsEffort, agentLimitsConfigured;
import cydo.runtime.config.yaml : ConfigErrorKind, ConfigFileException;
import cydo.runtime.image.converter : HeicConverter, createHeicConverter;
import cydo.runtime.launch.sandbox : resolveExecutablePath;
import cydo.foundation.platform.process : mergeProcessEnvironment;
import cydo.runtime.launch.sandbox_resolver : globalUsesBwrap, renderResolvedEnv, resolveIsolationFlags;
import cydo.runtime.launch.types : AgentScopeHost, ResolvedSandbox, RuntimeDirBase, TaskIsolationOverrides;
import cydo.server.config_resolution : loadRuntimeConfig, prepareRuntimePools;
import cydo.web.snapshots : buildServerStatus;
import cydo.workflow.history.native_history : HistoryIndexScans, PreparedNativeHistoryEnv, historyIndexTargets, prepareHistoryIndexesNow;
import cydo.domain.usage.token_usage : TokenUsageProducer, TokenUsageObservation;
import cydo.workflow.usage.history : UsageHistory, UsageHistoryQueries;
import cydo.workflow.usage.service : PlanUsageService;

version (unittest) import cydo.foundation.testing : drainNextTicks;
version (linux) import ae.utils.promise.concurrency : threadAsync;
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
	void delegate(ConfigReload delegate() commit) applyReload;
	void delegate() syncConfigEditor;
}

struct ConfigReload
{
	string rejection;
	bool authLifetimeChanged;
	bool pauseUnavailableReasonChanged;
}

struct AgentScopeProbeOutcome
{
	Nullable!AgentScopeHost host;
	string reason;
	string rejection;
}

private struct PreparedReload
{
	CydoConfig candidate;
	PoolAllocator.PreparedConfig pools;
	AgentScopeProbeOutcome probe;
	string rejection;
}

final class RuntimeState
{
	private string configDir;
	private RuntimeStateHost host;
	private Agent[string] agentsByName;
	private HeicConverter heicConverter_;
	private UsageHistory usageHistory_;
	private string[string] removedAccountLabels_;
	private ulong requestedGeneration_;
	private StateQueue!ulong reloads_;
	private HistoryIndexScans historyIndexScans_;
	private bool reloadsClosed_;
	version (linux)
	{
		private alias ProbeRunner = Promise!AgentScopeProbeOutcome delegate(immutable AgentScopeProbeRequest);
		private ProbeRunner runProbe_;
	}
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
		reloads_ = StateQueue!ulong(&reloadTo, 0);
		historyIndexScans_ = new HistoryIndexScans;
		version (linux)
		{
			version (unittest)
				runProbe_ = request => resolve(makeProbeJob(request)());
			else
				runProbe_ = request => threadAsync(makeProbeJob(request));
		}
	}

	PlanUsageService createPlanUsageService(Persistence* persistence, void delegate(string) broadcast)
	{
		import core.time : MonoTime;
		import std.datetime : Clock;

		import ae.sys.timing : Timer, TimerTask, mainTimer;

		long delegate() nowUnix = () => Clock.currTime.toUnixTime;
		usageHistory_ = new UsageHistory(persistence, nowUnix);
		return new PlanUsageService(broadcast,
			(MonoTime when, void delegate() callback) {
				auto timer = new TimerTask((Timer, TimerTask) { callback(); });
				timer.daemon = true;
				mainTimer.add(timer, when);
				return &timer.cancel;
			}, () => MonoTime.currTime, nowUnix,
			(name, report, observedAt) => usageHistory_.recordPlanReport(
				providerAccountLabel(name), report, observedAt), &providerAccountLabel);
	}

	private string providerAccountLabel(string name)
	{
		if (auto agent = name in config.agents)
			return agent.provider_account_label.set ? agent.provider_account_label.value : name;
		return removedAccountLabels_.get(name, name);
	}

	auto usageHistoryQuery()
	{
		return UsageHistoryQueries(&usageHistory_.query, &usageHistory_.capacity);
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
		syncAgentInstructions();
	}

	void syncAgentInstructions()
	{
		if (host.syncConfigEditor !is null)
			host.syncConfigEditor();
	}

	PoolAllocator.PreparedConfig preparePools(ref CydoConfig candidate)
	{
		if (poolAllocator is null)
			poolAllocator = new PoolAllocator;
		return prepareRuntimePools(configDir, candidate);
	}

	version (linux) void probeAgentScopes()
	{
		const requireHost = agentLimitsConfigured(config);
		string unavailableReason;
		Exception requiredFailure;
		auto request = buildScopeProbeRequest(config, requireHost, unavailableReason, requiredFailure);
		if (requiredFailure)
			throw requiredFailure;
		typeof(probeAgentScopeHost(request)) probe;
		if (unavailableReason !is null)
			probe.reason = unavailableReason;
		else
			probe = probeAgentScopeHost(request);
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
		const ref CydoConfig candidate, bool requireHost, out string unavailableReason, out Exception requiredFailure)
	{
		try
			return agentScopeProbeRequest(configDir, candidate, requireHost);
		catch (Exception e)
		{
			if (requireHost)
				requiredFailure = e;
			else
				unavailableReason = e.msg;
			return AgentScopeProbeRequest.init;
		}
	}

	void createAgents()
	{
		foreach (name, ref ac; config.agents)
			agentsByName[name] = createConfiguredAppAgent(config, name);
		nativeHistoryEnv = PreparedNativeHistoryEnv(config, agentsByName);
		prepareHistoryIndexesNow(historyIndexTargets(config, agentsByName, nativeHistoryEnv));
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
			host.webDistDir(),
			configDir,
			config,
			heicConverter.status,
		);
	}

	void broadcastServerStatus()
	{
		host.broadcast(serverStatusMessage());
	}

	void requestReload()
	{
		assert(!reloadsClosed_, "Config reload requested after shutdown");
		// Superseded goals reject; reloadTo handles transition failures.
		reloads_.setGoal(++requestedGeneration_).ignoreResult();
	}

	void closeReloads()
	{
		reloadsClosed_ = true;
	}

	private Promise!ulong reloadTo(ulong generation)
	{
		if (reloadsClosed_)
			return resolve(generation);
		// A synchronous throw from the next transition can be lost in StateQueue.onComplete.
		try
			return prepareReload(host.applyReload).then(() => generation).except((Exception e) {
				onNextTick(socketManager, { throw e; });
				return generation;
			});
		catch (Exception e)
		{
			onNextTick(socketManager, { throw e; });
			return new Promise!ulong;
		}
	}

	version (linux) private static AgentScopeProbeOutcome delegate() makeProbeJob(
		immutable AgentScopeProbeRequest request)
	{
		return () {
			try
			{
				auto probe = probeAgentScopeHost(request);
				return AgentScopeProbeOutcome(probe.host, probe.reason);
			}
			catch (Exception e)
				return AgentScopeProbeOutcome(rejection: e.msg);
		};
	}

	private void checkTaskTypeAgents(ref CydoConfig candidate)
	{
		host.checkTaskTypeAgents(name => agentLeaves(candidate, name),
			name => isConfiguredAgentName(config, name) == isConfiguredAgentName(candidate, name)
				&& isPoolName(config, name) == isPoolName(candidate, name));
	}

	private Promise!PreparedReload prepareReloadInputs()
	{
		infof("Config file changed, reloading...");
		PreparedReload prepared;
		try
		{
			prepared.candidate = loadRuntimeConfig(configDir, host.watchCustomCss);
			checkTaskTypeAgents(prepared.candidate);
			prepared.pools = preparePools(prepared.candidate);
		}
		catch (ConfigFileException e)
			return resolve(PreparedReload(rejection: e.msg));

		version (linux)
		{
			Exception requiredFailure;
			auto request = buildScopeProbeRequest(prepared.candidate, agentLimitsConfigured(prepared.candidate),
				prepared.probe.reason, requiredFailure);
			if (requiredFailure)
				prepared.probe.rejection = requiredFailure.msg;
			else if (prepared.probe.reason is null)
				return runProbe_(request).then((AgentScopeProbeOutcome outcome) {
					prepared.probe = outcome;
					return prepared;
				});
		}
		return resolve(prepared);
	}

	private struct ReloadAgents
	{
		Agent[string] planned;
		string[] reused;
	}

	private ReloadAgents selectReloadAgents(ref CydoConfig candidate, ref Agent[string] replacements)
	{
		ReloadAgents selected;
		foreach (name, ref ac; candidate.agents)
		{
			auto existing = name in agentsByName;
			auto old = name in config.agents;
			if (existing && old && old.driver.value == ac.driver.value
				&& old.sandbox.env == ac.sandbox.env)
			{
				selected.planned[name] = *existing;
				selected.reused ~= name;
			}
			else
			{
				auto replacement = replacements.get(name, null);
				if (replacement is null)
					replacements[name] = replacement = createConfiguredAppAgent(candidate, name);
				selected.planned[name] = replacement;
			}
		}

		return selected;
	}

	private Promise!void prepareReload(void delegate(ConfigReload delegate()) apply)
	{
		return prepareReloadInputs().then((PreparedReload prepared) {
			if (reloadsClosed_)
				return resolve();
			if (prepared.rejection !is null || prepared.probe.rejection !is null)
			{
				apply(() => commitReload(prepared));
				return resolve();
			}

			Agent[string] replacements;
			auto selected = selectReloadAgents(prepared.candidate, replacements);
			auto historyEnv = PreparedNativeHistoryEnv(prepared.candidate, selected.planned);
			Promise!void applyWhenHistoryReady(ReloadAgents agents)
			{
				auto targets = historyIndexTargets(prepared.candidate, agents.planned, historyEnv);
				if (historyIndexScans_.ready(targets))
				{
					apply(() => commitReload(prepared, agents, historyEnv));
					return resolve();
				}

				return historyIndexScans_.prepare(targets).then({
					if (reloadsClosed_)
						return resolve();
					// A live lookup can adopt an instance before the scan completes.
					return applyWhenHistoryReady(selectReloadAgents(prepared.candidate, replacements));
				});
			}

			return applyWhenHistoryReady(selected);
		});
	}

	private ConfigReload commitReload(PreparedReload prepared, ReloadAgents selected = ReloadAgents.init,
		PreparedNativeHistoryEnv historyEnv = PreparedNativeHistoryEnv.init)
	{
		if (prepared.rejection !is null)
			return rejectReload(prepared.rejection);
		if (prepared.probe.rejection !is null)
			return rejectReload(new ConfigFileException(ConfigErrorKind.invalid,
				configPath(configDir), prepared.probe.rejection).msg);

		auto candidate = prepared.candidate;
		try
			checkTaskTypeAgents(candidate);
		catch (ConfigFileException e)
			return rejectReload(e.msg);

		const jailChanged = globalUsesBwrap(config.sandbox) != globalUsesBwrap(candidate.sandbox);
		auto result = ConfigReload(
			authLifetimeChanged: candidate.auth.lifetimeSeconds() != config.auth.lifetimeSeconds());
		foreach (name; config.agents.keys)
			if (name !in candidate.agents)
				removedAccountLabels_[name] = providerAccountLabel(name);
		foreach (name; candidate.agents.keys)
			removedAccountLabels_.remove(name);
		config = candidate;
		nativeHistoryEnv = historyEnv;
		poolAllocator.commit(prepared.pools);
		if (jailChanged)
			configureHeicConverter();
		agentScopeHost = prepared.probe.host;
		version (linux)
		{
			if (agentLimitsConfigured(candidate) && !agentScopeHost.isNull)
				infof("Agent limits use %s (bound to %s)", agentScopeHost.get.slice, agentScopeHost.get.boundUnit);
			if (prepared.probe.reason != pauseUnavailableReason_)
			{
				pauseUnavailableReason_ = prepared.probe.reason;
				if (pauseUnavailableReason_.length)
					infof("Agent scopes unavailable: %s", pauseUnavailableReason_);
				result.pauseUnavailableReasonChanged = true;
			}
		}
		foreach (name; selected.reused)
		{
			selected.planned[name].setModelAliases(config.agents[name].model_aliases);
			selected.planned[name].setSystemKeyword(config.system_keyword);
		}
		agentsByName = selected.planned;
		syncAgentInstructions();
		return result;
	}

	private ConfigReload rejectReload(string reason)
	{
		warningf("Config reload rejected; keeping the current config: %s", reason);
		return ConfigReload(rejection: reason);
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
		auto agent = decorateConfiguredAgent(createConfiguredAgent(config, agentName), *ac);
		if (auto producer = cast(TokenUsageProducer) agent)
			producer.onTokenUsage((TokenUsageObservation obs) {
				if (usageHistory_ !is null)
					usageHistory_.recordTokenUsage(providerAccountLabel(agentName), obs);
			});
		return agent;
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
		return view.resolveModelSpec(modelClass);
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
				hidden: ac.hidden,
			);
		}
		foreach (name, ref pool; config.agents.pools)
		{
			auto unavailable = agentLeaves(config, name).find!(member =>
				entries[memberIndices[member]].availability != AgentAvailability.available);
			auto availability = AgentAvailability.available;
			string reason;
			if (unavailable.length)
			{
				auto member = entries[memberIndices[unavailable[0]]];
				availability = member.availability;
				reason = member.name ~ ": " ~ member.unavailable_reason;
			}
			entries ~= AgentInfoEntry(
				name,
				"",
				pool.display_name.length ? pool.display_name : name,
				availability,
				reason,
				false,
				false,
				false,
				[],
				pool.pool.members,
				Nullable!PoolStrategy(pool.pool.strategy),
				pool.hidden,
			);
		}

		return entries;
	}

	version (unittest)
	{
		version (linux) void testRunProbe(ProbeRunner runProbe)
		{
			runProbe_ = runProbe;
		}

		ConfigReload testReload()
		{
			ConfigReload result;
			waitForConfigReload((void delegate() finished) {
				prepareReload((ConfigReload delegate() commit) {
					result = commit();
					finished();
				}).except((Exception e) { onNextTick(socketManager, { throw e; }); }).ignoreResult();
				drainNextTicks();
			});
			return result;
		}

		ref HeicConverter testHeicConverter() return => heicConverter_;
		ref CydoConfig testConfig() return => config;
		ref Agent[string] testAgentsByName() return => agentsByName;
	}
}

version (unittest) void waitForConfigReload(void delegate(void delegate()) startReload)
{
	import cydo.foundation.testing : HangGuard;
	import std.exception : collectException;

	bool committed;
	bool waiting;
	auto stop = new Exception("Stop waiting for config reload");
	void leaveLoop()
	{
		onNextTick(socketManager, { throw stop; });
	}

	startReload({
		assert(!committed);
		committed = true;
		if (waiting)
			leaveLoop();
	});
	if (committed)
		return;

	auto guard = HangGuard("config reload commit", &leaveLoop);
	scope (exit) guard.cancel();
	waiting = true;
	// Leave on a next tick so the commit finishes before the test resumes.
	auto escaped = collectException(socketManager.loop());
	if (escaped !is null && escaped !is stop)
		throw escaped;
	guard.assertNotFired();
	assert(committed);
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
	state.config.agents.pools["nested"] = AgentPoolConfig(null,
		PoolSpec(["rotation", "claude"], PoolStrategy.round_robin));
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
	assert(pool.driver == "" && pool.models.length == 0);
	assert(!pool.supports_effort && !pool.supports_live_model_change && !pool.supports_steering);
	assert(pool.pool_members == ["blocked", "claude"]);
	assert(pool.pool_strategy.get == PoolStrategy.round_robin);
	assert(pool.unavailable_reason == "blocked: " ~ reason);
	auto nested = entries.find!(entry => entry.name == "nested").front;
	assert(nested.pool_members == ["rotation", "claude"]);
	assert(nested.availability == AgentAvailability.unavailable);
	assert(nested.unavailable_reason == "blocked: " ~ reason);
}

@("Agent snapshots preserve hidden flags on agents and pools")
unittest
{
	import std.algorithm : canFind, filter, map, sort;
	import std.array : array;
	import cydo.foundation.testing : TestDir;
	import cydo.runtime.config.yaml : parseYamlConfigString;
	import cydo.server.config_resolution : resolveConfig;

	auto scratch = TestDir("hidden-agents");
	auto state = new RuntimeState(scratch.path, RuntimeStateHost());
	state.config = parseYamlConfigString!CydoConfig(q"YAML
workspaces: {}
agents:
  claude: {}
  private-worker: {driver: claude, hidden: true}
  shared: {pool: {members: [claude], strategy: round_robin}}
  private-pool: {hidden: true, pool: {members: [private-worker], strategy: round_robin}}
YAML", "config.yaml");
	resolveConfig(state.config);

	auto entries = state.snapshotAgentEntries();
	assert(entries.filter!(entry => entry.hidden).map!(entry => entry.name).array.sort.release
		== ["private-pool", "private-worker"]);
	assert(entries.canFind!(entry => entry.name == "claude" && !entry.hidden));
	assert(entries.canFind!(entry => entry.name == "shared" && !entry.hidden));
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
	auto invalidConfig = state.testReload();
	assert(invalidConfig.rejection.canFind("default_agent"));
	assert(validationCalls == 0);
	assertUnchanged();

	write(path, agents ~ "default_agent: worker\nsandbox: {env: {HOME: /new-home}}\n");
	auto invalidTaskType = state.testReload();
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
	auto result = state.testReload();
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

@("plan observations use concrete pool members and follow account labels across reload")
unittest
{
	import core.time : seconds;
	import std.algorithm : canFind;
	import std.file : write;
	import std.typecons : nullable;
	import cydo.domain.agents.pool_selection : MemberFacts;
	import cydo.domain.storage.persistence : Durability;
	import cydo.domain.usage.plan_usage :
		PlanUsageMeasure, PlanUsageMeasureKind, PlanUsageReport, PlanUsageRow, PlanUsageSource;
	import cydo.foundation.testing : TestDir;
	import cydo.runtime.config : AgentDriver;

	final class PushSource : PlanUsageSource
	{
		@property void onPlanUsage(void delegate(PlanUsageReport) callback) {}
		@property void onPlanUsageRejected(void delegate(string) callback) {}
		@property bool planUsageAvailable() { return false; }
		@property string planUsageUnsupportedReason() { return null; }
		Promise!PlanUsageReport requestPlanUsage() { assert(0, "push-only test source"); }
	}

	enum configHead = "workspaces: {}\ndefault_agent: fallback\nagents:\n"
		~ "  fallback: {driver: claude, usage_polling_period: never}\n";
	enum initial = configHead
		~ "  interactive: {driver: claude, provider_account_label: shared, usage_polling_period: never}\n"
		~ "  automatic: {driver: claude, provider_account_label: shared, usage_polling_period: never}\n"
		~ "  rotation: {pool: {members: [interactive, automatic, fallback], strategy: round_robin}}\n";
	enum relabeled = configHead
		~ "  interactive: {driver: claude, provider_account_label: renamed, usage_polling_period: never}\n";
	auto scratch = TestDir("plan-account-reload");
	auto path = configPath(scratch.path);
	write(path, initial);
	auto state = new RuntimeState(scratch.path, RuntimeStateHost(
		watchCustomCss: (string cssPath) {},
		checkTaskTypeAgents: (const(string)[] delegate(string) members, bool delegate(string) keepsAgentKind) {}));
	state.loadConfig();
	auto pools = state.preparePools(state.config);
	state.poolAllocator.commit(pools);
	auto persistence = Persistence(":memory:", Durability.fast);
	string[] broadcasts;
	auto service = state.createPlanUsageService(&persistence, (string payload) { broadcasts ~= payload; });
	service.configChanged(state.config);

	foreach (tid, expected; ["interactive", "automatic", "fallback"])
	{
		auto member = state.poolAllocator.allocate("rotation", name => MemberFacts(member: name), 0);
		assert(member == expected);
		service.sessionStarted(cast(int) tid + 1, new PushSource, member, AgentDriver.claude);
	}
	scope (exit)
		foreach (tid; 1 .. 4)
			service.sessionEnded(tid);

	void observe(int tid, double used)
	{
		auto row = PlanUsageRow(id: "five_hour", label: "5h",
			measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, nullable(used)),
			period: nullable(18_000.seconds));
		service.observeReport(tid, PlanUsageReport([row], true));
	}

	auto sharedRuns() { return persistence.listPlanUsageRuns("shared", 0, long.max); }

	observe(1, 25);
	observe(2, 25);
	observe(3, 10);
	auto before = sharedRuns();
	assert(before.length == 1 && before[0].utilization.get == 25);
	assert(persistence.listPlanUsageRuns("fallback", 0, long.max)[0].utilization.get == 10);
	foreach (name; ["rotation", "interactive", "automatic"])
		assert(persistence.listPlanUsageRuns(name, 0, long.max).length == 0);

	write(path, relabeled);
	auto result = state.testReload();
	assert(result.rejection is null, result.rejection);
	broadcasts = null;
	service.configChanged(state.config);
	import cydo.protocol : AgentUsageMessage;
	import cydo.foundation.json : jsonParse;

	assert(broadcasts.length == 1);
	auto relabeledUsage = jsonParse!AgentUsageMessage(broadcasts[0]);
	assert(relabeledUsage.agent == "interactive" && relabeledUsage.provider_account_label == "renamed");
	assert(relabeledUsage.rows[0].measure.utilization.get == 25);
	service.configChanged(state.config);
	assert(broadcasts.length == 1);

	observe(1, 35);
	observe(2, 45);

	auto renamed = persistence.listPlanUsageRuns("renamed", 0, long.max);
	assert(renamed.length == 1 && renamed[0].utilization.get == 35);
	auto after = sharedRuns();
	assert(after.length == 2 && after[0].utilization.get == 25 && after[1].utilization.get == 45);
	assert(persistence.listPlanUsageRuns("automatic", 0, long.max).length == 0);

	write(path, configHead
		~ "  interactive: {driver: claude, provider_account_label: \"\"}\n");
	result = state.testReload();
	assert(result.rejection.canFind("agents['interactive'].provider_account_label must be non-empty"),
		result.rejection);
	assert(state.providerAccountLabel("interactive") == "renamed");
}

@("saved token usage sink follows account relabeling and removal")
unittest
{
	import std.file : write;
	import ae.sys.database : selectValue;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.domain.storage.persistence : Durability;
	import cydo.domain.usage.token_usage : TokenCounts;
	import cydo.foundation.testing : TestDir;

	enum configHead = "workspaces: {}\ndefault_agent: fallback\nagents:\n"
		~ "  fallback: {driver: claude, usage_polling_period: never}\n";
	enum worker = "  worker: {driver: claude, usage_polling_period: never, provider_account_label: ";
	auto scratch = TestDir("token-account-reload");
	auto path = configPath(scratch.path);
	write(path, configHead ~ worker ~ "original}\n");
	auto state = new RuntimeState(scratch.path, RuntimeStateHost(
		watchCustomCss: (string cssPath) {},
		checkTaskTypeAgents: (const(string)[] delegate(string) members, bool delegate(string) keepsAgentKind) {}));
	state.loadConfig();
	auto pools = state.preparePools(state.config);
	state.poolAllocator.commit(pools);
	auto persistence = Persistence(":memory:", Durability.fast);
	state.createPlanUsageService(&persistence, (string payload) {});
	state.createAgents();

	auto agent = cast(ClaudeCodeAgent) state.registeredAgent("worker");
	assert(agent !is null, "Expected a registered Claude worker");
	auto sink = agent.tokenUsageSink_;
	assert(sink !is null, "Expected the worker to have a token usage sink");

	long outputFor(string account)
	{
		return persistence.db.stmt!
			"SELECT COALESCE(SUM(output), 0) FROM token_usage_buckets WHERE account = ?"
			.iterate(account).selectValue!long;
	}

	sink(TokenUsageObservation.delta("claude-sonnet-4-6", TokenCounts(output: 5)));
	assert(outputFor("original") == 5, "The initial observation should use the original account label");

	write(path, configHead ~ worker ~ "renamed}\n");
	auto result = state.testReload();
	assert(result.rejection is null, result.rejection);
	sink(TokenUsageObservation.delta("claude-sonnet-4-6", TokenCounts(output: 7)));
	assert(outputFor("original") == 5, "Relabeling should preserve the original account total");
	assert(outputFor("renamed") == 7, "The saved sink should use the new account label after relabeling");

	write(path, configHead);
	result = state.testReload();
	assert(result.rejection is null, result.rejection);
	assert(state.registeredAgent("worker") is null, "The removed worker should be unregistered");
	sink(TokenUsageObservation.delta("claude-sonnet-4-6", TokenCounts(output: 11)));
	assert(outputFor("renamed") == 18, "The saved sink should keep using the last account label after removal");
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
		auto result = state.testReload();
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
	auto result = state.testReload();
	assert(result.rejection is null, result.rejection);
	assert(state.heicConverter is previous);
	assert(previous.retireCalls == 0);

	write(path, base ~ unjailed);
	result = state.testReload();
	assert(result.rejection is null, result.rejection);
	auto replacement = state.heicConverter;
	assert(cast(UnavailableHeicConverter) replacement !is null);
	assert(previous.retireCalls == 1);

	result = state.testReload();
	assert(result.rejection is null, result.rejection);
	assert(state.heicConverter is replacement);
	assert(previous.retireCalls == 1);
}

version (linux) version (unittest)
{
	private final class HoldingReloadProbe
	{
		immutable(AgentScopeProbeRequest)[] requests;
		Promise!AgentScopeProbeOutcome[] pending;

		Promise!AgentScopeProbeOutcome run(immutable AgentScopeProbeRequest request)
		{
			requests ~= request;
			auto gate = new Promise!AgentScopeProbeOutcome;
			pending ~= gate;
			return gate;
		}

		void settle(size_t index, AgentScopeProbeOutcome outcome = AgentScopeProbeOutcome.init)
		{
			pending[index].fulfill(outcome);
			drainNextTicks();
		}
	}

	private enum reloadTestConfig = "workspaces: {}\ndefault_agent: worker\nagents: {worker: {driver: claude}}\n";

	private RuntimeState makeQueuedReloadState(string dir, HoldingReloadProbe probe,
		void delegate(ConfigReload delegate()) apply,
		typeof(RuntimeStateHost.checkTaskTypeAgents) check = null)
	{
		import std.file : write;

		if (check is null)
			check = (const(string)[] delegate(string) members, bool delegate(string) keepsAgentKind) {};
		write(configPath(dir), reloadTestConfig);
		auto state = new RuntimeState(dir, RuntimeStateHost(
			watchCustomCss: (string path) {},
			checkTaskTypeAgents: check,
			applyReload: apply));
		state.loadConfig();
		state.createAgents();
		state.testRunProbe(&probe.run);
		return state;
	}

	@("Reload probes and commits each generation in order and coalesces pending requests")
	unittest
	{
		import cydo.foundation.testing : TestDir;
		import std.file : write;

		auto scratch = TestDir("reload-order");
		auto probe = new HoldingReloadProbe;
		RuntimeState state;
		string[] committed;
		state = makeQueuedReloadState(scratch.path, probe, (ConfigReload delegate() commit) {
			assert(commit().rejection is null);
			committed ~= state.config.system_keyword;
			assert(probe.requests.length == committed.length);
		});
		auto path = configPath(scratch.path);
		write(path, reloadTestConfig ~ "system_keyword: FIRST\ntotal_agent_limits: {memory: {max: 1G}}\n");
		state.requestReload();
		drainNextTicks();
		assert(probe.requests.length == 1 && committed.length == 0);

		write(path, reloadTestConfig ~ "system_keyword: SECOND\ntotal_agent_limits: {memory: {max: 2G}}\n");
		foreach (_; 0 .. 3)
			state.requestReload();
		drainNextTicks();
		assert(probe.requests.length == 1 && committed.length == 0);

		probe.settle(0);
		assert(committed == ["FIRST"] && state.config.system_keyword == "FIRST");
		assert(probe.requests.length == 2);
		foreach (index, memory; ["1073741824", "2147483648"])
		{
			auto request = probe.requests[index];
			assert(request.requireHost);
			assert(request.setPropertyArgs == ["systemctl", "--user", "set-property", "--runtime", "--",
				request.slice, "MemoryMax=" ~ memory, "MemoryHigh=infinity", "MemorySwapMax=infinity",
				"TasksMax=infinity", "CPUWeight=50"]);
		}
		probe.settle(1);
		assert(committed == ["FIRST", "SECOND"] && state.config.system_keyword == "SECOND");
		assert(probe.requests.length == 2);
	}

	@("Closing reloads discards a pending candidate and any queued rerun")
	unittest
	{
		import cydo.foundation.testing : TestDir;
		import std.file : write;

		foreach (queueRerun; [false, true])
		{
			auto scratch = TestDir("reload-close");
			auto probe = new HoldingReloadProbe;
			auto state = makeQueuedReloadState(scratch.path, probe,
				commit => assert(false, "Reload reached the host after closure"));
			auto accepted = state.config;
			write(configPath(scratch.path), reloadTestConfig ~ "system_keyword: CANDIDATE\n");
			state.requestReload();
			drainNextTicks();
			assert(probe.requests.length == 1);
			if (queueRerun)
				state.requestReload();
			state.closeReloads();
			probe.settle(0);
			assert(probe.requests.length == 1);
			assert(state.config == accepted);
		}
	}

	@("Requesting a reload after closure asserts")
	unittest
	{
		import core.exception : AssertError;
		import std.exception : assertThrown;

		auto state = new RuntimeState(null, RuntimeStateHost.init);
		state.closeReloads();
		assertThrown!AssertError(state.requestReload());
	}

	@("Requests made during reload publication coalesce into one rerun")
	unittest
	{
		import cydo.foundation.testing : TestDir;

		auto scratch = TestDir("reload-reentrant");
		auto probe = new HoldingReloadProbe;
		RuntimeState state;
		size_t commits;
		state = makeQueuedReloadState(scratch.path, probe, (ConfigReload delegate() commit) {
			assert(commit().rejection is null);
			if (++commits == 1)
			{
				state.requestReload();
				state.requestReload();
			}
		});
		state.requestReload();
		drainNextTicks();
		assert(probe.requests.length == 1 && commits == 0);
		probe.settle(0);
		assert(probe.requests.length == 2 && commits == 1);
		probe.settle(1);
		assert(probe.requests.length == 2 && commits == 2);
	}

	@("Reload reuses an agent adopted while its probe was pending")
	unittest
	{
		import cydo.foundation.testing : TestDir;

		auto scratch = TestDir("reload-adoption");
		auto probe = new HoldingReloadProbe;
		size_t commits;
		auto state = makeQueuedReloadState(scratch.path, probe, (ConfigReload delegate() commit) {
			assert(commit().rejection is null);
			++commits;
		});
		state.requestReload();
		drainNextTicks();
		assert(probe.requests.length == 1 && commits == 0);
		auto replacement = state.createConfiguredAppAgent(state.config, "worker");
		assert(replacement !is state.registeredAgent("worker"));
		state.adoptAgent("worker", replacement);
		probe.settle(0);
		assert(commits == 0);
		socketManager.loop();
		assert(commits == 1 && state.registeredAgent("worker") is replacement);
	}

	@("Reload waits for new history indexes and rechecks adoption before committing")
	unittest
	{
		import cydo.foundation.testing : TestDir;
		import cydo.runtime.config : AgentDriver;
		import cydo.runtime.launch.types : NativeHistoryProfile;
		import std.file : write;
		import std.path : buildPath;

		foreach (scenario; ["replace", "adopt", "close"])
		{
			auto scratch = TestDir("reload-history-index");
			auto probe = new HoldingReloadProbe;
			size_t commits;
			auto state = makeQueuedReloadState(scratch.path, probe, (ConfigReload delegate() commit) {
				assert(commit().rejection is null);
				++commits;
			});
			auto original = state.registeredAgent("worker");
			auto root = scratch.sub("profile");
			auto project = scratch.sub("profile/projects/project");
			auto transcript = buildPath(project, "history-session.jsonl");
			write(transcript, "");
			auto profile = NativeHistoryProfile(AgentDriver.claude, root);
			auto source = scenario == "replace"
				? "workspaces: {}\ndefault_agent: worker\nagents: {worker: {driver: claude,"
					~ " sandbox: {env: {CLAUDE_CONFIG_DIR: '" ~ root ~ "'}}}}\n"
				: reloadTestConfig ~ "sandbox: {env: {CLAUDE_CONFIG_DIR: '" ~ root ~ "'}}\n";
			write(configPath(scratch.path), source);
			state.requestReload();
			drainNextTicks();
			assert(probe.requests.length == 1 && commits == 0);
			probe.settle(0);
			assert(commits == 0 && state.registeredAgent("worker") is original);

			Agent adopted;
			if (scenario == "adopt")
			{
				adopted = state.createConfiguredAppAgent(state.config, "worker");
				state.adoptAgent("worker", adopted);
				assert(!adopted.historyLocatorIndex.installed(root));
			}
			else if (scenario == "close")
				state.closeReloads();

			socketManager.loop();
			if (scenario == "close")
			{
				assert(commits == 0 && state.registeredAgent("worker") is original);
				continue;
			}
			assert(commits == 1);
			auto installed = state.registeredAgent("worker");
			assert(installed !is original);
			if (scenario == "adopt")
				assert(installed is adopted);
			assert(installed.historyPath("history-session", profile) == transcript);
		}
	}

	@("Reload rechecks catalog compatibility after the probe")
	unittest
	{
		import cydo.foundation.testing : TestDir;
		import std.file : write;

		enum message = "Task type added during the probe depends on worker";
		auto scratch = TestDir("reload-catalog");
		auto probe = new HoldingReloadProbe;
		auto path = configPath(scratch.path);
		ConfigReload result;
		size_t validations;
		auto state = makeQueuedReloadState(scratch.path, probe, (ConfigReload delegate() commit) { result = commit(); },
			(const(string)[] delegate(string) members, bool delegate(string) keepsAgentKind) {
				if (++validations == 2)
					throw new ConfigFileException(ConfigErrorKind.invalid, path, message);
			});
		auto originalHost = AgentScopeHost("original.slice", "cydo.service");
		state.agentScopeHost = originalHost;
		auto accepted = state.config;
		auto worker = state.registeredAgent("worker");
		auto history = state.nativeHistoryEnv;
		write(path, "workspaces: {}\ndefault_agent: candidate\nagents: {candidate: {driver: claude}}\n"
			~ "sandbox: {env: {HOME: /candidate-home}}\n");
		state.requestReload();
		drainNextTicks();
		assert(validations == 1 && probe.requests.length == 1 && result.rejection is null);
		probe.settle(0, AgentScopeProbeOutcome(
			host: Nullable!AgentScopeHost(AgentScopeHost("candidate.slice", "cydo.service"))));
		socketManager.loop();
		assert(validations == 2 && result.rejection == new ConfigFileException(ConfigErrorKind.invalid, path, message).msg);
		assert(state.config == accepted);
		assert(state.registeredAgent("worker") is worker && state.registeredAgent("candidate") is null);
		assert(state.nativeHistoryEnv == history);
		assert(state.agentScopeHost.get == originalHost);
	}

	@("A rejected scope probe preserves the last accepted config, agents, and scope host")
	unittest
	{
		import cydo.foundation.testing : TestDir;
		import std.file : write;

		enum message = "Failed to set slice properties";
		auto scratch = TestDir("reload-probe-rejection");
		auto probe = new HoldingReloadProbe;
		ConfigReload result;
		auto state = makeQueuedReloadState(scratch.path, probe, (ConfigReload delegate() commit) { result = commit(); });
		auto originalHost = AgentScopeHost("original.slice", "cydo.service");
		state.agentScopeHost = originalHost;
		auto accepted = state.config;
		auto worker = state.registeredAgent("worker");
		write(configPath(scratch.path), "workspaces: {}\ndefault_agent: candidate\n"
			~ "agents: {candidate: {driver: claude}}\ntotal_agent_limits: {memory: {max: 1G}}\n");
		state.requestReload();
		drainNextTicks();
		assert(probe.requests.length == 1 && result.rejection is null);
		probe.settle(0, AgentScopeProbeOutcome(rejection: message));
		assert(result.rejection == configPath(scratch.path) ~ ": invalid: " ~ message);
		assert(state.config == accepted);
		assert(state.registeredAgent("worker") is worker && state.registeredAgent("candidate") is null);
		assert(state.agentScopeHost.get == originalHost);
	}

	@("An available scope host clears the pause unavailability reason")
	unittest
	{
		import cydo.foundation.testing : TestDir;

		enum reason = "The systemd user manager is unavailable";
		auto scratch = TestDir("reload-probe-available");
		auto probe = new HoldingReloadProbe;
		ConfigReload result;
		auto state = makeQueuedReloadState(scratch.path, probe, (ConfigReload delegate() commit) { result = commit(); });

		state.requestReload();
		drainNextTicks();
		assert(probe.requests.length == 1);
		probe.settle(0, AgentScopeProbeOutcome(reason: reason));
		assert(result.rejection is null && result.pauseUnavailableReasonChanged);
		assert(state.agentScopeHost.isNull && state.pauseUnavailableReason == reason);

		state.requestReload();
		drainNextTicks();
		assert(probe.requests.length == 2);
		auto availableHost = AgentScopeHost("available.slice", "cydo.service");
		probe.settle(1, AgentScopeProbeOutcome(host: Nullable!AgentScopeHost(availableHost)));
		assert(result.rejection is null && result.pauseUnavailableReasonChanged);
		assert(state.agentScopeHost.get == availableHost && state.pauseUnavailableReason is null);

		state.requestReload();
		drainNextTicks();
		assert(probe.requests.length == 3);
		probe.settle(2, AgentScopeProbeOutcome(host: Nullable!AgentScopeHost(availableHost)));
		assert(result.rejection is null && !result.pauseUnavailableReasonChanged);
	}

	@("An invalid candidate is rejected before the scope probe starts")
	unittest
	{
		import cydo.foundation.testing : TestDir;
		import std.algorithm : canFind;
		import std.file : write;

		auto scratch = TestDir("reload-invalid");
		auto probe = new HoldingReloadProbe;
		ConfigReload result;
		auto state = makeQueuedReloadState(scratch.path, probe, (ConfigReload delegate() commit) { result = commit(); });
		auto accepted = state.config;
		write(configPath(scratch.path), "workspaces: {}\ndefault_agent: missing\n");
		state.requestReload();
		drainNextTicks();
		assert(probe.requests.length == 0);
		assert(result.rejection.canFind("default_agent"), result.rejection);
		assert(state.config == accepted);
	}
}
