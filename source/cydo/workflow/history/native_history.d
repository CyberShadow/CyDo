/// Resolves profile-qualified ACCESS ownership for a task's native history:
/// agent, profile, session, effective CWD, and path. Codex DISPLAY
/// reconstruction and native ROLLBACK admission are deliberately separate.
module cydo.workflow.history.native_history;

import std.traits : FieldNameTuple;
import cydo.foundation.json : isOwnedJson;
version (unittest) import cydo.runtime.launch.sandbox_renderer : childEnvironmentForTest, commandPrefixForTest,
	wrapperForTest;
import cydo.foundation.platform.process : EnvironmentEntry;
version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;

import std.algorithm : canFind;
import std.process : environment;
import std.typecons : Nullable;
import std.exception : enforce;
import std.path : isAbsolute;

import cydo.agent.contract : HistoryTarget, Agent, DriverServedHistoryAgent, HistoryAccess,
	LiveHistoryContext, LiveHistoryWatchResolution, LiveHistoryWatchTarget, TaskHistoryResolution,
	UnavailableHistory, UnavailableHistoryKind;
import cydo.agent.resolver : resolveConfiguredAgent;
import cydo.runtime.config : AgentDriver, CydoConfig, SandboxConfig;
import cydo.runtime.launch.environment : resolveNativeHistoryProfile, nativeProfileHomeVariable;
import cydo.runtime.launch.sandbox_paths : SandboxPaths;
import cydo.foundation.platform.process : processEnvironmentKey, processEnvironmentSnapshot;
import cydo.foundation.platform.path : expandAllTildes;
import cydo.runtime.launch.sandbox_resolver : renderSandboxEnvValue, resolveIsolationFlags, resolveSandbox;
import cydo.runtime.launch.types : RuntimeDirBase, AgentSandboxConfig, AgentScopeHost, NativeHistoryProfile,
	NativeHistoryRule, ResolvedSandbox, TaskIsolationOverrides;

import ae.utils.promise : Promise, all;
import ae.utils.promise.concurrency : threadAsync;
import cydo.agent.history_index : HistoryIndex, HistoryIndexScan, HistoryLocatorIndex;

struct HistoryIndexTarget
{
	HistoryLocatorIndex index;
	AgentDriver driver;
	string root;
}

static foreach (field; FieldNameTuple!HistoryIndexTarget)
	static if (field != "index")
		static assert(isOwnedJson!(typeof(__traits(getMember, HistoryIndexTarget, field))));

private HistoryLocatorIndex[][string][AgentDriver] groupMissingHistoryIndexes(HistoryIndexTarget[] targets)
{
	HistoryLocatorIndex[][string][AgentDriver] groups;
	foreach (target; targets)
	{
		if (target.index.installed(target.root))
			continue;
		auto group = groups.get(target.driver, null).get(target.root, null);
		if (!group.canFind(target.index))
			groups[target.driver][target.root] = group ~ target.index;
	}
	return groups;
}

HistoryIndexTarget[] historyIndexTargets(const ref CydoConfig config,
	Agent[string] agents, const ref PreparedNativeHistoryEnv env)
{
	HistoryIndexTarget[] result;
	string[] workspaces = [""];
	foreach (ref workspace; config.workspaces)
		workspaces ~= workspace.name;
	foreach (name, ref configured; config.agents)
	{
		auto agent = agents[name];
		auto locator = agent.historyLocatorIndex;
		if (locator is null)
			continue;
		foreach (workspace; workspaces)
			foreach (isolated; [false, true])
			{
				TaskIsolationOverrides overrides;
				overrides.isolate_environment = isolated;
				auto context = ConfiguredNativeHistoryContext(name, workspace, null, false, overrides);
				NativeHistoryProfile profile;
				try
					profile = env.resolve(config, agent, context);
				catch (Exception)
					continue;
				result ~= HistoryIndexTarget(locator, profile.driver, profile.root);
			}
	}
	return result;
}

private void installHistoryIndex(string root, HistoryLocatorIndex[] locators, HistoryIndex snapshot)
{
	foreach (locator; locators)
		if (!locator.installed(root))
			locator.install(root, snapshot);
}

private HistoryIndex scanHistoryIndex(HistoryIndexScan scan, string root)
{
	try
		return scan(root);
	catch (Exception e)
		return HistoryIndex(failure: e.msg);
}

void prepareHistoryIndexesNow(HistoryIndexTarget[] targets)
{
	foreach (roots; groupMissingHistoryIndexes(targets))
		foreach (root, locators; roots)
			installHistoryIndex(root, locators, scanHistoryIndex(locators[0].scan, root));
}

version (unittest) void prepareHistoryIndexForTest(Agent agent, NativeHistoryProfile profile)
{
	if (auto index = agent.historyLocatorIndex)
		prepareHistoryIndexesNow([HistoryIndexTarget(index, profile.driver, profile.root)]);
}

final class HistoryIndexScans
{
	private Promise!HistoryIndex[string][AgentDriver] pending;

	bool ready(HistoryIndexTarget[] targets)
	{
		foreach (target; targets)
			if (!target.index.installed(target.root))
				return false;
		return true;
	}

	Promise!void prepare(HistoryIndexTarget[] targets)
	{
		Promise!void[] jobs;
		foreach (driver, roots; groupMissingHistoryIndexes(targets))
			foreach (root, locators; roots)
				jobs ~= prepareGroup(driver, root, locators, locators[0].scan);
		return all(jobs);
	}

	private Promise!void prepareGroup(AgentDriver driver, string root,
		HistoryLocatorIndex[] locators, HistoryIndexScan scan)
	{
		auto job = pending.get(driver, null).get(root, null);
		if (job is null)
		{
			job = scanOffLoop(scan, root);
			pending[driver][root] = job;
			job.finish({ pending[driver].remove(root); }).ignoreResult();
		}
		return job.then((HistoryIndex snapshot) { installHistoryIndex(root, locators, snapshot); });
	}

	private static Promise!HistoryIndex scanOffLoop(HistoryIndexScan scan, string root)
	{
		auto copiedRoot = root.idup;
		return threadAsync(() => scanHistoryIndex(scan, copiedRoot));
	}
}

struct ConfiguredNativeHistoryContext
{
	string agentName;
	string workspaceName;
	string projectDir;
	bool readOnly;
	TaskIsolationOverrides isolation;
}

struct ResolvedNativeHistoryContext
{
	Agent agent;
	ResolvedSandbox sandbox;
	NativeHistoryRule rule;
	NativeHistoryProfile profile;
}

static foreach (field; FieldNameTuple!ResolvedNativeHistoryContext)
	static if (field != "agent")
		static assert(isOwnedJson!(typeof(__traits(getMember, ResolvedNativeHistoryContext, field))));

string unavailableHistoryBody(const ref UnavailableHistory unavailable)
{
	auto location = "session " ~ unavailable.sessionId ~ " under "
		~ unavailable.profile.root ~ " (agent '" ~ unavailable.agentName ~ "').\n\nCheck "
		~ unavailable.rule.profileEnvName
		~ " and the configured profile location, then reload the task.";
	final switch (unavailable.kind)
	{
	case UnavailableHistoryKind.context:
		return unavailable.detail;
	case UnavailableHistoryKind.profilePath:
		return "No history for " ~ location;
	case UnavailableHistoryKind.driverRead:
		return unavailable.detail ~ "\n\nThe agent was asked for " ~ location;
	}
}

unittest
{
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.runtime.config : AgentDriver;

	auto agent = new CodexAgent;
	auto baseline = LiveHistoryWatchTarget(
		LiveHistoryContext(agent, NativeHistoryProfile(AgentDriver.codex,
			"/tmp/cydo-live-history-watch-profile"), "sid-a"),
		"/tmp/cydo-live-history-watch.jsonl");
	assert(baseline.matchesExactly(LiveHistoryWatchTarget(
		LiveHistoryContext(agent, NativeHistoryProfile(AgentDriver.codex,
			"/tmp/cydo-live-history-watch-profile"), "sid-a"),
		"/tmp/cydo-live-history-watch.jsonl")));

	auto secondAgent = new CodexAgent;
	assert(!baseline.matchesExactly(LiveHistoryWatchTarget(
		LiveHistoryContext(secondAgent, NativeHistoryProfile(AgentDriver.codex,
			"/tmp/cydo-live-history-watch-profile"), "sid-a"),
		"/tmp/cydo-live-history-watch.jsonl")));
	assert(!baseline.matchesExactly(LiveHistoryWatchTarget(
		LiveHistoryContext(agent, NativeHistoryProfile(AgentDriver.claude,
			"/tmp/cydo-live-history-watch-profile"), "sid-a"),
		"/tmp/cydo-live-history-watch.jsonl")));
	assert(!baseline.matchesExactly(LiveHistoryWatchTarget(
		LiveHistoryContext(agent, NativeHistoryProfile(AgentDriver.codex,
			"/tmp/cydo-live-history-watch-other-profile"), "sid-a"),
		"/tmp/cydo-live-history-watch.jsonl")));
	assert(!baseline.matchesExactly(LiveHistoryWatchTarget(
		LiveHistoryContext(agent, NativeHistoryProfile(AgentDriver.codex,
			"/tmp/cydo-live-history-watch-profile"), "sid-b"),
		"/tmp/cydo-live-history-watch.jsonl")));
	assert(!baseline.matchesExactly(LiveHistoryWatchTarget(
		LiveHistoryContext(agent, NativeHistoryProfile(AgentDriver.codex,
			"/tmp/cydo-live-history-watch-profile"), "sid-a"),
		"/tmp/cydo-live-history-watch-other.jsonl")));
}

private struct NativeHistoryConfigLayers
{
	const SandboxConfig agent;
	const SandboxConfig workspace;
	string workspaceRoot;
	NativeHistoryRule rule;
}

private NativeHistoryConfigLayers nativeHistoryConfigLayers(const ref CydoConfig config, Agent agent,
	const ref ConfiguredNativeHistoryContext context)
{
	enforce(agent !is null,
		"Configured native history resolution requires a supplied Agent");
	auto configured = resolveConfiguredAgent(config, context.agentName);
	enforce(agent.driver == configured.driver,
		"Configured native history agent driver does not match supplied Agent: "
		~ context.agentName);

	const SandboxConfig defaultWorkspaceSandbox;
	const(SandboxConfig)* workspaceSandbox = &defaultWorkspaceSandbox;
	string workspaceRoot;
	if (context.workspaceName.length > 0)
	{
		foreach (ref workspace; config.workspaces)
			if (workspace.name == context.workspaceName)
			{
				workspaceSandbox = &workspace.sandbox;
				workspaceRoot = workspace.root;
				break;
			}
		enforce(workspaceSandbox != &defaultWorkspaceSandbox,
			"Configured native history workspace was deleted or is unknown: " ~ context.workspaceName);
	}

	auto rule = agent.nativeHistoryRule;
	enforce(rule.driver == configured.driver,
		"Configured native history rule driver does not match the configured Agent: " ~ context.agentName);
	return NativeHistoryConfigLayers(configured.config.sandbox, *workspaceSandbox, workspaceRoot, rule);
}

/// Render only profile inputs when a runtime config is accepted. Templates
/// in these keys see the same host environment as sandbox launch rendering.
struct PreparedNativeHistoryEnv
{
private:
	enum Scope { global, agent, workspace }
	struct Key
	{
		Scope scope_;
		string name;
		string variable;
	}
	struct Value
	{
		string raw;
		string rendered;
		string error;
	}
	immutable(Value)[Key] values;

public:
	this(const ref CydoConfig config, Agent[string] agents)
	{
		bool[string] keys = [nativeProfileHomeVariable: true];
		foreach (agent; agents)
			keys[agent.nativeHistoryRule.profileEnvName] = true;
		auto hostEnv = processEnvironmentSnapshot();
		Value[Key] rendered;
		void prepare(Scope scope_, string name, const ref SandboxConfig sandbox)
		{
			auto env = sandbox.env;
			foreach (key; keys.keys)
				if (auto raw = processEnvironmentKey(env, key) in env)
				{
					Value value;
					value.raw = *raw;
					try
						value.rendered = renderSandboxEnvValue(*raw, hostEnv);
					catch (Exception error)
						value.error = "sandbox.env." ~ key ~ ": " ~ error.msg;
					rendered[Key(scope_, name, key)] = value;
				}
		}

		prepare(Scope.global, null, config.sandbox);
		foreach (name, ref agent; config.agents)
			prepare(Scope.agent, name, agent.sandbox);
		foreach (ref workspace; config.workspaces)
			prepare(Scope.workspace, workspace.name, workspace.sandbox);
		values = cast(typeof(values)) rendered;
	}

	NativeHistoryProfile resolve(const ref CydoConfig config, Agent agent,
		const ref ConfiguredNativeHistoryContext context) const
	{
		auto layers = nativeHistoryConfigLayers(config, agent, context);
		ResolvedSandbox profileEnv;
		resolveIsolationFlags(profileEnv, config.sandbox, layers.agent, layers.workspace, context.isolation);
		profileEnv.env = effectiveValues(config, layers, context);
		return resolveNativeHistoryProfile(profileEnv, layers.rule);
	}

private:
	string[string] effectiveValues(const ref CydoConfig config, const ref NativeHistoryConfigLayers layers,
		const ref ConfiguredNativeHistoryContext context) const
	{
		auto workspaceEnv = layers.workspace.env;
		auto agentEnv = layers.agent.env;
		auto globalEnv = config.sandbox.env;
		string[string] result;
		foreach (key; [nativeProfileHomeVariable, layers.rule.profileEnvName])
		{
			if (auto value = processEnvironmentKey(workspaceEnv, key) in workspaceEnv)
				result[key] = preparedValue(Key(Scope.workspace, context.workspaceName, key), *value);
			else if (auto value = processEnvironmentKey(agentEnv, key) in agentEnv)
				result[key] = preparedValue(Key(Scope.agent, context.agentName, key), *value);
			else if (auto value = processEnvironmentKey(globalEnv, key) in globalEnv)
				result[key] = preparedValue(Key(Scope.global, null, key), *value);
		}
		return result;
	}

	string preparedValue(Key key, string raw) const
	{
		auto value = key in values;
		if (value !is null && value.raw == raw)
		{
			enforce(value.error is null, value.error);
			return value.rendered;
		}
		// Programmatically constructed configs can supply literals directly.
		enforce(!raw.canFind("{{"), "Native history template must be prepared for sandbox.env." ~ key.variable);
		return expandAllTildes(raw, environment.get(nativeProfileHomeVariable, ""));
	}
}

ResolvedNativeHistoryContext resolveNativeHistoryContext(
	const ref CydoConfig config,
	Agent agent,
	const ref ConfiguredNativeHistoryContext context, Nullable!AgentScopeHost scopeHost,
	RuntimeDirBase runtimeBase, const(PreparedNativeHistoryEnv)* prepared = null)
{
	auto layers = nativeHistoryConfigLayers(config, agent, context);
	AgentSandboxConfig agentSandbox;
	agentSandbox.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {
		agent.configureSandbox(paths, env, driverEnv);
	};
	agentSandbox.gitName = agent.gitName;
	agentSandbox.gitEmail = agent.gitEmail;
	agentSandbox.agentName = context.agentName;
	agentSandbox.workspaceName = context.workspaceName;

	auto sandbox = resolveSandbox(config.sandbox, layers.agent,
		layers.workspace, agentSandbox, context.projectDir, layers.workspaceRoot,
		context.readOnly, context.isolation,
		prepared is null ? null : prepared.effectiveValues(config, layers, context));
	sandbox.runtimeBase = runtimeBase;
	version (linux)
	{
		import cydo.runtime.launch.agent_scope : resolveAgentScope;
		sandbox.agentScope = resolveAgentScope(config, layers.agent,
			layers.workspace, scopeHost);
	}
	auto profile = resolveNativeHistoryProfile(sandbox, layers.rule);
	return ResolvedNativeHistoryContext(agent, sandbox, layers.rule, profile);
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.runtime.config : AgentDriver;
	import cydo.runtime.launch.sandbox_paths : PathAccess;
	import cydo.runtime.launch.types : NativeProfileSupportScope;

	auto claudeRule = (new ClaudeCodeAgent()).nativeHistoryRule;
	assert(claudeRule.driver == AgentDriver.claude);
	assert(claudeRule.profileEnvName == "CLAUDE_CONFIG_DIR");
	assert(claudeRule.homeRelativeDefault == ".claude");
	assert(claudeRule.homeSupportRequirements.length == 2);
	assert(claudeRule.homeSupportRequirements[0].homeRelativePath == ".claude.json");
	assert(claudeRule.homeSupportRequirements[0].access == PathAccess.rw);
	assert(claudeRule.homeSupportRequirements[0].scope_
		== NativeProfileSupportScope.defaultProfileOnly);
	assert(claudeRule.homeSupportRequirements[1].homeRelativePath
		== ".local/share/claude");
	assert(claudeRule.homeSupportRequirements[1].access == PathAccess.ro);
	assert(claudeRule.homeSupportRequirements[1].scope_
		== NativeProfileSupportScope.always);

	auto codexRule = (new CodexAgent()).nativeHistoryRule;
	assert(codexRule.driver == AgentDriver.codex);
	assert(codexRule.profileEnvName == "CODEX_HOME");
	assert(codexRule.homeRelativeDefault == ".codex");
	assert(codexRule.homeSupportRequirements.length == 0);

	auto copilotRule = (new CopilotAgent()).nativeHistoryRule;
	assert(copilotRule.driver == AgentDriver.copilot);
	assert(copilotRule.profileEnvName == "COPILOT_HOME");
	assert(copilotRule.homeRelativeDefault == ".copilot");
	assert(copilotRule.homeSupportRequirements.length == 0);
}

unittest
{
	import configy.attributes : SetInfo;
	import std.exception : assertThrown;
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.runtime.config : AgentConfig, AgentDriver, PathMode, WorkspaceConfig;

	auto scratch = TestDir("nh");
	auto root = buildPath(scratch.path, "cydo-configured-native-history");
	auto runtime = TestDir("rt");
	auto runtimeBase = RuntimeDirBase(runtime.path, "cydo");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	mkdirRecurse(root);

	auto globalHome = buildPath(root, "global-home");
	auto globalProfile = buildPath(root, "global-profile");
	auto agentProfile = buildPath(root, "agent-profile");
	auto workspaceProfile = buildPath(root, "workspace-profile");
	auto workspaceRoot = buildPath(root, "workspace");
	auto projectDir = buildPath(workspaceRoot, "project");
	auto precedencePath = buildPath(root, "configured-path");
	mkdirRecurse(projectDir);

	CydoConfig config;
	config.sandbox.env = [
		"HOME": globalHome,
		"CODEX_HOME": globalProfile,
	];
	config.sandbox.paths = [precedencePath: PathMode.ro];
	AgentConfig configuredCodex;
	configuredCodex.driver = SetInfo!AgentDriver(AgentDriver.codex, true);
	configuredCodex.sandbox.env["CODEX_HOME"] = agentProfile;
	configuredCodex.sandbox.paths = [precedencePath: PathMode.rw];
	config.agents["configured-codex"] = configuredCodex;
	WorkspaceConfig workspace;
	workspace.name = "selected-workspace";
	workspace.root = workspaceRoot;
	workspace.sandbox.env["CODEX_HOME"] = workspaceProfile;
	workspace.sandbox.paths = [precedencePath: PathMode.tmpfs];
	config.workspaces = [workspace];

	auto codex = new CodexAgent();
	auto workspaceRequest = ConfiguredNativeHistoryContext("configured-codex",
		"selected-workspace", projectDir, false);
	auto workspaceContext = resolveNativeHistoryContext(config, codex,
		workspaceRequest, Nullable!AgentScopeHost.init, runtimeBase);
	assert(workspaceContext.profile.driver == AgentDriver.codex);
	assert(workspaceContext.profile.root == workspaceProfile);
	assert(workspaceContext.sandbox.env["CODEX_HOME"] == workspaceProfile);
	assert(workspaceContext.sandbox.paths.exact(workspaceProfile).isNull);
	assert(workspaceContext.sandbox.paths.exact(workspaceRoot).get.effectiveMode == PathMode.ro);
	assert(workspaceContext.sandbox.paths.exact(projectDir).get.effectiveMode == PathMode.rw);
	assert(workspaceContext.sandbox.paths.exact(precedencePath).get.effectiveMode
		== PathMode.tmpfs);
	assert(!exists(workspaceProfile));
	auto readOnlyRequest = ConfiguredNativeHistoryContext("configured-codex",
		"selected-workspace", projectDir, true);
	auto readOnlyContext = resolveNativeHistoryContext(config, codex, readOnlyRequest, Nullable!AgentScopeHost.init, runtimeBase);
	assert(readOnlyContext.sandbox.paths.exact(projectDir).get.effectiveMode == PathMode.ro);

	auto noWorkspaceRequest = ConfiguredNativeHistoryContext("configured-codex", "", "", false);
	auto noWorkspaceContext = resolveNativeHistoryContext(config, codex, noWorkspaceRequest, Nullable!AgentScopeHost.init, runtimeBase);
	assert(noWorkspaceContext.profile.root == agentProfile);
	assert(noWorkspaceContext.sandbox.env["CODEX_HOME"] == agentProfile);
	assert(noWorkspaceContext.sandbox.paths.exact(agentProfile).isNull);
	assert(noWorkspaceContext.sandbox.paths.exact(workspaceRoot).isNull);
	assert(!exists(agentProfile));

	CydoConfig globalOnlyConfig;
	globalOnlyConfig.sandbox.env = [
		"HOME": globalHome,
		"CODEX_HOME": globalProfile,
	];
	AgentConfig globalOnlyCodex;
	globalOnlyCodex.driver = SetInfo!AgentDriver(AgentDriver.codex, true);
	globalOnlyConfig.agents["configured-codex"] = globalOnlyCodex;
	auto globalOnlyRequest = ConfiguredNativeHistoryContext("configured-codex", "", "", false);
	auto globalOnlyContext = resolveNativeHistoryContext(globalOnlyConfig, codex,
		globalOnlyRequest, Nullable!AgentScopeHost.init, runtimeBase);
	assert(globalOnlyContext.profile.root == globalProfile);
	assert(globalOnlyContext.sandbox.env["CODEX_HOME"] == globalProfile);
	assert(globalOnlyContext.sandbox.paths.exact(globalProfile).isNull);
	assert(!exists(globalProfile));

	auto missingWorkspaceRequest = ConfiguredNativeHistoryContext("configured-codex",
		"missing-workspace", "", false);
	assertThrown!Exception(resolveNativeHistoryContext(config, codex, missingWorkspaceRequest, Nullable!AgentScopeHost.init, runtimeBase));
	auto missingAgentRequest = ConfiguredNativeHistoryContext("missing-agent", "", "", false);
	assertThrown!Exception(resolveNativeHistoryContext(config, codex, missingAgentRequest, Nullable!AgentScopeHost.init, runtimeBase));
	auto mismatchRequest = ConfiguredNativeHistoryContext("configured-codex", "", "", false);
	assertThrown!Exception(resolveNativeHistoryContext(config, new ClaudeCodeAgent(), mismatchRequest, Nullable!AgentScopeHost.init, runtimeBase));
}

unittest
{
	import configy.attributes : SetInfo;
	import std.path : buildPath;
	import std.process : environment;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.runtime.config : AgentConfig, AgentDriver;

	auto scratch = TestDir("nh");
	auto root = buildPath(scratch.path, "cydo-native-history-rendered-config");
	auto runtime = TestDir("rt");
	auto runtimeBase = RuntimeDirBase(runtime.path, "cydo");
	auto firstKey = "CYDO_NATIVE_HISTORY_RENDER_ONCE";
	auto secondKey = "CYDO_NATIVE_HISTORY_MUST_NOT_RENDER";
	auto env = ScopedEnv([
		firstKey: root ~ "/{{ env." ~ secondKey ~ " }}",
		secondKey: "expanded-on-a-second-pass",
	]);

	CydoConfig config;
	config.sandbox.env["CODEX_HOME"] = buildPath(root, "global-profile");
	AgentConfig configuredCodex;
	configuredCodex.driver = SetInfo!AgentDriver(AgentDriver.codex, true);
	configuredCodex.sandbox.env = [
		"HOME": buildPath(root, "home"),
		"CODEX_HOME": "{{ env." ~ firstKey ~ " }}",
	];
	config.agents["configured-codex"] = configuredCodex;

	auto request = ConfiguredNativeHistoryContext("configured-codex", "", "", false);
	auto context = resolveNativeHistoryContext(config, new CodexAgent(), request, Nullable!AgentScopeHost.init, runtimeBase);
	// The rendered agent value wins over global config and is not rendered again.
	assert(context.profile.root == root ~ "/{{ env." ~ secondKey ~ " }}");
}

unittest
{
	import ae.net.asockets : socketManager;
	import ae.utils.promise : Promise;
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;
	import std.file : exists, mkdirRecurse, readText, rmdirRecurse, write;
	import std.path : buildPath;
	import std.process : environment;
	import cydo.agent.resolver : createConfiguredAgent;
	import cydo.runtime.config : AgentConfig, AgentDriver;
	import cydo.runtime.launch.sandbox : prepareProcessLaunch;

	auto scratch = TestDir("nh");
	auto gitEnv = ScopedEnv(["HOME": null, "XDG_CONFIG_HOME": null, "GIT_CONFIG_GLOBAL": null]);
	auto root = buildPath(scratch.path, "cydo-replay-native-history-launch");
	auto runtime = TestDir("rt");
	auto runtimeBase = RuntimeDirBase(runtime.path, "cydo");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto fakeBwrap = buildPath(root, "bwrap");
	mkdirRecurse(root);
	write(fakeBwrap, "");

	void verifyCompletionCleanup(bool succeeds)
	{
		auto name = succeeds ? "success" : "failure";
		auto home = buildPath(root, name ~ "-home");
		auto profileRoot = buildPath(root, name ~ "-profile");

		CydoConfig config;
		config.sandbox.isolate_filesystem = SetInfo!bool(true);
		config.sandbox.isolate_processes = SetInfo!bool(false);
		config.sandbox.isolate_environment = SetInfo!bool(false);
		config.sandbox.env["HOME"] = home;
		AgentConfig configured;
		configured.driver = SetInfo!AgentDriver(AgentDriver.codex, true);
		configured.sandbox.env["CODEX_HOME"] = profileRoot;
		config.agents["standalone-codex"] = configured;

		auto agent = createConfiguredAgent(config, "standalone-codex");
		auto context = ConfiguredNativeHistoryContext("standalone-codex", "", "", false);
		auto resolved = resolveNativeHistoryContext(config, agent, context, Nullable!AgentScopeHost.init, runtimeBase);
		assert(resolved.profile.root == profileRoot);
		assert(!exists(profileRoot));

		resolved.sandbox.bwrapCandidates = [fakeBwrap];
		auto launchLease = prepareProcessLaunch(resolved.sandbox, resolved.rule,
			resolved.profile, "", agent.executableName(resolved.sandbox.env));
		auto launch = launchLease.launch;
		assert(launch.nativeHistoryRule.driver == AgentDriver.codex);
		assert(launch.nativeHistoryProfile.root == profileRoot);
		assert(exists(profileRoot));
		write(buildPath(profileRoot, "config.toml"), "provider = \"configured\"\n");
		auto sourceTempFiles = launch.artifacts.files.dup;
		assert(sourceTempFiles.length > 0);
		foreach (tempFile; sourceTempFiles)
			assert(commandPrefixForTest(launch).canFind(tempFile));

		bool failed;
		auto completion = new Promise!string;
		completion.then((string result) {
		}).except((Exception e) {
			failed = true;
		}).finish({
			launchLease.release();
		}).ignoreResult();
		if (succeeds)
			completion.fulfill("result");
		else
			completion.reject(new Exception("failed"));
		socketManager.loop();

		assert(failed == !succeeds);
		assert(launch.artifacts.files.length == 0);
		foreach (tempFile; sourceTempFiles)
			assert(!exists(tempFile));
		assert(exists(profileRoot));
		assert(readText(buildPath(profileRoot, "config.toml"))
			== "provider = \"configured\"\n");
	}

	verifyCompletionCleanup(true);
	verifyCompletionCleanup(false);
}

unittest
{
	import cydo.agent.session : EndMode;
	import ae.net.asockets : socketManager;
	import configy.attributes : SetInfo;
	import std.algorithm : canFind, endsWith, sort, startsWith;
	import std.conv : to;
	import std.file : exists, mkdirRecurse, rmdirRecurse, write;
	import std.path : baseName, buildPath, dirName;
	import std.process : environment, execute;
	import cydo.agent.contract : Agent, SessionConfig;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.runtime.config : AgentConfig, AgentDriver;
	import cydo.runtime.launch.sandbox : cydoBinaryDir, cydoBinaryPath, prepareProcessLaunch;
	import cydo.runtime.launch.types : ProcessLaunch;

	struct LaunchGolden
	{
		string agentName;
		Agent agent;
		string executableEnvName;
		string executableFileName;
		string profileEnvName;
		string homeRelativeDefault;
		bool hasMcpConfig;
	}

	auto scratch = TestDir("nh");
	auto root = buildPath(scratch.path, "cydo-native-history-default-launch-goldens");
	auto runtime = TestDir("rt");
	auto runtimeBase = RuntimeDirBase(runtime.path, "cydo");
	if (exists(root))
		rmdirRecurse(root);
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	mkdirRecurse(root);
	auto backendHome = buildPath(root, "backend-home");
	mkdirRecurse(backendHome);

	auto environmentKeys = [
		"HOME", "PATH", "NIX_PATH", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "COPILOT_HOME",
		"OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_API_KEY", "COPILOT_GITHUB_TOKEN",
		"GH_TOKEN", "GITHUB_TOKEN", "COPILOT_MODEL", "HTTPS_PROXY",
		"NODE_TLS_REJECT_UNAUTHORIZED", "XDG_CONFIG_HOME", "GIT_CONFIG_GLOBAL",
	];
	string[string] overrides;
	foreach (key; environmentKeys)
		overrides[key] = null;
	overrides["HOME"] = backendHome;
	overrides["PATH"] = environment.get("PATH");
	auto scopedEnvironment = ScopedEnv(overrides);

	LaunchGolden[] goldens = [
		LaunchGolden("claude", new ClaudeCodeAgent(), "CYDO_CLAUDE_BIN", "claude",
			"CLAUDE_CONFIG_DIR", ".claude", true),
		LaunchGolden("codex", new CodexAgent(), "CYDO_CODEX_BIN", "codex",
			"CODEX_HOME", ".codex", false),
		LaunchGolden("copilot", new CopilotAgent(), "CYDO_COPILOT_BIN", "copilot",
			"COPILOT_HOME", ".copilot", false),
	];

	string[] pathGolden(string executableDir, string profileRoot, string childHome,
		const ref LaunchGolden golden)
	{
		string[string] modes = [
			executableDir: "ro|ro",
			cydoBinaryDir(): "ro|ro",
			profileRoot: "rw|rw",
		];
		if (golden.agentName == "claude")
		{
			modes[buildPath(childHome, ".claude.json")] = "rw|rw";
			modes[buildPath(childHome, ".local", "share", "claude")] = "ro|ro";
		}
		string[] paths;
		foreach (path, _; modes)
			paths ~= path;
		paths.sort;
		string[] expected;
		foreach (path; paths)
			expected ~= path ~ "|" ~ modes[path];
		return expected;
	}

	string[] renderedPathGolden(ProcessLaunch launch)
	{
		string[] actual;
		foreach (view; launch.sandbox.paths.snapshot)
		{
			assert(!view.requirement.isNull);
			actual ~= view.path ~ "|" ~ view.requirement.get.access.to!string
				~ "|" ~ view.effectiveMode.to!string;
		}
		return actual;
	}

	void assertFullPrefix(ProcessLaunch launch, string workDir, bool isolated,
		string isolatedBaselineHome = "")
	{
		string[] expected = ["env"];
		if (isolated)
			expected ~= "-i";
		expected ~= ["-C", workDir];
		assert(wrapperForTest(launch) == expected);
		EnvironmentEntry[] expectedEnvironment;
		if (isolated)
			expectedEnvironment ~= EnvironmentEntry("HOME", isolatedBaselineHome);
		// The caller already compares this environment to the complete golden.
		foreach (key; launch.sandbox.env.keys.dup.sort())
			expectedEnvironment ~= EnvironmentEntry(key, launch.sandbox.env[key]);
		expectedEnvironment ~= launch.coreForTest.driverEnv;
		assert(childEnvironmentForTest(launch) == expectedEnvironment);
		version (linux)
			{
			import cydo.foundation.process : inheritedOpenFileSoftLimit;

			expected ~= [cydoBinaryPath, "sandbox-init", "--open-file-limit",
				inheritedOpenFileSoftLimit().to!string, "--"];
		}
		assert(commandPrefixForTest(launch) == expected);
	}

	foreach (golden; goldens)
	{
		auto driverRoot = buildPath(root, golden.agentName);
		auto childHome = buildPath(driverRoot, "child-home");
		auto executableDir = buildPath(driverRoot, "bin");
		auto executable = buildPath(executableDir, golden.executableFileName);
		auto workDir = buildPath(driverRoot, "workdir");
		mkdirRecurse(childHome);
		mkdirRecurse(executableDir);
		mkdirRecurse(workDir);
		write(executable, "#!/bin/sh\nexit 0\n");
		assert(execute(["chmod", "+x", executable]).status == 0);
		environment["HOME"] = childHome;

		string[string] expectedEnv = [
			"HOME": childHome,
			"PATH": executableDir,
		];
		expectedEnv[golden.executableEnvName] = executable;

		CydoConfig config;
		config.sandbox.isolate_filesystem = SetInfo!bool(false);
		config.sandbox.isolate_processes = SetInfo!bool(false);
		config.sandbox.isolate_environment = SetInfo!bool(false);
		config.sandbox.env = expectedEnv.dup;
		AgentConfig configured;
		configured.driver = SetInfo!AgentDriver(golden.agent.driver, true);
		config.agents[golden.agentName] = configured;
		auto context = ConfiguredNativeHistoryContext(golden.agentName, "", "", false);
		auto resolved = resolveNativeHistoryContext(config, golden.agent, context, Nullable!AgentScopeHost.init, runtimeBase);
		auto profileRoot = buildPath(childHome, golden.homeRelativeDefault);
		auto launchLease = prepareProcessLaunch(resolved.sandbox, resolved.rule,
			resolved.profile, workDir, golden.agent.executableName(resolved.sandbox.env));
		scope (exit) launchLease.release();
		auto launch = launchLease.launch;

		assert(resolved.profile.driver == golden.agent.driver);
		assert(resolved.profile.root == profileRoot);
		assert(launch.sandbox.env == cast(const(string[string])) expectedEnv);
		EnvironmentEntry[] expectedDriverEnv;
		if (golden.agentName == "claude")
			expectedDriverEnv = [
				EnvironmentEntry("CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING", "1"),
				EnvironmentEntry("CLAUDE_CODE_STARTUP_FAILURE_RESULTS", "1"),
				EnvironmentEntry("CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", "0"),
			];
		assert(launch.coreForTest.driverEnv == expectedDriverEnv);
		assert((golden.profileEnvName in launch.sandbox.env) is null);
		auto actualPaths = renderedPathGolden(launch);
		auto expectedPaths = pathGolden(executableDir, profileRoot, childHome, golden);
		assert(actualPaths == expectedPaths);
		assert(launch.requestedExecutable == executable);
		assert(launch.executablePath == executable);
		assertFullPrefix(launch, workDir, false);

		if (golden.hasMcpConfig)
		{
			auto mcpSocket = buildPath(driverRoot, "mcp.sock");
			write(mcpSocket, "");
			auto session = golden.agent.createSession(71, "", launch,
				SessionConfig(mcpSocketPath: mcpSocket));
			auto mcpPath = golden.agent.lastMcpConfigPath;
			assert(dirName(mcpPath) == buildPath(profileRoot, "mcp-configs"));
			assert(baseName(mcpPath).startsWith("cydo-71-") && mcpPath.endsWith(".json"));
			assert(exists(mcpPath));
			session.end(EndMode.finishTurn);
			socketManager.loop();
		}
		else
			assert(golden.agent.lastMcpConfigPath.length == 0);

		auto isolatedRoot = buildPath(driverRoot, "isolated");
		auto isolatedHome = buildPath(isolatedRoot, "child-home");
		auto isolatedExecutableDir = buildPath(isolatedRoot, "bin");
		auto isolatedExecutable = buildPath(isolatedExecutableDir, golden.executableFileName);
		auto isolatedWorkDir = buildPath(isolatedRoot, "workdir");
		auto backendProfileSentinel = buildPath(isolatedRoot, "backend-profile-sentinel");
		mkdirRecurse(isolatedHome);
		mkdirRecurse(isolatedExecutableDir);
		mkdirRecurse(isolatedWorkDir);
		write(isolatedExecutable, "#!/bin/sh\nexit 0\n");
		assert(execute(["chmod", "+x", isolatedExecutable]).status == 0);
		environment["HOME"] = isolatedHome;
		environment[golden.profileEnvName] = backendProfileSentinel;

		string[string] isolatedExpectedEnv = [
			"HOME": isolatedHome,
			"PATH": isolatedExecutableDir,
		];
		isolatedExpectedEnv[golden.executableEnvName] = isolatedExecutable;

		CydoConfig isolatedConfig;
		isolatedConfig.sandbox.isolate_filesystem = SetInfo!bool(false);
		isolatedConfig.sandbox.isolate_processes = SetInfo!bool(false);
		isolatedConfig.sandbox.isolate_environment = SetInfo!bool(true);
		isolatedConfig.sandbox.env = isolatedExpectedEnv.dup;
		AgentConfig isolatedConfigured;
		isolatedConfigured.driver = SetInfo!AgentDriver(golden.agent.driver, true);
		isolatedConfig.agents[golden.agentName] = isolatedConfigured;
		auto isolatedResolved = resolveNativeHistoryContext(isolatedConfig, golden.agent,
			context, Nullable!AgentScopeHost.init, runtimeBase);
		auto isolatedProfileRoot = buildPath(isolatedHome, golden.homeRelativeDefault);
		auto isolatedLaunchLease = prepareProcessLaunch(isolatedResolved.sandbox,
			isolatedResolved.rule, isolatedResolved.profile, isolatedWorkDir,
			golden.agent.executableName(isolatedResolved.sandbox.env));
		scope (exit) isolatedLaunchLease.release();
		auto isolatedLaunch = isolatedLaunchLease.launch;

		assert(isolatedResolved.profile.root == isolatedProfileRoot);
		assert(isolatedResolved.profile.root != backendProfileSentinel);
		assert((golden.profileEnvName in isolatedLaunch.sandbox.env) is null);
		assert(isolatedLaunch.sandbox.env == cast(const(string[string])) isolatedExpectedEnv);
		assert(isolatedLaunch.coreForTest.driverEnv == expectedDriverEnv);
		assert(renderedPathGolden(isolatedLaunch)
			== pathGolden(isolatedExecutableDir, isolatedProfileRoot, isolatedHome, golden));
		assert(isolatedLaunch.requestedExecutable == isolatedExecutable);
		assert(isolatedLaunch.executablePath == isolatedExecutable);
		assertFullPrefix(isolatedLaunch, isolatedWorkDir, true,
			isolatedHome);
		assert(!commandPrefixForTest(isolatedLaunch).canFind(backendProfileSentinel));
		foreach (entry; childEnvironmentForTest(isolatedLaunch))
			assert(entry.value != backendProfileSentinel, entry.name);
		environment.remove(golden.profileEnvName);
	}
}

version (unittest)
{
	import ae.utils.promise : Promise;
	import cydo.agent.contract : DriverHistory, DriverHistoryLaunch;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.session : AgentSession;

	package(cydo) final class DriverHistoryTestAgent : ClaudeCodeAgent, DriverServedHistoryAgent
	{
		override string historyPath(string sessionId, const ref NativeHistoryProfile profile, HistoryTarget target = HistoryTarget.init)
		{
			assert(0, "Driver-served history must not look up a path");
		}

		override Promise!DriverHistory loadHistory(string sessionId,
			const ref NativeHistoryProfile profile, AgentSession delegate() currentOwner,
			const(bool[string]) delegate() liveTurnIds,
			Promise!DriverHistoryLaunch delegate() obtainLaunch, HistoryTarget target = HistoryTarget.init)
		{
			assert(0, "Unexpected driver history read");
		}
	}
}

version (linux) unittest // A host scopes either workspace, with limits from the selected workspace.
{
	import configy.attributes : SetInfo;
	import cydo.agent.resolver : createConfiguredAgent;
	import cydo.runtime.config : AgentConfig, AgentDriver, MemorySize, WorkspaceConfig;
	import cydo.runtime.launch.sandbox : prepareProcessLaunch;
	import std.algorithm : filter, startsWith;
	import std.array : array;
	import std.conv : octal;
	import std.file : mkdir, rmdirRecurse, setAttributes, tempDir, write;
	import std.path : buildPath;
	import std.process : environment;
	import std.uuid : randomUUID;

	auto scratch = TestDir("nh");
	auto root = buildPath(scratch.path, "cydo-workspace-scope");
	auto runtime = TestDir("rt");
	auto runtimeBase = RuntimeDirBase(runtime.path, "cydo");
	mkdir(root);
	scope (exit) rmdirRecurse(root);
	auto systemdRun = buildPath(root, "systemd-run");
	write(systemdRun, "");
	setAttributes(systemdRun, octal!700);
	auto env = ScopedEnv(["PATH": root]);

	CydoConfig config;
	config.sandbox.isolate_filesystem = SetInfo!bool(false, true);
	config.sandbox.isolate_processes = SetInfo!bool(false, true);
	config.sandbox.env["HOME"] = root;
	AgentConfig configured;
	configured.driver = SetInfo!AgentDriver(AgentDriver.codex, true);
	configured.sandbox.env["CODEX_HOME"] = buildPath(root, "profile");
	config.agents["codex"] = configured;
	auto limited = WorkspaceConfig("limited", root);
	limited.sandbox.limits.memory.max = SetInfo!MemorySize(MemorySize.fromString("1G"), true);
	config.workspaces = [limited, WorkspaceConfig("unlimited", root)];

	auto agent = createConfiguredAgent(config, "codex");
	auto host = Nullable!AgentScopeHost(AgentScopeHost("cydo_test.slice", "cydo.service"));
	void verifyLaunch(string workspace, Nullable!AgentScopeHost scopeHost, string firstArg,
		string[] memoryProperties)
	{
		auto context = ConfiguredNativeHistoryContext("codex", workspace, root, false);
		auto resolved = resolveNativeHistoryContext(config, agent, context, scopeHost, runtimeBase);
		auto launchLease = prepareProcessLaunch(resolved.sandbox, resolved.rule, resolved.profile, root);
		scope (exit) launchLease.release();
		auto launch = launchLease.launch;
		assert(commandPrefixForTest(launch).length && commandPrefixForTest(launch)[0] == firstArg, workspace);
		assert(commandPrefixForTest(launch).filter!(arg => arg.startsWith("--property=Memory")).array
			== memoryProperties, workspace);
	}

	verifyLaunch("limited", host, systemdRun,
		["--property=MemoryAccounting=yes", "--property=MemoryMax=1073741824"]);
	verifyLaunch("unlimited", host, systemdRun, ["--property=MemoryAccounting=yes"]);
	verifyLaunch("limited", Nullable!AgentScopeHost.init, "env", []);
}

@("Prepared history profiles match launch across sandbox environment layers")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.runtime.config : AgentConfig, AgentDriver, WorkspaceConfig;
	import std.exception : assertThrown;
	import std.path : buildPath;

	auto scratch = TestDir("nh");
	auto vars = ScopedEnv([
		"PROFILE_ROOT": scratch.path,
		"PROFILE_HOME": buildPath(scratch.path, "home"),
	]);
	foreach (agent; [cast(Agent) new ClaudeCodeAgent, cast(Agent) new CodexAgent])
	{
		auto key = agent.nativeHistoryRule.profileEnvName;
		CydoConfig config;
		config.sandbox.env["HOME"] = "{{ env.PROFILE_HOME }}";
		config.sandbox.env[key] = "{{ env.PROFILE_ROOT }}/global";
		AgentConfig configured;
		configured.driver = SetInfo!AgentDriver(agent.driver, true);
		config.agents["profile"] = configured;
		config.workspaces = [WorkspaceConfig("local", scratch.path)];
		auto context = ConfiguredNativeHistoryContext("profile", "local", scratch.path);
		void expectProfile(string suffix)
		{
			auto prepared = PreparedNativeHistoryEnv(config, ["profile": agent]);
			auto admitted = prepared.resolve(config, agent, context);
			auto launch = resolveNativeHistoryContext(config, agent, context, Nullable!AgentScopeHost.init,
				RuntimeDirBase(scratch.path, "cydo"), &prepared);
			assert(admitted == launch.profile && admitted.root == buildPath(scratch.path, suffix));
		}

		expectProfile("global");
		config.agents["profile"].sandbox.env[key] = "{{ env.PROFILE_ROOT }}/agent";
		expectProfile("agent");
		config.workspaces[0].sandbox.env[key] = "{{ env.PROFILE_ROOT }}/workspace";
		expectProfile("workspace");

		config.sandbox.env[key] = "{{ env.PROFILE_ROOT + }}";
		expectProfile("workspace");
		config.agents["profile"].sandbox.env.remove(key);
		config.workspaces[0].sandbox.env.remove(key);
		auto prepared = PreparedNativeHistoryEnv(config, ["profile": agent]);
		assertThrown!Exception(prepared.resolve(config, agent, context));
	}
}

@("An accepted file-backed profile template stays fixed until config is accepted again")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.config : AgentConfig, AgentDriver;
	import std.file : write;
	import std.path : buildPath;

	auto dir = TestDir("nh");
	auto profileFile = buildPath(dir.path, "profile");
	auto oldRoot = buildPath(dir.path, "before");
	auto newRoot = buildPath(dir.path, "after");
	write(profileFile, oldRoot ~ "\n");
	auto env = ScopedEnv(["PROFILE_FILE": profileFile]);
	Agent agent = new ClaudeCodeAgent;
	CydoConfig config;
	config.sandbox.env["HOME"] = dir.path;
	config.sandbox.env["CLAUDE_CONFIG_DIR"] = "{{ read_file(env.PROFILE_FILE) | trim }}";
	config.agents["profile"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude, true));
	auto context = ConfiguredNativeHistoryContext("profile");
	auto accepted = PreparedNativeHistoryEnv(config, ["profile": agent]);
	write(profileFile, newRoot ~ "\n");
	auto reloaded = PreparedNativeHistoryEnv(config, ["profile": agent]);
	auto runtime = RuntimeDirBase(dir.path, "cydo");
	foreach (i, prepared; [&accepted, &reloaded])
	{
		auto profile = prepared.resolve(config, agent, context);
		auto launched = resolveNativeHistoryContext(config, agent, context, Nullable!AgentScopeHost.init,
			runtime, prepared);
		assert(profile == launched.profile && profile.rootFromEnv);
		assert(profile.root == (i == 0 ? oldRoot : newRoot));
	}
}

@("History preparation covers every Claude and Pi launch profile")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.runtime.config : AgentConfig, AgentDriver, WorkspaceConfig;
	import std.algorithm.searching : any;
	import std.path : buildPath;

	auto scratch = TestDir("history-targets");
	auto home = buildPath(scratch.path, "home");
	auto vars = ScopedEnv(["HOME": home, "CLAUDE_CONFIG_DIR": null,
		"PI_CODING_AGENT_DIR": buildPath(scratch.path, "pi-inherited")]);
	CydoConfig config;
	config.sandbox.env["HOME"] = home;
	config.sandbox.env["CLAUDE_CONFIG_DIR"] = buildPath(scratch.path, "claude-global");
	config.workspaces = [WorkspaceConfig("local", scratch.path)];
	config.workspaces[0].sandbox.env["CLAUDE_CONFIG_DIR"] = buildPath(scratch.path, "claude-workspace");
	Agent[string] agents = ["claude": cast(Agent) new ClaudeCodeAgent,
		"claude-alt": cast(Agent) new ClaudeCodeAgent, "pi": cast(Agent) new PiAgent];
	foreach (name, agent; agents)
	{
		AgentConfig configured;
		configured.driver = SetInfo!AgentDriver(agent.driver, true);
		config.agents[name] = configured;
	}
	auto prepared = PreparedNativeHistoryEnv(config, agents);
	auto targets = historyIndexTargets(config, agents, prepared);
	foreach (name, agent; agents)
		foreach (workspace; ["", "local"])
			foreach (isolated; [false, true])
			{
				TaskIsolationOverrides overrides;
				overrides.isolate_environment = isolated;
				auto context = ConfiguredNativeHistoryContext(name, workspace, scratch.path, false, overrides);
				auto launch = resolveNativeHistoryContext(config, agent, context, Nullable!AgentScopeHost.init,
					RuntimeDirBase(scratch.path, "cydo"), &prepared);
				assert(targets.any!(target => target.index is agent.historyLocatorIndex
					&& target.driver == launch.profile.driver && target.root == launch.profile.root),
					name ~ "/" ~ workspace ~ ": missing target for " ~ launch.profile.root);
			}
}

@("Synchronous history preparation scans a shared root once")
unittest
{
	import cydo.agent.history_index : HistoryIndex;
	import cydo.runtime.config : AgentDriver;

	static size_t scans;
	static HistoryIndex scan(string root)
	{
		++scans;
		return HistoryIndex(["session": root ~ "/session.jsonl"]);
	}

	scans = 0;
	auto first = new HistoryLocatorIndex(&scan);
	auto second = new HistoryLocatorIndex(&scan);
	prepareHistoryIndexesNow([HistoryIndexTarget(first, AgentDriver.claude, "profile"),
		HistoryIndexTarget(second, AgentDriver.claude, "profile")]);
	assert(scans == 1);
	assert(first.lookup("profile", "session") == "profile/session.jsonl");
	assert(second.lookup("profile", "session") == "profile/session.jsonl");
}

@("Overlapping history preparation shares a scan and later preparation scans again")
unittest
{
	import ae.net.asockets : socketManager;
	import core.atomic : atomicLoad, atomicOp, atomicStore;
	import cydo.agent.history_index : HistoryIndex;
	import cydo.runtime.config : AgentDriver;
	import std.conv : to;

	static shared uint scans;
	static HistoryIndex scan(string root)
	{
		auto generation = atomicOp!"+="(scans, 1u);
		return HistoryIndex(["session": root ~ "/session-" ~ generation.to!string ~ ".jsonl"]);
	}

	atomicStore(scans, 0u);
	auto coordinator = new HistoryIndexScans;
	auto first = new HistoryLocatorIndex(&scan);
	auto second = new HistoryLocatorIndex(&scan);
	coordinator.prepare([HistoryIndexTarget(first, AgentDriver.claude, "profile")]).ignoreResult();
	coordinator.prepare([HistoryIndexTarget(second, AgentDriver.claude, "profile")]).ignoreResult();
	assert(!first.installed("profile") && !second.installed("profile"));
	socketManager.loop();
	assert(atomicLoad(scans) == 1);
	assert(first.lookup("profile", "session") == "profile/session-1.jsonl");
	assert(second.lookup("profile", "session") == "profile/session-1.jsonl");

	auto later = new HistoryLocatorIndex(&scan);
	coordinator.prepare([HistoryIndexTarget(later, AgentDriver.claude, "profile")]).ignoreResult();
	socketManager.loop();
	assert(atomicLoad(scans) == 2);
	assert(later.lookup("profile", "session") == "profile/session-2.jsonl");
}

@("Registration during asynchronous history preparation wins over the scan")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.agent.history_index : HistoryIndex;
	import cydo.runtime.config : AgentDriver;

	auto index = new HistoryLocatorIndex(root => HistoryIndex(["session": root ~ "/scanned.jsonl"]));
	auto coordinator = new HistoryIndexScans;
	coordinator.prepare([HistoryIndexTarget(index, AgentDriver.claude, "profile")]).ignoreResult();
	index.register("profile", "session", "profile/registered.jsonl");
	socketManager.loop();
	assert(index.lookup("profile", "session") == "profile/registered.jsonl");
}

@("Claude and Pi ignore missing history roots and retain errors opening existing roots")
unittest
{
	import core.stdc.errno : EACCES;
	import core.sys.posix.unistd : geteuid;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.pi : PiAgent;
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : FileException, SpanMode, dirEntries, getAttributes, mkdirRecurse, setAttributes, write;
	import std.path : buildPath;

	auto scratch = TestDir("history-root-errors");
	foreach (agent; [cast(Agent) new ClaudeCodeAgent, cast(Agent) new PiAgent])
	{
		auto missing = NativeHistoryProfile(agent.driver, buildPath(scratch.path, "missing"));
		prepareHistoryIndexForTest(agent, missing);
		assert(agent.historyPath("session", missing) is null);

		auto historyDir = agent.driver == AgentDriver.claude ? "projects" : "sessions";
		if (agent.driver == AgentDriver.claude)
		{
			auto root = scratch.sub("file-claude");
			write(buildPath(root, historyDir), "");
			auto profile = NativeHistoryProfile(agent.driver, root);
			prepareHistoryIndexForTest(agent, profile);
			assert(agent.historyPath("session", profile) is null);
			assert(agent.enumerateAllSessions(profile).length == 0);
		}

		foreach (blockParent; [true, false])
		{
			auto root = scratch.sub(buildPath(historyDir, blockParent ? "blocked-parent" : "blocked-root"));
			auto path = buildPath(root, historyDir);
			mkdirRecurse(path);
			auto blocked = blockParent ? root : path;
			auto permissions = getAttributes(blocked);
			setAttributes(blocked, octal!000);
			scope (exit) setAttributes(blocked, permissions);

			auto error = collectException!FileException(dirEntries(path, SpanMode.shallow));
			if (error is null)
			{
				assert(geteuid() == 0, "Expected mode-000 permissions to deny opening the history root");
				import std.stdio : writeln;
				writeln("History-root test skipped because root bypasses mode-000 permissions");
				continue;
			}
			assert(error.errno == EACCES, error.msg);

			auto profile = NativeHistoryProfile(agent.driver, root);
			prepareHistoryIndexForTest(agent, profile);
			if (blockParent)
			{
				assert(agent.historyPath("session", profile) is null);
				assert(agent.enumerateAllSessions(profile).length == 0);
			}
			else
			{
				auto stored = collectException(agent.historyPath("session", profile));
				assert(stored !is null && stored.msg == error.msg);
			}
		}
	}
}
