/// Resolves profile-qualified ACCESS ownership for a task's native history:
/// agent, profile, session, effective CWD, and path. Codex DISPLAY
/// reconstruction and native ROLLBACK admission are deliberately separate.
module cydo.workflow.history.native_history;

version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;

import std.algorithm : canFind;
import std.process : environment;
import std.typecons : Nullable;
import std.exception : enforce;
import std.file : exists, isFile;
import std.path : isAbsolute;
import std.stdio : File;

import cydo.agent.contract : HistoryTarget, Agent, DriverServedHistoryAgent;
import cydo.agent.resolver : resolveConfiguredAgent;
import cydo.runtime.config : CydoConfig, SandboxConfig;
import cydo.runtime.launch.environment : resolveNativeHistoryProfile;
import cydo.runtime.launch.sandbox_paths : SandboxPaths;
import cydo.runtime.launch.sandbox_resolver : expandAllTildes, renderSandboxEnvValue, resolveIsolationFlags, resolveSandbox;
import cydo.runtime.launch.types : RuntimeDirBase, AgentSandboxConfig, AgentScopeHost, NativeHistoryProfile,
	NativeHistoryRule, ResolvedSandbox, TaskIsolationOverrides;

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

enum TaskHistoryResolutionKind
{
	noSession,
	access,
	orphanAgent,
	unavailable,
	missingResource,
}

struct HistoryAccess
{
	Agent agent;
	NativeHistoryProfile profile;
	string sessionId;
	HistoryTarget target;
	Nullable!ulong byteLimit;
	private string path_;
	private DriverServedHistoryAgent historyDriver_;
	Nullable!string previewWorkspace;

	this(Agent agent, NativeHistoryProfile profile, string sessionId, string path,
		HistoryTarget target = HistoryTarget.init)
	{
		this.agent = agent;
		this.profile = profile;
		this.sessionId = sessionId;
		this.target = target;
		assert(driverServingHistory(agent) is null,
			"A driver-served transcript cannot use file history access");
		path_ = path;
	}

	static DriverServedHistoryAgent driverServingHistory(Agent agent)
	{
		return cast(DriverServedHistoryAgent) agent;
	}

	static HistoryAccess driverServed(DriverServedHistoryAgent driver,
		NativeHistoryProfile profile, string sessionId, HistoryTarget target = HistoryTarget.init)
	{
		assert(driver !is null);
		HistoryAccess access;
		access.agent = driver;
		access.profile = profile;
		access.sessionId = sessionId;
		access.target = target;
		access.historyDriver_ = driver;
		return access;
	}

	@property bool isDriverServed() const { return historyDriver_ !is null; }

	@property DriverServedHistoryAgent historyDriver()
	{
		assert(isDriverServed);
		return historyDriver_;
	}

	@property string path() const
	{
		assert(!isDriverServed, "Driver-served history has no file path");
		return path_;
	}
}

enum UnavailableHistoryKind
{
	context,
	profilePath,
	driverRead,
}

struct UnavailableHistory
{
	UnavailableHistoryKind kind;
	string agentName;
	string sessionId;
	string detail;
	NativeHistoryRule rule;
	NativeHistoryProfile profile;
}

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

struct TaskHistoryResolution
{
	// The mapped owner distinguishes live access from the same configured path.
	import cydo.agent.session : AgentSession;
	import cydo.domain.tasks.model : ResourceRunState;
	ResourceRunState resourceRunState;
	AgentSession resourceOwnerSession;
	Agent resourceOwnerAgent;
	NativeHistoryProfile missingResourceProfile;
	string missingResourceSessionId;

	bool matchesResourceHistory(const ref TaskHistoryResolution other) const
	{
		if (kind_ != other.kind_ || resourceOwnerSession !is other.resourceOwnerSession
			|| resourceOwnerAgent !is other.resourceOwnerAgent || resourceRunState != other.resourceRunState)
			return false;
		final switch (kind_)
		{
		case TaskHistoryResolutionKind.access:
			return access_.agent is other.access_.agent && access_.profile.sameHistory(other.access_.profile)
				&& access_.sessionId == other.access_.sessionId && access_.target == other.access_.target
				&& access_.path_ == other.access_.path_ && access_.byteLimit == other.access_.byteLimit;
		case TaskHistoryResolutionKind.unavailable:
			return unavailable_ == other.unavailable_;
		case TaskHistoryResolutionKind.noSession:
			return true;
		case TaskHistoryResolutionKind.missingResource:
			return missingResourceProfile.sameHistory(other.missingResourceProfile)
				&& missingResourceSessionId == other.missingResourceSessionId;
		case TaskHistoryResolutionKind.orphanAgent:
			assert(0, "A resource with an orphaned owner resolves as missing");
		}
	}

private:
	TaskHistoryResolutionKind kind_;
	HistoryAccess access_;
	UnavailableHistory unavailable_;
	string orphanAgentName_;
	string orphanSessionId_;

public:
	@property TaskHistoryResolutionKind kind() const { return kind_; }

	static TaskHistoryResolution noSession()
	{
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.noSession;
		return result;
	}

	static TaskHistoryResolution missingResource(
		NativeHistoryProfile profile = NativeHistoryProfile.init, string sessionId = null)
	{
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.missingResource;
		result.missingResourceProfile = profile;
		result.missingResourceSessionId = sessionId;
		return result;
	}

	void markResourceMissing()
	{
		assert(kind_ == TaskHistoryResolutionKind.access && !access_.target.isSession);
		missingResourceProfile = access_.profile;
		missingResourceSessionId = access_.sessionId;
		access_ = HistoryAccess.init;
		kind_ = TaskHistoryResolutionKind.missingResource;
	}

	static TaskHistoryResolution access(HistoryAccess value)
	{
		validateHistoryAccess(value);
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.access;
		result.access_ = value;
		return result;
	}

	static TaskHistoryResolution orphanAgent(string agentName, string sessionId)
	{
		enforce(agentName.length > 0,
			"Orphaned history resolution requires an agent name");
		enforce(sessionId.length > 0,
			"Orphaned history resolution requires a session ID");
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.orphanAgent;
		result.orphanAgentName_ = agentName;
		result.orphanSessionId_ = sessionId;
		return result;
	}

	static TaskHistoryResolution unavailableResourceLookup(string detail)
	{
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.unavailable;
		result.unavailable_ = UnavailableHistory(UnavailableHistoryKind.context, null, null,
			"Resource history lookup failed: " ~ detail);
		return result;
	}

	static TaskHistoryResolution unavailable(UnavailableHistory value)
	{
		enforce(value.agentName.length > 0,
			"Unavailable history resolution requires an agent name");
		enforce(value.sessionId.length > 0,
			"Unavailable history resolution requires a session ID");
		enforce(value.detail.length > 0,
			"Unavailable history resolution requires diagnostic detail");
		if (value.kind == UnavailableHistoryKind.profilePath)
		{
			enforce(value.rule.profileEnvName.length > 0,
				"Profile-path history resolution requires a profile rule");
			enforce(value.profile.root.length > 0 && isAbsolute(value.profile.root),
				"Profile-path history resolution requires an absolute profile root");
			enforce(value.rule.driver == value.profile.driver,
				"Profile-path history rule and profile drivers must match");
		}
		TaskHistoryResolution result;
		result.kind_ = TaskHistoryResolutionKind.unavailable;
		result.unavailable_ = value;
		return result;
	}

	HistoryAccess requireAccess() const
	{
		enforce(kind_ == TaskHistoryResolutionKind.access,
			"History resolution does not contain readable history access");
		return cast(HistoryAccess) access_;
	}

	UnavailableHistory requireUnavailable() const
	{
		enforce(kind_ == TaskHistoryResolutionKind.unavailable,
			"History resolution does not contain unavailable-history detail");
		return cast(UnavailableHistory) unavailable_;
	}

	string requireOrphanAgentName() const
	{
		enforce(kind_ == TaskHistoryResolutionKind.orphanAgent,
			"History resolution does not contain an orphaned agent");
		return orphanAgentName_;
	}

	string requireOrphanSessionId() const
	{
		enforce(kind_ == TaskHistoryResolutionKind.orphanAgent,
			"History resolution does not contain an orphaned session ID");
		return orphanSessionId_;
	}
}

struct LiveHistoryContext
{
	Agent agent;
	NativeHistoryProfile profile;
	string sessionId;
	bool resuming;
}

enum LiveHistoryWatchResolutionKind
{
	noLiveBinding,
	awaitingPath,
	target,
}

struct LiveHistoryWatchTarget
{
	LiveHistoryContext context;
	string path;

	package(cydo) bool matchesExactly(
		scope const LiveHistoryWatchTarget other) const
	{
		return context.agent is other.context.agent
			&& context.profile.sameHistory(other.context.profile)
			&& context.sessionId == other.context.sessionId
			&& path == other.path;
	}
}

struct LiveHistoryWatchResolution
{
private:
	LiveHistoryWatchResolutionKind kind_;
	LiveHistoryContext context_;
	LiveHistoryWatchTarget target_;

public:
	@property LiveHistoryWatchResolutionKind kind() const { return kind_; }

	static LiveHistoryWatchResolution noLiveBinding()
	{
		LiveHistoryWatchResolution result;
		result.kind_ = LiveHistoryWatchResolutionKind.noLiveBinding;
		return result;
	}

	static LiveHistoryWatchResolution awaitingPath(LiveHistoryContext context)
	{
		validateLiveHistoryContext(context);
		LiveHistoryWatchResolution result;
		result.kind_ = LiveHistoryWatchResolutionKind.awaitingPath;
		result.context_ = context;
		return result;
	}

	static LiveHistoryWatchResolution target(LiveHistoryWatchTarget value)
	{
		validateLiveHistoryContext(value.context);
		enforce(value.path.length > 0 && isAbsolute(value.path),
			"Live history watch target must be an absolute path");
		LiveHistoryWatchResolution result;
		result.kind_ = LiveHistoryWatchResolutionKind.target;
		result.context_ = value.context;
		result.target_ = value;
		return result;
	}

	LiveHistoryContext requireContext() const
	{
		enforce(kind_ == LiveHistoryWatchResolutionKind.awaitingPath
			|| kind_ == LiveHistoryWatchResolutionKind.target,
			"Live history watch resolution does not contain a context");
		return cast(LiveHistoryContext) context_;
	}

	LiveHistoryWatchTarget requireTarget() const
	{
		enforce(kind_ == LiveHistoryWatchResolutionKind.target,
			"Live history watch resolution does not contain a target");
		return cast(LiveHistoryWatchTarget) target_;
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

private void validateLiveHistoryContext(ref LiveHistoryContext value)
{
	enforce(value.agent !is null,
		"Live history context requires an Agent");
	enforce(value.profile.driver == value.agent.driver,
		"Live history context Agent and profile drivers must match");
	enforce(value.profile.root.length > 0 && isAbsolute(value.profile.root),
		"Live history context requires an absolute profile root");
	enforce(value.sessionId.length > 0,
		"Live history context requires a session ID");
}

private bool isReadableRegularFile(string path)
{
	if (!exists(path) || !isFile(path))
		return false;
	try
	{
		auto file = File(path, "r");
		return true;
	}
	catch (Exception)
		return false;
}

private void validateHistoryAccess(ref HistoryAccess value)
{
	auto context = LiveHistoryContext(value.agent, value.profile, value.sessionId);
	validateLiveHistoryContext(context);
	if (value.isDriverServed)
		return;
	enforce(value.path.length > 0 && isAbsolute(value.path),
		"History access requires an absolute path");
	if (value.target.isSession)
		enforce(isReadableRegularFile(value.path),
			"History access requires an existing readable regular file");
}

private struct NativeHistoryConfigLayers
{
	SandboxConfig agent;
	SandboxConfig workspace;
	string workspaceRoot;
	NativeHistoryRule rule;
}

private NativeHistoryConfigLayers nativeHistoryConfigLayers(ref CydoConfig config, Agent agent,
	const ref ConfiguredNativeHistoryContext context)
{
	enforce(agent !is null,
		"Configured native history resolution requires a supplied Agent");
	auto configured = resolveConfiguredAgent(config, context.agentName);
	enforce(agent.driver == configured.driver,
		"Configured native history agent driver does not match supplied Agent: "
		~ context.agentName);

	NativeHistoryConfigLayers layers;
	layers.agent = configured.config.sandbox;
	if (context.workspaceName.length > 0)
	{
		bool foundWorkspace;
		foreach (ref workspace; config.workspaces)
			if (workspace.name == context.workspaceName)
			{
				layers.workspace = workspace.sandbox;
				layers.workspaceRoot = workspace.root;
				foundWorkspace = true;
				break;
			}
		enforce(foundWorkspace,
			"Configured native history workspace was deleted or is unknown: "
			~ context.workspaceName);
	}

	layers.rule = agent.nativeHistoryRule;
	enforce(layers.rule.driver == configured.driver,
		"Configured native history rule driver does not match the configured Agent: " ~ context.agentName);
	return layers;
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
	this(ref CydoConfig config, Agent[string] agents)
	{
		bool[string] keys = ["HOME": true];
		foreach (agent; agents)
			keys[agent.nativeHistoryRule.profileEnvName] = true;
		auto hostEnv = environment.toAA();
		Value[Key] rendered;
		void prepare(Scope scope_, string name, const ref SandboxConfig sandbox)
		{
			foreach (key; keys.keys)
				if (auto raw = key in sandbox.env)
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

	NativeHistoryProfile resolve(ref CydoConfig config, Agent agent,
		const ref ConfiguredNativeHistoryContext context) const
	{
		auto layers = nativeHistoryConfigLayers(config, agent, context);
		ResolvedSandbox profileEnv;
		resolveIsolationFlags(profileEnv, config.sandbox, layers.agent, layers.workspace, context.isolation);
		profileEnv.env = effectiveValues(config, layers, context);
		return resolveNativeHistoryProfile(profileEnv, layers.rule);
	}

private:
	string[string] effectiveValues(ref CydoConfig config, const ref NativeHistoryConfigLayers layers,
		const ref ConfiguredNativeHistoryContext context) const
	{
		string[string] result;
		foreach (key; ["HOME", layers.rule.profileEnvName])
		{
			if (auto value = key in layers.workspace.env)
				result[key] = preparedValue(Key(Scope.workspace, context.workspaceName, key), *value);
			else if (auto value = key in layers.agent.env)
				result[key] = preparedValue(Key(Scope.agent, context.agentName, key), *value);
			else if (auto value = key in config.sandbox.env)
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
		return expandAllTildes(raw, environment.get("HOME", ""));
	}
}

ResolvedNativeHistoryContext resolveNativeHistoryContext(
	ref CydoConfig config,
	Agent agent,
	const ref ConfiguredNativeHistoryContext context, Nullable!AgentScopeHost scopeHost,
	RuntimeDirBase runtimeBase, const(PreparedNativeHistoryEnv)* prepared = null)
{
	auto layers = nativeHistoryConfigLayers(config, agent, context);
	AgentSandboxConfig agentSandbox;
	agentSandbox.configureSandbox = (ref SandboxPaths paths, ref string[string] env) {
		agent.configureSandbox(paths, env);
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
		import cydo.runtime.launch.memory_scope : resolveAgentMemoryScope;
		sandbox.memoryScope = resolveAgentMemoryScope(config, layers.agent,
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
	import cydo.runtime.launch.sandbox : cleanup, prepareProcessLaunch;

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
		auto launch = prepareProcessLaunch(resolved.sandbox, resolved.rule,
			resolved.profile, "", agent.executableName(resolved.sandbox.env));
		assert(launch.nativeHistoryRule.driver == AgentDriver.codex);
		assert(launch.nativeHistoryProfile.root == profileRoot);
		assert(exists(profileRoot));
		write(buildPath(profileRoot, "config.toml"), "provider = \"configured\"\n");
		auto sourceTempFiles = launch.sandbox.tempFiles.dup;
		assert(sourceTempFiles.length > 0);
		foreach (tempFile; sourceTempFiles)
			assert(launch.cmdPrefix.canFind(tempFile));

		bool failed;
		auto completion = new Promise!string;
		completion.then((string result) {
		}).except((Exception e) {
			failed = true;
		}).finish({
			cleanup(launch.sandbox);
		}).ignoreResult();
		if (succeeds)
			completion.fulfill("result");
		else
			completion.reject(new Exception("failed"));
		socketManager.loop();

		assert(failed == !succeeds);
		assert(launch.sandbox.tempFiles.length == 0);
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
	import std.algorithm : canFind, sort;
	import std.conv : to;
	import std.file : exists, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath;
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
			"COPILOT_HOME", ".copilot", true),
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
		if (isolated)
			expected ~= "HOME=" ~ isolatedBaselineHome;
		// The caller already compares this environment to the complete golden;
		// preserve its runtime iteration order in the emitted argv.
		foreach (key, value; launch.sandbox.env)
			expected ~= key ~ "=" ~ value;
		assert(launch.wrapperPrefix == expected);
		version (linux)
			expected ~= [cydoBinaryPath, "sandbox-init", "--"];
		assert(launch.cmdPrefix == expected);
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
		if (golden.agentName == "claude")
		{
			expectedEnv["CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING"] = "1";
			expectedEnv["CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT"] = "0";
		}

		CydoConfig config;
		config.sandbox.isolate_filesystem = SetInfo!bool(false);
		config.sandbox.isolate_processes = SetInfo!bool(false);
		config.sandbox.isolate_environment = SetInfo!bool(false);
		config.sandbox.env = expectedEnv.dup;
		if (golden.agentName == "claude")
			expectedEnv["CLAUDE_CODE_STARTUP_FAILURE_RESULTS"] = "1";
		AgentConfig configured;
		configured.driver = SetInfo!AgentDriver(golden.agent.driver, true);
		config.agents[golden.agentName] = configured;
		auto context = ConfiguredNativeHistoryContext(golden.agentName, "", "", false);
		auto resolved = resolveNativeHistoryContext(config, golden.agent, context, Nullable!AgentScopeHost.init, runtimeBase);
		auto profileRoot = buildPath(childHome, golden.homeRelativeDefault);
		auto launch = prepareProcessLaunch(resolved.sandbox, resolved.rule,
			resolved.profile, workDir, golden.agent.executableName(resolved.sandbox.env));

		assert(resolved.profile.driver == golden.agent.driver);
		assert(resolved.profile.root == profileRoot);
		assert(launch.sandbox.env == expectedEnv);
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
			auto mcpPath = buildPath(profileRoot, "mcp-configs", "cydo-71.json");
			assert(golden.agent.lastMcpConfigPath == mcpPath);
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
		if (golden.agentName == "claude")
		{
			isolatedExpectedEnv["CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING"] = "1";
			isolatedExpectedEnv["CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT"] = "0";
		}

		CydoConfig isolatedConfig;
		isolatedConfig.sandbox.isolate_filesystem = SetInfo!bool(false);
		isolatedConfig.sandbox.isolate_processes = SetInfo!bool(false);
		isolatedConfig.sandbox.isolate_environment = SetInfo!bool(true);
		isolatedConfig.sandbox.env = isolatedExpectedEnv.dup;
		if (golden.agentName == "claude")
			isolatedExpectedEnv["CLAUDE_CODE_STARTUP_FAILURE_RESULTS"] = "1";
		AgentConfig isolatedConfigured;
		isolatedConfigured.driver = SetInfo!AgentDriver(golden.agent.driver, true);
		isolatedConfig.agents[golden.agentName] = isolatedConfigured;
		auto isolatedResolved = resolveNativeHistoryContext(isolatedConfig, golden.agent,
			context, Nullable!AgentScopeHost.init, runtimeBase);
		auto isolatedProfileRoot = buildPath(isolatedHome, golden.homeRelativeDefault);
		auto isolatedLaunch = prepareProcessLaunch(isolatedResolved.sandbox,
			isolatedResolved.rule, isolatedResolved.profile, isolatedWorkDir,
			golden.agent.executableName(isolatedResolved.sandbox.env));

		assert(isolatedResolved.profile.root == isolatedProfileRoot);
		assert(isolatedResolved.profile.root != backendProfileSentinel);
		assert((golden.profileEnvName in isolatedLaunch.sandbox.env) is null);
		assert(isolatedLaunch.sandbox.env == isolatedExpectedEnv);
		assert(renderedPathGolden(isolatedLaunch)
			== pathGolden(isolatedExecutableDir, isolatedProfileRoot, isolatedHome, golden));
		assert(isolatedLaunch.requestedExecutable == isolatedExecutable);
		assert(isolatedLaunch.executablePath == isolatedExecutable);
		assertFullPrefix(isolatedLaunch, isolatedWorkDir, true,
			isolatedHome);
		assert(!isolatedLaunch.cmdPrefix.canFind(backendProfileSentinel));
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
			DriverHistoryLaunch delegate() obtainLaunch, HistoryTarget target = HistoryTarget.init)
		{
			assert(0, "Unexpected driver history read");
		}
	}
}

version (linux) unittest // Only the selected workspace's limits wrap its agent launch.
{
	import configy.attributes : SetInfo;
	import cydo.agent.resolver : createConfiguredAgent;
	import cydo.runtime.config : AgentConfig, AgentDriver, MemorySize, WorkspaceConfig;
	import cydo.runtime.launch.sandbox : cleanup, prepareProcessLaunch;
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
	limited.sandbox.memory.max = SetInfo!MemorySize(MemorySize.fromString("1G"), true);
	config.workspaces = [limited, WorkspaceConfig("unlimited", root)];

	auto agent = createConfiguredAgent(config, "codex");
	auto host = Nullable!AgentScopeHost(AgentScopeHost("cydo-test.slice", "cydo.service"));
	void verifyLaunch(string workspace, Nullable!AgentScopeHost scopeHost, string firstArg)
	{
		auto context = ConfiguredNativeHistoryContext("codex", workspace, root, false);
		auto resolved = resolveNativeHistoryContext(config, agent, context, scopeHost, runtimeBase);
		auto launch = prepareProcessLaunch(resolved.sandbox, resolved.rule, resolved.profile, root);
		scope (exit) cleanup(launch.sandbox);
		assert(launch.cmdPrefix.length && launch.cmdPrefix[0] == firstArg, workspace);
	}

	verifyLaunch("limited", host, systemdRun);
	verifyLaunch("unlimited", host, "env");
	verifyLaunch("limited", Nullable!AgentScopeHost.init, "env");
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
