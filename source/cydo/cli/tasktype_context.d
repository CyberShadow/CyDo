module cydo.cli.tasktype_context;

import std.algorithm : filter, find, map;
import std.array : join;
import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.stdio : stderr, write, writefln, writeln;
import std.string : lineSplitter, strip;

import cydo.agent.resolver : agentLeaves, effectiveDefaultAgentName, resolveConfiguredAgent, resolveTaskAgentPolicy;
import cydo.cli.open_matching : pathIsUnderRoot;
import cydo.domain.task_types.definition : waitUntilAllowed;
import cydo.domain.task_types.definition : ContinuationDef, CreatableTaskDef, TaskTypeConfig, TaskTypeDef,
	UserEntryPointDef, SingletonDef, WorktreeMode, byName, computeReachesWorktree,
	formatCompactSingletonToolSummary, singletonsOfferedTo, isInteractive,
	computeReachesRequiredWorktree, computeTreeReadOnly, promptTemplateSource, renderPrompt, validateTaskTypes;
import cydo.domain.policy.unsandboxed_command : effectiveUnsandboxedCommandExecution;
import cydo.mcp.tool_descriptions : RenderedCydoToolsOptions, buildRenderedCydoToolsList;
import cydo.runtime.config : CydoConfig, SandboxConfig, UnsandboxedCommandExecution;
import cydo.runtime.launch.sandbox_resolver : resolveIsolationFlags;
import cydo.runtime.launch.types : ResolvedSandbox;
import cydo.protocol : TaskOverrides;
import cydo.workflow.sessions.task_runner : resolveTaskSandboxPolicy;

private string renderDumpContextToolsSection(
	TaskTypeConfig config,
	string typeName,
	ref CydoConfig runtimeConfig,
	string project,
	string workspaceOverride = null,
	string agentOverride = null,
)
{
	string rendered = "─── MCP Tools ───\n\n";
	auto singletons = singletonsOfferedTo(config.types, config.entryPoints, config.singletons, typeName);
	auto def = config.types.byName(typeName);
	string workspaceName;
	SandboxConfig workspaceSandbox;
	foreach (ref workspace; runtimeConfig.workspaces)
	{
		bool matches = workspaceOverride !is null
			? workspace.name == workspaceOverride
			: project.length > 0 && pathIsUnderRoot(project, workspace.root);
		if (matches)
		{
			workspaceName = workspace.name;
			workspaceSandbox = workspace.sandbox;
			break;
		}
	}
	enforce(workspaceOverride is null || workspaceName.length > 0,
		"Unknown workspace: '" ~ workspaceOverride ~ "'");

	auto entries = config.entryPoints.find!(entry => entry.resolvedType == typeName);
	auto policyAgent = resolveTaskAgentPolicy(runtimeConfig, def, workspaceName);
	auto agentName = agentOverride;
	if (agentName is null && entries.length)
		agentName = policyAgent.entryDefault(runtimeConfig, entries[0].name);
	else
	{
		if (agentName is null)
			agentName = effectiveDefaultAgentName(runtimeConfig, workspaceName);
		policyAgent.requireAllowed(agentName);
	}
	auto member = agentLeaves(runtimeConfig, agentName)[0];
	if (member != agentName)
		rendered ~= format("Pool '%s' rendered using member '%s'.\n\n", agentName, member);
	auto agent = resolveConfiguredAgent(runtimeConfig, member);
	auto policy = resolveTaskSandboxPolicy(runtimeConfig, member, workspaceName, *def,
		TaskOverrides.init, isInteractive(config.types, config.entryPoints, typeName));
	ResolvedSandbox sandbox;
	resolveIsolationFlags(sandbox, runtimeConfig.sandbox, agent.config.sandbox,
		workspaceSandbox, policy.isolation);
	auto verdict = effectiveUnsandboxedCommandExecution(policy.verdict,
		sandbox.isolate_filesystem, sandbox.isolate_processes, policy.verdictSource);
	auto options = RenderedCydoToolsOptions(
		includeUnsandboxedCommand: verdict != UnsandboxedCommandExecution.no,
		includeCreateWorktree: computeReachesRequiredWorktree(config.types).get(typeName, false),
		includeWaitUntil: waitUntilAllowed(config.types, config.entryPoints, config.singletons, typeName));
	auto toolsList = buildRenderedCydoToolsList(config.types, config.entryPoints, typeName,
		formatCompactSingletonToolSummary(singletons), options);
	foreach (ref tool; toolsList.tools)
	{
		rendered ~= format("### %s\n\n", tool.name);
		if (tool.description.length > 0)
			rendered ~= tool.description ~ "\n\n";
	}
	return rendered;
}

void runDumpContext(TaskTypeConfig config, string[] promptDirs, string typeName,
	ref CydoConfig runtimeConfig, string project, string workspace, string agent)
{
	auto errors = validateTaskTypes(config.types, config.entryPoints, config.singletons,
		(string name) => agentLeaves(runtimeConfig, name), promptDirs);
	if (errors.length > 0)
	{
		foreach (e; errors)
			stderr.writefln("  WARN: %s", e);
		stderr.writeln();
	}

	auto types = config.types;
	auto entryPoints = config.entryPoints;

	auto defp = types.byName(typeName);
	if (defp is null)
	{
		stderr.writefln("Unknown task type '%s'", typeName);
		stderr.writefln("Available types: %s",
			types.map!(d => d.name).join(", "));
		return;
	}
	auto def = *defp;
	auto toolsSection = renderDumpContextToolsSection(config, typeName, runtimeConfig, project, workspace, agent);

	writefln("=== Agent Context for '%s' ===\n", typeName);

	{
		auto firstLine = def.agent_description.length > 0
			? def.agent_description.strip.lineSplitter.front.to!string : "—";
		writefln("Description:    %s", firstLine);
	}
	writefln("Model:          %s", def.model_class.source);
	writefln("Output:         %s", def.output_type.length == 0 ? "—"
		: def.output_type.map!(o => cast(string) o).join("+"));
	writefln("Read-only:      %s", def.read_only);
	auto treeRO = computeTreeReadOnly(types);
	writefln("Tree-read-only: %s", typeName in treeRO ? treeRO[typeName] : false);
	auto reachesWt = computeReachesWorktree(types);
	writefln("Reaches worktree: %s", typeName in reachesWt ? reachesWt[typeName] : false);
	writefln("Disk cleanup:   on_exit=%s, daily=%s, threshold_bytes=%s", def.disk_cleanup.on_exit,
		def.disk_cleanup.daily.length ? def.disk_cleanup.daily : "—", def.disk_cleanup.threshold_bytes);
	{
		auto epNames = entryPoints.filter!(ep => ep.resolvedType == typeName).map!(ep => ep.name).join(", ");
		writefln("Entry points:   %s", epNames.length > 0 ? epNames : "—");
	}
	if (def.max_turns > 0)
		writefln("Max turns:      %d", def.max_turns);
	if (def.on_yield.task_type.length > 0)
		writefln("On-yield:       %s%s%s",
			def.on_yield.task_type,
			def.on_yield.keep_context ? " (keep-context)" : "",
			def.on_yield.worktree != WorktreeMode.inherit
				? format(" (worktree: %s)", def.on_yield.worktree) : "");
	writefln("Disallowed:     (agent-specific)");
	writeln();

	writeln("─── Rendered Prompt (with placeholder \"<task description>\") ───");
	writeln();
	auto rendered = renderPrompt(def, "<task description>", promptDirs);
	writeln(rendered);
	writeln();

	{
		bool headerPrinted = false;
		foreach (ref srcDef; types)
		{
			foreach (cname, ref cont; srcDef.continuations)
			{
				if (cont.task_type != typeName || !cont.keep_context)
					continue;
				if (cont.prompt_template.length == 0)
					continue;
				if (!headerPrinted)
				{
					writeln("─── Incoming Continuation Prompts ───");
					writeln();
					headerPrinted = true;
				}
				writefln("From %s via '%s':", srcDef.name, cname);
				auto source = promptTemplateSource(promptDirs, cont.prompt_template);
				if (source !is null)
					writeln(source);
				else
					writefln("  (template not found: %s)", cont.prompt_template);
				writeln();
			}
		}
	}

	write(toolsSection);
}

unittest
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig;
	import std.algorithm : filter;
	import cydo.domain.task_types.definition : CreatableEntryPointDef;
	import std.array : array;
	import std.algorithm.searching : canFind;

	TaskTypeDef review;
	review.name = "review";
	review.agent_description = "Review the implementation.";
	review.creatable_entry_points = [CreatableEntryPointDef("review")];
	review.creatable_tasks = [CreatableTaskDef("implement", "implement", WorktreeMode.inherit, "", "", "Implement the requested change.")];
	review.continuations = [
		"finish": ContinuationDef("finish", true, WorktreeMode.inherit, "", "Wrap up in the same session."),
		"handoff": ContinuationDef("followup", false, WorktreeMode.inherit, "", "Hand off to a fresh task."),
	];

	TaskTypeDef implement;
	implement.name = "implement";
	implement.agent_description = "Write the code change.";

	TaskTypeDef finish;
	finish.name = "finish";
	finish.agent_description = "Finalize the result.";

	TaskTypeDef followup;
	followup.name = "followup";
	followup.agent_description = "Continue in a new task.";

	auto types = [review, implement, finish, followup];
	auto entryPoints = [UserEntryPointDef("review", "review", "Start a review task.", "", WorktreeMode.inherit)];

	auto singletons = [SingletonDef("follow-up", "followup", description: "Follow up on review.")];
	auto config = TaskTypeConfig(types, entryPoints, singletons);
	auto actual = buildRenderedCydoToolsList(types, entryPoints, "review",
		formatCompactSingletonToolSummary(singletons));

	CydoConfig runtimeConfig;
	runtimeConfig.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
	auto rendered = renderDumpContextToolsSection(config, "review", runtimeConfig, null);
	assert(rendered.canFind("### Request"));
	assert(rendered.canFind("- follow-up: Follow up on review."));
	assert(rendered.canFind("─── MCP Tools ───"));
	foreach (ref tool; actual.tools)
	{
		assert(rendered.canFind("### " ~ tool.name));
		if (tool.description.length > 0)
			assert(rendered.canFind(tool.description));
	}

	auto toolNames = actual.tools.map!(tool => tool.name).array;
	assert(toolNames == ["Bash", "Task", "SwitchMode", "Handoff",
		"AskUserQuestion", "Ask", "Answer", "Request", "CreateTask"]);
}

@("Dump-context prints the disk cleanup values a type inherits")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.domain.task_types.definition : TaskTypeLayerSource, composeTaskTypeLayers;
	import cydo.foundation.testing : TestDir;
	import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig;
	import std.algorithm : canFind;
	import std.file : readText;
	import std.path : buildPath;
	import std.stdio : File, stdout;

	auto config = composeTaskTypeLayers([TaskTypeLayerSource("a.yaml",
		"task_type_defaults: {disk_cleanup: {on_exit: false, threshold_bytes: 5}}\n"
		~ "task_types: {worker: {disk_cleanup: {daily: '03:00'}}, idle: {}}\n")]);
	CydoConfig runtimeConfig;
	runtimeConfig.default_agent = "claude";
	runtimeConfig.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));

	auto scratch = TestDir("dump-context");
	string dump(string typeName)
	{
		auto path = buildPath(scratch.path, typeName);
		{
			auto saved = stdout;
			stdout = File(path, "w");
			scope (exit) stdout = saved;
			runDumpContext(config, null, typeName, runtimeConfig, null, null, null);
		}
		return readText(path);
	}

	assert(dump("worker").canFind("Disk cleanup:   on_exit=false, daily=03:00, threshold_bytes=5\n"));
	assert(dump("idle").canFind("Disk cleanup:   on_exit=false, daily=—, threshold_bytes=5\n"));
}

@("Dump-context uses the project's default agent and workspace sandbox policy")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.foundation.platform.path : canonicalProjectPath;
	import cydo.foundation.testing : TestDir;
	import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, WorkspaceConfig;
	import cydo.runtime.config.limits : MemorySize;
	import std.algorithm : canFind;

	auto scratch = TestDir("dump-context");
	auto project = canonicalProjectPath(scratch.sub("workspace/project"));
	auto config = TaskTypeConfig([TaskTypeDef(name: "worker", unsandboxed_command_execution: "no")]);
	CydoConfig runtimeConfig;
	runtimeConfig.default_agent = "claude";
	runtimeConfig.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
	AgentConfig workspaceAgent;
	workspaceAgent.driver = SetInfo!AgentDriver(AgentDriver.codex);
	workspaceAgent.sandbox.isolate_processes = SetInfo!bool(true);
	workspaceAgent.sandbox.unsandboxed_command_execution = SetInfo!string("ask");
	runtimeConfig.agents["workspace-agent"] = workspaceAgent;
	runtimeConfig.sandbox.isolate_filesystem = SetInfo!bool(false);
	runtimeConfig.sandbox.isolate_processes = SetInfo!bool(false);
	runtimeConfig.sandbox.isolate_environment = SetInfo!bool(true);
	runtimeConfig.workspaces = [WorkspaceConfig(name: "local",
		root: canonicalProjectPath(scratch.sub("workspace")), default_agent: "workspace-agent")];

	enum heading = "### UnsandboxedCommand\n";
	assert(renderDumpContextToolsSection(config, "worker", runtimeConfig, project).canFind(heading));

	runtimeConfig.workspaces[0].sandbox.isolate_processes = SetInfo!bool(false);
	runtimeConfig.workspaces[0].sandbox.limits.memory.max = SetInfo!MemorySize(MemorySize.fromString("1G"));
	assert(!renderDumpContextToolsSection(config, "worker", runtimeConfig, project).canFind(heading));

	runtimeConfig.workspaces[0].sandbox.isolate_processes = SetInfo!bool(true);
	runtimeConfig.workspaces[0].sandbox.unsandboxed_command_execution = SetInfo!string("no");
	assert(!renderDumpContextToolsSection(config, "worker", runtimeConfig, project).canFind(heading));
}

@("Dump-context accepts explicit workspace and agent selections")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : AgentConfig, AgentDriver, WorkspaceConfig;
	import std.algorithm : canFind;
	import std.exception : collectException;

	enum project = "/workspace/inner/repo";
	enum heading = "### UnsandboxedCommand\n";
	auto config = TaskTypeConfig([TaskTypeDef(name: "worker", unsandboxed_command_execution: "ask")]);
	CydoConfig runtimeConfig;
	runtimeConfig.default_agent = "claude";
	runtimeConfig.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
	AgentConfig isolatedAgent;
	isolatedAgent.driver = SetInfo!AgentDriver(AgentDriver.codex);
	isolatedAgent.sandbox.isolate_processes = SetInfo!bool(true);
	runtimeConfig.agents["isolated"] = isolatedAgent;
	runtimeConfig.sandbox.isolate_filesystem = SetInfo!bool(false);
	runtimeConfig.sandbox.isolate_processes = SetInfo!bool(false);
	runtimeConfig.workspaces = [
		WorkspaceConfig(name: "outer", root: "/workspace", exclude: ["repo"]),
		WorkspaceConfig(name: "inner", root: "/workspace/inner", default_agent: "isolated"),
	];

	assert(!renderDumpContextToolsSection(config, "worker", runtimeConfig, project).canFind(heading));
	assert(renderDumpContextToolsSection(config, "worker", runtimeConfig, project, "inner").canFind(heading));
	assert(renderDumpContextToolsSection(config, "worker", runtimeConfig, project, null, "isolated").canFind(heading));
	assert(!renderDumpContextToolsSection(config, "worker", runtimeConfig, project, "inner", "claude").canFind(heading));

	auto badWorkspace = collectException(
		renderDumpContextToolsSection(config, "worker", runtimeConfig, project, "missing-workspace"));
	assert(badWorkspace && badWorkspace.msg.canFind("Unknown workspace: 'missing-workspace'"));
	auto badAgent = collectException(
		renderDumpContextToolsSection(config, "worker", runtimeConfig, project, "inner", "missing-agent"));
	assert(badAgent && badAgent.msg.canFind("cannot use agent 'missing-agent'"));

	config.entryPoints = [UserEntryPointDef("start-worker", "worker", "Start a worker.",
		"", WorktreeMode.inherit)];
	config.types[0].agent = "isolated";
	assert(renderDumpContextToolsSection(config, "worker", runtimeConfig, project).canFind(heading));
	config.types[0].allowed_agents = SetInfo!(string[])(["claude"], true);
	auto disallowedDefault = collectException(
		renderDumpContextToolsSection(config, "worker", runtimeConfig, project));
	assert(disallowedDefault && disallowedDefault.msg.canFind(
		"agent expression 'isolated' resolved to 'isolated'; allowed agents: [claude]"));
	auto disallowedExplicit = collectException(
		renderDumpContextToolsSection(config, "worker", runtimeConfig, project, null, "isolated"));
	assert(disallowedExplicit && disallowedExplicit.msg.canFind(
		"task type 'worker' cannot use agent 'isolated' in workspace 'outer'; allowed agents: [claude]"));
}

@("Dump-context renders a pool-only entry using its first member")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : AgentConfig, AgentDriver, AgentPoolConfig, PoolSpec;
	import std.algorithm : canFind;
	import std.exception : collectException;

	auto config = TaskTypeConfig([TaskTypeDef(name: "worker", unsandboxed_command_execution: "ask")]);
	CydoConfig runtimeConfig;
	runtimeConfig.default_agent = "claude-any";
	runtimeConfig.sandbox.isolate_filesystem = SetInfo!bool(false);
	runtimeConfig.sandbox.isolate_processes = SetInfo!bool(false);
	AgentConfig claude;
	claude.driver = SetInfo!AgentDriver(AgentDriver.claude);
	runtimeConfig.agents["claude-work"] = claude;
	claude.sandbox.isolate_processes = SetInfo!bool(true);
	runtimeConfig.agents["claude-home"] = claude;
	runtimeConfig.agents.pools["claude-any"] =
		AgentPoolConfig(pool: PoolSpec(members: ["claude-work", "claude-home"]));

	config.entryPoints = [UserEntryPointDef("start-worker", "worker", "Start a worker.",
		"", WorktreeMode.inherit)];
	config.types[0].agent = "claude-any";
	config.types[0].allowed_agents = SetInfo!(string[])(["claude-any"], true);
	auto rendered = renderDumpContextToolsSection(config, "worker", runtimeConfig, null);
	assert(rendered.canFind("Pool 'claude-any' rendered using member 'claude-work'."));
	assert(!rendered.canFind("### UnsandboxedCommand\n"));
	assert(renderDumpContextToolsSection(config, "worker", runtimeConfig, null, null, "claude-any") == rendered);
	auto error = collectException(
		renderDumpContextToolsSection(config, "worker", runtimeConfig, null, null, "claude-home"));
	assert(error && error.msg.canFind("cannot use agent 'claude-home'"));

	config.entryPoints = null;
	assert(renderDumpContextToolsSection(config, "worker", runtimeConfig, null)
		.canFind("Pool 'claude-any' rendered using member 'claude-work'."));
	error = collectException(renderDumpContextToolsSection(config, "worker", runtimeConfig, null, null, "claude-home"));
	assert(error && error.msg.canFind("cannot use agent 'claude-home'"));
	config.types[0].allowed_agents = SetInfo!(string[])(["claude-home"], true);
	error = collectException(renderDumpContextToolsSection(config, "worker", runtimeConfig, null));
	assert(error && error.msg.canFind("cannot use agent 'claude-any'"));
	assert(renderDumpContextToolsSection(config, "worker", runtimeConfig, null, null, "claude-home")
		.canFind("### UnsandboxedCommand\n"));
}
