module cydo.agent.resolver;

import cydo.foundation.platform.features : Feature, Platform, currentPlatform, requireDriverSupport, requireFeature;

import std.conv : to;
import std.array : join;
import std.algorithm : canFind, sort;
import std.exception : enforce;
import std.format : format;
import cydo.domain.task_types.definition : TaskTypeDef, UserEntryPointDef, resolveAgent;
import configy.attributes : SetInfo;

import cydo.agent.contract : Agent;
import cydo.agent.drivers.registry : agentRegistry;
import cydo.domain.policy.permissions : PermissionSettings;
import cydo.protocol : TaskOverrides;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, PermissionsConfig;
import cydo.runtime.launch.types : ResolvedSandbox;

struct ResolvedAgent
{
	string name;
	const AgentConfig config;
	AgentDriver driver;
}

ResolvedAgent resolveConfiguredAgent(const ref CydoConfig config, string agentName)
{
	auto ac = agentName in config.agents;
	if (!ac)
		throw new Exception("Unknown configured agent: " ~ agentName);
	if (!ac.driver.set)
		throw new Exception("Configured agent is missing a driver: " ~ agentName);
	return ResolvedAgent(agentName, *ac, ac.driver.value);
}

bool isConfiguredAgentName(const ref CydoConfig config, string agentName)
{
	return (agentName in config.agents) !is null;
}

const(string)[] agentLeaves(const ref CydoConfig config, string name)
{
	return config.agents.leaves(name);
}

bool isSelectableAgentName(const ref CydoConfig config, string name)
{
	return agentLeaves(config, name) !is null;
}

bool isPoolName(const ref CydoConfig config, string name)
{
	return (name in config.agents.pools) !is null;
}

enum TaskAgentState { configured, unallocatedPool, boundPool, unconfigured, driverUnavailable }

final class TaskAgentUnavailable : Exception
{
	TaskAgentState state;

	this(TaskAgentState state, string diagnostic)
	{
		super(diagnostic);
		this.state = state;
	}
}

string checkedAgentExecutable(Agent agent, ref ResolvedSandbox sandbox)
{
	if (auto reason = agent.unavailableReason(sandbox))
		throw new TaskAgentUnavailable(TaskAgentState.driverUnavailable, reason);
	return agent.executableName(sandbox.env);
}

struct TaskAgentName
{
	TaskAgentState state;
	string stored;
	string configured;
	string unavailable;

	string require() const
	{
		if (configured is null)
			throw new TaskAgentUnavailable(state, unavailable);
		return configured;
	}
}

TaskAgentName resolveTaskAgentName(const ref CydoConfig config, int tid, string stored, bool bound)
{
	import std.format : format;

	if (isConfiguredAgentName(config, stored))
		return TaskAgentName(TaskAgentState.configured, stored, stored);
	if (isPoolName(config, stored))
	{
		if (!bound)
			return TaskAgentName(TaskAgentState.unallocatedPool, stored, null, format!(
				"Task %s names pool %s. CyDo assigns one of its agents when the first message is sent. Pick a concrete agent to use agent-specific settings.")
				(tid, stored));
		return TaskAgentName(TaskAgentState.boundPool, stored, null, format!(
			"Task %s has native history but names pool %s. Restore the original agent under this name in the config to resume its history.")
			(tid, stored));
	}
	return TaskAgentName(TaskAgentState.unconfigured, stored, null, "Unknown configured agent: " ~ stored);
}

struct TaskAgent
{
	TaskAgentName name;
	Agent agent;

	Agent require()
	{
		name.require();
		assert(agent !is null);
		return agent;
	}
}

version (unittest) TaskAgent testTaskAgent(string name, Agent agent)
{
	return agent is null
		? TaskAgent(TaskAgentName(TaskAgentState.unconfigured, name, null,
			"Unknown configured agent: " ~ name))
		: TaskAgent(TaskAgentName(TaskAgentState.configured, name, name), agent);
}

Agent createAgentByDriver(AgentDriver driver)
{
	auto driverName = to!string(driver);
	foreach (ref entry; agentRegistry)
		if (entry.name == driverName)
		{
			requireFeature(entry.feature, driverName);
			return entry.create();
		}
	throw new Exception("Unknown driver: " ~ driverName);
}

Agent createConfiguredAgent(const ref CydoConfig config, string agentName)
{
	auto resolved = resolveConfiguredAgent(config, agentName);
	auto agent = createAgentByDriver(resolved.driver);
	agent.setSystemKeyword(config.system_keyword);
	return agent;
}

Agent tryCreateConfiguredAgent(const ref CydoConfig config, string agentName)
{
	if (!isConfiguredAgentName(config, agentName))
		return null;
	return createConfiguredAgent(config, agentName);
}

unittest
{
	import cydo.foundation.json : jsonParse;
	import cydo.protocol : HistoryBoundary, HistoryBoundaryKind, ItemStartedEvent, TurnResultEvent;

	CydoConfig config;
	config.system_keyword = "CYDO";
	AgentConfig configured;
	configured.driver = SetInfo!AgentDriver(AgentDriver.copilot, true);
	config.agents["custom-copilot"] = configured;
	auto agent = tryCreateConfiguredAgent(config, "custom-copilot");

	auto replay = agent.createHistoryReplay();
	auto wrapped = replay.translateHistoryLine(
		`{"type":"user.message","id":"wrapped","data":{"content":"[CYDO: bootstrap]"}}`, 0);
	auto ordinary = replay.translateHistoryLine(
		`{"type":"user.message","id":"ordinary","data":{"content":"[SYSTEM: bootstrap]"}}`, 0);
	assert(jsonParse!ItemStartedEvent(wrapped[0].translated).history_boundary == HistoryBoundary.init);
	assert(ordinary.length == 2 && jsonParse!TurnResultEvent(ordinary[0].translated).type == "turn/result");
	assert(jsonParse!ItemStartedEvent(ordinary[1].translated).history_boundary
		== HistoryBoundary("ordinary", HistoryBoundaryKind.user));
}

/// How tool calls of a task of the configured agent `agentName` in
/// `workspaceName` (empty = none) are decided: the `permissions` layers of
/// the global config, the agent entry and the workspace, in that order, as
/// `resolveSandbox` layers `sandbox`.
PermissionSettings resolvePermissionSettings(const ref CydoConfig config,
	string agentName, string workspaceName)
{
	import core.time : seconds;
	import std.exception : enforce;

	auto agent = resolveConfiguredAgent(config, agentName);
	PermissionsConfig[] layers = [config.permissions, agent.config.permissions];
	if (workspaceName.length > 0)
	{
		bool foundWorkspace;
		foreach (ref ws; config.workspaces)
			if (ws.name == workspaceName)
			{
				layers ~= ws.permissions;
				foundWorkspace = true;
				break;
			}
		enforce(foundWorkspace,
			"Permission settings for a deleted or unknown workspace: " ~ workspaceName);
	}

	PermissionSettings result;
	uint promptTimeout = 120;
	foreach (ref layer; layers)
	{
		if (layer.policy.set)
			result.policy = layer.policy.value;
		if (agent.driver == AgentDriver.claude && layer.auto_mode.set)
			result.autoMode = layer.auto_mode.value;
		if (agent.driver == AgentDriver.codex && layer.approval_policy.set)
			result.codexApprovalPolicy = layer.approval_policy.value;
		if (layer.prompt_timeout.set)
			promptTimeout = layer.prompt_timeout.value;
	}
	result.promptTimeout = promptTimeout.seconds;
	return result;
}

bool resolveAllowPrivilegedTaskOverrides(const ref CydoConfig config, string agentName, string workspaceName)
{
	SetInfo!bool result = config.sandbox.allow_privileged_task_overrides;
	auto agentSetting = resolveConfiguredAgent(config, agentName).config.sandbox.allow_privileged_task_overrides;
	if (agentSetting.set)
		result = agentSetting;
	if (workspaceName.length == 0)
		return result.set && result.value;

	foreach (ref workspace; config.workspaces)
		if (workspace.name == workspaceName)
		{
			auto setting = workspace.sandbox.allow_privileged_task_overrides;
			if (setting.set)
				return setting.value;
			return result.set && result.value;
		}
	throw new Exception("Privileged task override settings for a deleted or unknown workspace: "
		~ workspaceName);
}

final class PrivilegedTaskOverrideRefusal : Exception
{
	this(string message) { super(message); }
}

string taskOverrideLabel(string field) pure
{
	switch (field)
	{
		case "model_class": return "Model";
		case "effort": return "Effort";
		case "read_only": return "Read-only";
		case "status_file": return "Status file";
		case "allow_native_subagents": return "Native subagents";
		case "unsandboxed_command_execution": return "Unsandboxed commands";
		case "isolate_filesystem": return "Filesystem isolation";
		case "isolate_processes": return "Process isolation";
		case "isolate_environment": return "Environment isolation";
		case "prompt_template": return "First message template";
		case "system_prompt_template": return "System prompt template";
		default: assert(false, "Unknown override field: " ~ field);
	}
}

string privilegedTaskOverrideError(const TaskOverrides overrides, string agentName,
	string workspaceName, lazy bool allowed, string[] loosenedFields = null,
	bool usesPromptTemplate = true, string* errorField = null)
{
	string[] fields = loosenedFields;
	if (usesPromptTemplate && !overrides.prompt_template.isNull)
		fields ~= "prompt_template";
	if (!overrides.system_prompt_template.isNull)
		fields ~= "system_prompt_template";
	if (fields.length == 0 || allowed)
		return null;
	if (errorField !is null && fields.length == 1)
		*errorField = fields[0];
	import std.algorithm : map;
	return fields.map!taskOverrideLabel.join(", ") ~ (fields.length == 1 ? " requires " : " require ")
		~ "sandbox.allow_privileged_task_overrides for agent '"
		~ agentName ~ "' / workspace '" ~ workspaceName ~ "'. Reset the override or enable the setting.";
}

SetInfo!string resolveUnsandboxedCommandExecution(const ref CydoConfig config,
	string agentName, string workspaceName, out string source)
{
	SetInfo!string result = config.sandbox.unsandboxed_command_execution;
	source = "sandbox";
	auto agentVerdict = resolveConfiguredAgent(config, agentName)
		.config.sandbox.unsandboxed_command_execution;
	if (agentVerdict.set)
	{
		result = agentVerdict;
		source = "agents['" ~ agentName ~ "'].sandbox";
	}
	if (workspaceName.length == 0)
		return result;

	foreach (ref workspace; config.workspaces)
		if (workspace.name == workspaceName)
		{
			if (workspace.sandbox.unsandboxed_command_execution.set)
			{
				source = "workspaces['" ~ workspaceName ~ "'].sandbox";
				return workspace.sandbox.unsandboxed_command_execution;
			}
			return result;
		}
	throw new Exception("Unsandboxed command settings for a deleted or unknown workspace: "
		~ workspaceName);
}

string effectiveDefaultAgentName(const ref CydoConfig config, string workspaceName = "",
	Platform platform = currentPlatform)
{
	if (workspaceName.length > 0)
	{
		foreach (ref ws; config.workspaces)
			if (ws.name == workspaceName && ws.default_agent.length > 0)
			{
				if (!isSelectableAgentName(config, ws.default_agent))
					throw new Exception("Workspace '" ~ workspaceName
						~ "' default_agent references unknown configured agent: "
						~ ws.default_agent);
				return ws.default_agent;
			}
	}

	if (config.default_agent.length > 0)
	{
		if (!isSelectableAgentName(config, config.default_agent))
			throw new Exception("default_agent references unknown configured agent: "
				~ config.default_agent);
		return config.default_agent;
	}

	if (isSelectableAgentName(config, "claude"))
		return "claude";

	string[] claudeAgentNames;
	foreach (name, ref ac; config.agents)
	{
		if (!ac.driver.set)
			throw new Exception("Configured agent is missing a driver: " ~ name);
		if (ac.driver.value == AgentDriver.claude)
			claudeAgentNames ~= name;
	}

	if (claudeAgentNames.length == 1)
		return claudeAgentNames[0];
	if (claudeAgentNames.length > 1)
		throw new Exception("Multiple Claude-configured agents exist; set default_agent explicitly");

	requireFeature(Feature.claude, "Set default_agent explicitly", platform);
	throw new Exception("No default agent could be resolved");
}

enum TaskAgentCheck { choice, keep }

struct TaskAgentPolicy
{
	string[] allowed;
	private const(TaskTypeDef)* type;
	private string workspace;
	private const(string)[] workspaceAgents;
	private const(CydoConfig)* config;
	private Platform platform;

	bool allows(string agent, TaskAgentCheck check = TaskAgentCheck.choice)
	{
		if (allowed.canFind(agent))
			return true;
		if (check == TaskAgentCheck.keep && isConfiguredAgentName(*config, agent))
			foreach (name; allowed)
				if (agentLeaves(*config, name).canFind(agent))
					return true;
		return false;
	}

	void requireAllowed(string agent, TaskAgentCheck check = TaskAgentCheck.choice)
	{
		if (!isSelectableAgentName(*config, agent))
			requireDriverSupport(agent, format!"task type '%s'.agent (%s)"(type.name, agent), platform);
		enforce(allows(agent, check), format(
			"task type '%s' cannot use agent '%s' in workspace '%s'; allowed agents: [%s]",
			type.name, agent, workspace, allowed.join(", ")));
	}

	private string renderChoice(string choice, lazy string agent) const
	{
		try
			return agent;
		catch (Exception e)
			throw new Exception(format("%s in workspace '%s': agent expression '%s' failed: %s; allowed agents: [%s]",
				choice, workspace, type.agent.source, e.msg, allowed.join(", ")), e);
	}

	string typeAgent(lazy string renderedAgent, TaskAgentCheck check = TaskAgentCheck.choice)
	{
		auto agent = renderChoice("task type '" ~ type.name ~ "'", renderedAgent);
		requireAllowed(agent, check);
		return agent;
	}

	string entryDefault(const ref CydoConfig config, string entryPoint)
	{
		enforce(allowed.length > 0, format(
			"entry point '%s' cannot run in workspace '%s': task type allows [%s], workspace allows [%s]",
			entryPoint, workspace, type.allowed_agents.value.join(", "), workspaceAgents.join(", ")));
		auto agent = renderChoice("entry point '" ~ entryPoint ~ "'",
			renderEntryDefaultAgent(config, type, workspace));
		if (!isSelectableAgentName(config, agent))
			requireDriverSupport(agent, format!"entry point '%s', task type '%s'.agent (%s)"(entryPoint, type.name, agent), platform);
		enforce(allows(agent), format(
			"entry point '%s' in workspace '%s': agent expression '%s' resolved to '%s'; allowed agents: [%s]",
			entryPoint, workspace, type.agent.source, agent, allowed.join(", ")));
		return agent;
	}
}

string renderEntryDefaultAgent(const ref CydoConfig config, const TaskTypeDef* type, string workspace)
{
	return resolveAgent(type.agent, effectiveDefaultAgentName(config, workspace), workspace);
}

TaskAgentPolicy resolveTaskAgentPolicy(const ref CydoConfig config, const TaskTypeDef* type, string workspace,
	Platform platform = currentPlatform)
{
	assert(type !is null);
	const(string)[] workspaceAgents;
	foreach (ref ws; config.workspaces)
		if (ws.name == workspace)
		{
			workspaceAgents = ws.allowed_agents.value;
			break;
		}
	string[] allowed;
	foreach (name; config.agents.keys ~ config.agents.pools.keys)
		if ((workspaceAgents is null || workspaceAgents.canFind(name))
			&& (!type.allowed_agents.set || type.allowed_agents.value.canFind(name)))
			allowed ~= name;
	allowed.sort();
	return TaskAgentPolicy(allowed, type, workspace, workspaceAgents, &config, platform);
}

/// Whether both the entry point's `workspaces` and the workspace's
/// `allowed_entry_points` permit starting tasks here.
bool entryPointAllowed(const ref CydoConfig config, const ref UserEntryPointDef entry, string workspace)
{
	if (!entry.allowsWorkspace(workspace))
		return false;
	foreach (ref ws; config.workspaces)
		if (ws.name == workspace)
			return !ws.allowed_entry_points.set || ws.allowed_entry_points.value.canFind(entry.name);
	return true;
}

string displayNameForDriver(AgentDriver driver)
{
	auto driverName = to!string(driver);
	foreach (ref entry; agentRegistry)
		if (entry.name == driverName)
			return entry.displayName;
	return driverName;
}

unittest
{
	CydoConfig config;
	AgentConfig workClaude;
	workClaude.driver = typeof(workClaude.driver)(AgentDriver.claude, true);
	config.agents["work-claude"] = workClaude;

	auto resolved = resolveConfiguredAgent(config, "work-claude");
	assert(resolved.name == "work-claude");
	assert(resolved.driver == AgentDriver.claude);
	assert(resolved.config.driver.set);
	assert(resolved.config.driver.value == AgentDriver.claude);
}

unittest
{
	CydoConfig config;
	try
	{
		resolveConfiguredAgent(config, "missing");
		assert(false, "expected resolveConfiguredAgent to throw");
	}
	catch (Exception e)
		assert(e.msg == "Unknown configured agent: missing");
}

unittest
{
	import core.time : seconds;
	import configy.attributes : SetInfo;
	import cydo.runtime.config : WorkspaceConfig;

	CydoConfig config;
	config.permissions.policy = SetInfo!string("allow");
	config.permissions.prompt_timeout = SetInfo!uint(30);
	AgentConfig plain;
	plain.driver = SetInfo!AgentDriver(AgentDriver.claude);
	config.agents["claude"] = plain;
	AgentConfig auto_;
	auto_.driver = SetInfo!AgentDriver(AgentDriver.claude);
	auto_.permissions.auto_mode = SetInfo!bool(true);
	auto_.permissions.policy = SetInfo!string("auto");
	config.agents["claude-auto"] = auto_;
	auto ws = WorkspaceConfig("work", "/tmp");
	ws.permissions.policy = SetInfo!string("ask");
	config.workspaces = [ws, WorkspaceConfig("bare", "/tmp")];

	// Nothing set anywhere: the defaults.
	CydoConfig empty;
	empty.agents["claude"] = plain;
	auto defaults = resolvePermissionSettings(empty, "claude", "");
	assert(defaults.policy == "" && !defaults.autoMode && defaults.promptTimeout == 120.seconds);

	// Global only.
	auto global = resolvePermissionSettings(config, "claude", "bare");
	assert(global.policy == "allow" && !global.autoMode && global.promptTimeout == 30.seconds);

	// The agent layer replaces what it sets and keeps the rest.
	auto agent = resolvePermissionSettings(config, "claude-auto", "bare");
	assert(agent.policy == "auto" && agent.autoMode && agent.promptTimeout == 30.seconds);

	// The workspace layer comes last.
	auto workspace = resolvePermissionSettings(config, "claude-auto", "work");
	assert(workspace.policy == "ask" && workspace.autoMode);

	import std.exception : assertThrown;
	assertThrown!Exception(resolvePermissionSettings(config, "claude", "missing"));
	assertThrown!Exception(resolvePermissionSettings(config, "missing", "work"));
}

unittest
{
	import cydo.runtime.config : WorkspaceConfig;
	import std.exception : assertThrown;

	CydoConfig config;
	AgentConfig agent;
	agent.driver = SetInfo!AgentDriver(AgentDriver.codex);
	config.agents["codex"] = agent;
	config.workspaces = [WorkspaceConfig("local", "/tmp")];
	string source;
	assert(!resolveUnsandboxedCommandExecution(config, "codex", "local", source).set);
	config.sandbox.unsandboxed_command_execution = SetInfo!string("ask");
	assert(resolveUnsandboxedCommandExecution(config, "codex", "local", source).value == "ask");
	assert(source == "sandbox");
	config.agents["codex"].sandbox.unsandboxed_command_execution = SetInfo!string("no");
	assert(resolveUnsandboxedCommandExecution(config, "codex", "local", source).value == "no");
	assert(source == "agents['codex'].sandbox");
	config.workspaces[0].sandbox.unsandboxed_command_execution = SetInfo!string("ask");
	assert(resolveUnsandboxedCommandExecution(config, "codex", "local", source).value == "ask");
	assert(source == "workspaces['local'].sandbox");
	assertThrown!Exception(resolveUnsandboxedCommandExecution(config, "codex", "missing", source));
}

unittest
{
	import cydo.runtime.config.yaml : loadConfigYaml, parseConfigNode;

	enum path = "task-loosening.yaml";
	auto config = parseConfigNode!CydoConfig(loadConfigYaml(q"YAML
sandbox:
  allow_privileged_task_overrides: true
agents:
  inherited:
    driver: claude
  blocked:
    driver: claude
    sandbox:
      allow_privileged_task_overrides: false
  allowed:
    driver: claude
    sandbox:
      allow_privileged_task_overrides: true
workspaces:
  inherited:
    root: /tmp
  blocked:
    root: /tmp
    sandbox:
      allow_privileged_task_overrides: false
  allowed:
    root: /tmp
    sandbox:
      allow_privileged_task_overrides: true
YAML", path), path);

	assert(config.sandbox.allow_privileged_task_overrides.set);
	assert(!config.agents["inherited"].sandbox.allow_privileged_task_overrides.set);
	assert(!config.workspaces[0].sandbox.allow_privileged_task_overrides.set);
	assert(resolveAllowPrivilegedTaskOverrides(config, "inherited", "inherited"));
	assert(!resolveAllowPrivilegedTaskOverrides(config, "blocked", "inherited"));
	assert(resolveAllowPrivilegedTaskOverrides(config, "allowed", "inherited"));
	assert(!resolveAllowPrivilegedTaskOverrides(config, "allowed", "blocked"));
	assert(resolveAllowPrivilegedTaskOverrides(config, "blocked", "allowed"));

	auto defaults = parseConfigNode!CydoConfig(loadConfigYaml(q"YAML
workspaces: {}
agents:
  local:
    driver: claude
YAML", path), path);
	assert(!defaults.sandbox.allow_privileged_task_overrides.set);
	assert(!resolveAllowPrivilegedTaskOverrides(defaults, "local", ""));
}

@("Translated result text comes from the top-level turn result")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.runtime.config : AgentDriver;

	foreach (driver; [AgentDriver.claude, AgentDriver.codex, AgentDriver.copilot, AgentDriver.pi])
	{
		auto agent = createAgentByDriver(driver);
		assertThrown!AssertError(agent.extractResultText(
			`{"type":"turn/result","result":"turn summary"`));
		assert(agent.extractResultText(
			`{"result":"turn summary","type":"turn\/result"}`) == "turn summary");
		assert(agent.extractResultText(
			`{"item_id":"tool-1","item_type":"tool_use","result":"observable if misclassified","input":{"type":"turn/result","result":"decoy"},"type":"item/started"}`)
			== "");
	}
}

@("Only Claude accepts the legacy result type")
unittest
{
	import cydo.runtime.config : AgentDriver;

	foreach (driver; [AgentDriver.claude, AgentDriver.codex, AgentDriver.copilot, AgentDriver.pi])
	{
		auto agent = createAgentByDriver(driver);
		assert(agent.extractResultText(`{"result":"legacy reply","type":"result"}`)
			== (driver == AgentDriver.claude ? "legacy reply" : ""));
		assert(agent.extractResultText(
			`{"item_type":"tool_use","result":"decoy","input":{"type":"result"},"type":"item/started"}`) == "");
	}
}

@("Only a top-level translated turn result completes the turn")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.runtime.config : AgentDriver;

	foreach (driver; [AgentDriver.claude, AgentDriver.codex, AgentDriver.copilot, AgentDriver.pi])
	{
		auto agent = createAgentByDriver(driver);
		assertThrown!AssertError(agent.isTurnResult(
			`{"type":"turn/result","result":"turn summary"`));
		assert(!agent.isTurnResult(
			`{"item_id":"tool-1","item_type":"tool_use","input":{"type":"turn/result","result":"decoy"},"type":"item/started"}`));
		assert(agent.isTurnResult(`{"result":"turn summary","type":"turn\/result"}`));
	}
}

unittest // Entry point defaults and runtime choices use the same workspace intersection.
{
	import cydo.runtime.config : WorkspaceConfig;
	import std.exception : assertThrown;

	CydoConfig config;
	config.default_agent = "claude";
	config.agents = ["claude": AgentConfig.init, "personal": AgentConfig.init, "codex": AgentConfig.init];
	config.workspaces = [WorkspaceConfig(name: "client", default_agent: "personal",
		allowed_agents: SetInfo!(string[])(["personal", "codex"], true))];
	TaskTypeDef type;
	type.name = "review";
	auto policy = resolveTaskAgentPolicy(config, &type, "client");
	assert(policy.allowed == ["codex", "personal"]);
	assert(policy.entryDefault(config, "review") == "personal");

	type.allowed_agents = SetInfo!(string[])(["codex", "claude"], true);
	type.agent = "codex";
	policy = resolveTaskAgentPolicy(config, &type, "client");
	assert(policy.allowed == ["codex"]);
	assert(policy.entryDefault(config, "review") == "codex");
	assertThrown(policy.requireAllowed("personal"));

	type.agent = "{{ 'codex' if parent_agent_type == 'personal' else parent_agent_type }}";
	assert(policy.entryDefault(config, "review") == "codex");
	type.agent = "{{ parent_agent_type }}";
	assertThrown(policy.entryDefault(config, "review"));
	type.allowed_agents = SetInfo!(string[])(["claude"], true);
	policy = resolveTaskAgentPolicy(config, &type, "client");
	assert(policy.allowed.length == 0);
	assertThrown(policy.entryDefault(config, "review"));
}

unittest
{
	import std.algorithm : canFind;
	import std.exception : collectException;
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;

	CydoConfig config;
	config.agents["member"] = AgentConfig.init;
	config.agents.pools["claude"] = AgentPoolConfig(null, PoolSpec(["member"], PoolStrategy.round_robin));
	foreach (bound; [false, true])
	{
		auto member = resolveTaskAgentName(config, 7, "member", bound);
		assert(member.state == TaskAgentState.configured && member.require() == "member");
		auto missing = resolveTaskAgentName(config, 7, "missing", bound);
		assert(missing.state == TaskAgentState.unconfigured && missing.configured is null);
		auto missingError = collectException!TaskAgentUnavailable(missing.require());
		assert(missingError.state == TaskAgentState.unconfigured);
		assert(missingError.msg == "Unknown configured agent: missing");
	}
	auto draft = resolveTaskAgentName(config, 7, "claude", false);
	assert(draft.state == TaskAgentState.unallocatedPool && draft.configured is null);
	auto unallocated = collectException!TaskAgentUnavailable(draft.require());
	assert(unallocated !is null && unallocated.state == TaskAgentState.unallocatedPool);
	assert(unallocated.msg.canFind("Task 7 names pool claude")
		&& unallocated.msg.canFind("when the first message is sent"));
	auto bound = resolveTaskAgentName(config, 7, "claude", true);
	assert(bound.state == TaskAgentState.boundPool && bound.configured is null);
	auto conflict = collectException!TaskAgentUnavailable(bound.require());
	assert(conflict.state == TaskAgentState.boundPool);
	assert(conflict.msg.canFind("Restore the original agent under this name in the config"));
}

unittest // A pool and its members are distinct choices in a task type's allowlist.
{
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;
	import std.exception : assertThrown;

	CydoConfig config;
	config.agents["member"] = AgentConfig.init;
	config.agents.pools["pool"] = AgentPoolConfig(null, PoolSpec(["member"], PoolStrategy.round_robin));
	TaskTypeDef type;
	type.name = "review";
	type.allowed_agents = SetInfo!(string[])(["pool"], true);
	auto policy = resolveTaskAgentPolicy(config, &type, "local");
	assert(policy.typeAgent("pool") == "pool");
	assertThrown(policy.typeAgent("member"));

	type.allowed_agents = SetInfo!(string[])(["member"], true);
	policy = resolveTaskAgentPolicy(config, &type, "local");
	assert(policy.typeAgent("member") == "member");
	assertThrown(policy.typeAgent("pool"));
}

@("Codex approval policy follows global, agent, and workspace precedence")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : CodexApprovalPolicy, WorkspaceConfig;

	CydoConfig config;
	config.permissions.approval_policy = SetInfo!CodexApprovalPolicy(CodexApprovalPolicy.untrusted);
	AgentConfig codex;
	codex.driver = SetInfo!AgentDriver(AgentDriver.codex);
	config.agents["codex"] = codex;
	config.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));

	assert(resolvePermissionSettings(config, "codex", "").codexApprovalPolicy == CodexApprovalPolicy.untrusted);
	assert(resolvePermissionSettings(config, "claude", "").codexApprovalPolicy == CodexApprovalPolicy.never);

	config.agents["codex"].permissions.approval_policy = SetInfo!CodexApprovalPolicy(CodexApprovalPolicy.on_request);
	assert(resolvePermissionSettings(config, "codex", "").codexApprovalPolicy == CodexApprovalPolicy.on_request);

	auto workspace = WorkspaceConfig("work", "/tmp");
	workspace.permissions.approval_policy = SetInfo!CodexApprovalPolicy(CodexApprovalPolicy.never);
	config.workspaces = [workspace];
	assert(resolvePermissionSettings(config, "codex", "work").codexApprovalPolicy == CodexApprovalPolicy.never);
	config.workspaces[0].permissions.approval_policy = SetInfo!CodexApprovalPolicy(CodexApprovalPolicy.on_request);
	assert(resolvePermissionSettings(config, "claude", "work").codexApprovalPolicy == CodexApprovalPolicy.never);
}

unittest // Keeping context allows a concrete leaf of an allowed nested pool.
{
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;

	CydoConfig config;
	config.agents["member"] = AgentConfig.init;
	config.agents["unrelated"] = AgentConfig.init;
	config.agents.pools["inner"] = AgentPoolConfig(null, PoolSpec(["member"], PoolStrategy.round_robin));
	config.agents.pools["outer"] = AgentPoolConfig(null, PoolSpec(["inner"], PoolStrategy.round_robin));
	TaskTypeDef type;
	type.name = "review";
	type.allowed_agents = SetInfo!(string[])(["outer"], true);

	auto policy = resolveTaskAgentPolicy(config, &type, "local");
	assert(policy.allows("member", TaskAgentCheck.keep));
	assert(!policy.allows("member", TaskAgentCheck.choice));
	assert(!policy.allows("unrelated", TaskAgentCheck.keep));
}
