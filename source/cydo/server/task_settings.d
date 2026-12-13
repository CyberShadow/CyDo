module cydo.server.task_settings;

import std.array : join;
import std.exception : enforce;
import std.string : strip;

import cydo.agent.contract : Agent;
import cydo.agent.drivers.claude : normalizeClaudeEffort;
import cydo.agent.resolver : TaskAgent, TaskAgentName, TaskAgentState, agentMembers, isPoolName,
	viewAgentName, PrivilegedTaskOverrideRefusal, privilegedTaskOverrideError, taskOverrideLabel,
	resolveAllowPrivilegedTaskOverrides, resolveConfiguredAgent;
import cydo.agent.session : betweenTurnsRejection;
import cydo.domain.task_types.definition : TaskTypeDef, UserEntryPointDef, SingletonDef, byName,
	isInteractive, isUserFacingTask, loadTaskTypeSystemPrompt, renderPromptSource, resolvePromptSource,
	resolveSystemPromptSource, singletonsOfferedTo;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : TaskOverrides, TaskSettingsDefaults;
import cydo.runtime.config : AgentDriver, CydoConfig, ModelSpec, SandboxConfig, driverSupportsEffort;
import cydo.runtime.launch.sandbox_resolver : resolveIsolationFlags;
import cydo.runtime.launch.types : ResolvedSandbox, TaskIsolationOverrides;
import cydo.server.runtime_state : RuntimeState;
import cydo.web.snapshots : TaskSettingsDefaultsScope;
import cydo.workflow.sessions.task_runner : TaskSessionRunner, resolveCheckedTaskSandboxPolicy,
	resolveTaskSandboxPolicy, validateTaskReadOnly;

version (unittest)
{
	import ae.utils.json : jsonParse;
	import cydo.agent.resolver : resolveTaskAgentName;
	import cydo.domain.task_types.definition : WorktreeMode;
	import cydo.protocol : TaskStatus;
	import cydo.runtime.config : AgentConfig;
}

package(cydo):

struct TaskSettingsHost
{
	RuntimeState runtimeState;
	TaskAgent delegate(const TaskData* task) taskAgent;
	TaskTypeDef[] delegate(string projectPath) taskTypesForProject;
	UserEntryPointDef[] delegate(string projectPath) entryPointsForProject;
	string[] delegate(string projectPath) promptSearchPath;
	SingletonDef[] delegate(string projectPath) singletonsForProject;
	string delegate(const TaskData* td) outputPath;
}

final class TaskSettings
{
	private TaskSettingsHost host;

	this(TaskSettingsHost host)
	{
		this.host = host;
	}

	private ref const(CydoConfig) config() => host.runtimeState.config;

	void validateSettingsWorkspace(string workspace)
	{
		import std.algorithm : canFind;
		enforce(workspace.length == 0 || config.workspaces.canFind!(ws => ws.name == workspace),
			"Unknown workspace: " ~ workspace);
	}

	string validateOverridesForTask(const TaskData* td, TaskOverrides replacement,
		string description, string* errorField, ModelSpec* resolvedModel = null)
	{
		validateSettingsWorkspace(td.workspace);
		auto entryPoints = host.entryPointsForProject(td.projectPath);
		auto types = host.taskTypesForProject(td.projectPath);
		auto typeDef = types.byName(td.taskType);
		auto def = typeDef is null ? TaskTypeDef(name: td.taskType) : *typeDef;
		auto ep = entryPoints.byName(td.entryPoint);
		auto dirs = host.promptSearchPath(td.projectPath);
		auto selected = host.taskAgent(td);
		auto driver = selected.require().driver;
		auto error = validateTaskOverrides(config, td, selected.name, def, replacement,
			types.isInteractive(entryPoints, td.taskType), driver, (string field) {
				auto output = host.outputPath(td);
				if (field == "prompt_template")
				{
					auto source = resolvePromptSource(def, dirs,
						ep is null ? null : ep.prompt_template, replacement.prompt_template);
					renderPromptSource(def, description, source, output);
				}
				else
				{
					auto singletons = singletonsOfferedTo(types, entryPoints,
						host.singletonsForProject(td.projectPath), td.taskType);
					loadTaskTypeSystemPrompt(def, types, td.taskType, dirs,
						isUserFacingTask(types, entryPoints, td.taskType, td.parentTid),
						config.suggestions, output,
						singletons: singletons, sourceOverride: replacement.system_prompt_template);
				}
			}, errorField);
		if (error.length)
			return error;
		auto effortChanged = td.overrides.effort != replacement.effort;
		auto modelChanged = td.overrides.model_class != replacement.model_class;
		if (!effortChanged && !modelChanged && selected.name.state != TaskAgentState.unallocatedPool)
			return null;

		return validateModelOverrides(td.workspace, selected.name.stored, def, replacement,
			effortChanged, errorField, resolvedModel);
	}

	// Sub-unit B privatizes this once the remaining App callers move.
	package(cydo.server) string validateModelOverrides(string workspace, string agentName, const TaskTypeDef def,
		const TaskOverrides overrides, bool effortChanged,
		string* errorField, ModelSpec* resolvedModel = null)
	{
		import std.algorithm : canFind;

		const pool = isPoolName(config, agentName);
		ModelSpec agreed;
		foreach (index, member; agentMembers(config, agentName))
		{
			auto agent = host.runtimeState.tryAgentByName(member);
			assert(agent !is null);
			ModelSpec spec;
			try
				spec = TaskSessionRunner.resolveTaskModel(workspace, member, agent, def, overrides);
			catch (Exception e)
			{
				if (!pool)
					throw e;
				*errorField = "model_class";
				return "Pool member '" ~ member ~ "': " ~ e.msg;
			}
			auto levels = agent.effortLevels;
			auto validationEffort = agent.driver == AgentDriver.claude ? normalizeClaudeEffort(spec.effort) : spec.effort;
			if (spec.effort.length && levels.length && !levels.canFind(validationEffort))
			{
				auto invalidEffort = "Invalid effort '" ~ spec.effort ~ "'. Choose " ~ levels.join(", ") ~ ".";
				if (pool)
				{
					*errorField = "model_class";
					return "Pool member '" ~ member ~ "': " ~ invalidEffort;
				}
				*errorField = effortChanged ? "effort" : "model_class";
				return invalidEffort;
			}
			if (index == 0)
				agreed = spec;
			else if (agreed != spec)
				agreed = ModelSpec.init;
		}
		if (resolvedModel !is null)
			*resolvedModel = agreed;
		return null;
	}

	TaskSettingsDefaultsScope resolveSnapshotSettings(string[] dirs)
	{
		return (TaskTypeDef def, string edgeTemplate, bool interactive, string workspace,
			string agentName, string modelClass) {
			return resolveTaskSettingsDefaults(def, edgeTemplate, interactive, workspace,
				agentName, host.runtimeState.tryAgentByName(viewAgentName(config, agentName)), modelClass, dirs);
		};
	}

	TaskSettingsDefaults resolveTaskSettingsDefaults(TaskTypeDef def, string edgeTemplate,
		bool interactive, string workspace, string agentName, Agent agent, string modelClass, string[] dirs)
	{
		auto prompt = resolvePromptSource(def, dirs, edgeTemplate).text;
		auto role = resolveSystemPromptSource(def, dirs).text;
		return taskSettingsDefaults(config, workspace, agentName, def, interactive, modelClass,
			host.runtimeState.describeModelClass(agentName, agent, modelClass), prompt, role);
	}

	void validateNewTaskPoolModel(string workspace, string agentName, const TaskTypeDef destination)
	{
		if (isPoolName(config, agentName))
		{
			string errorField;
			auto error = validateModelOverrides(workspace, agentName, destination, TaskOverrides.init, false, &errorField);
			enforce(!error.length, error);
		}
	}

	void validateContinuationLaunch(const TaskData* task, const TaskTypeDef destination,
		const TaskOverrides overrides)
	{
		if (overrides != TaskOverrides.init)
		{
			auto types = host.taskTypesForProject(task.projectPath);
			auto entries = host.entryPointsForProject(task.projectPath);
			// Carry has already checked the stored template before parsing it.
			resolveCheckedTaskSandboxPolicy(config, task, host.taskAgent(task).name, destination, overrides,
				types.isInteractive(entries, destination.name), false);
		}
		if (isPoolName(config, task.agentName))
		{
			string errorField;
			auto error = validateModelOverrides(task.workspace, task.agentName, destination, overrides, false, &errorField);
			enforce(!error.length, error);
		}
	}

	void validateStoredTemplateOverrides(const TaskData* td, const TaskOverrides overrides, bool usesPromptTemplate)
	{
		validateStoredTemplateOverrides(td, overrides, usesPromptTemplate, host.taskAgent(td).name.require());
	}

	// Sub-unit B privatizes this once the remaining App callers move.
	package(cydo.server) void validateStoredTemplateOverrides(const TaskData* td, const TaskOverrides overrides,
		bool usesPromptTemplate, string candidate, string* errorField = null)
	{
		validateTemplateOverrides(overrides, usesPromptTemplate, candidate, td.workspace,
			resolveAllowPrivilegedTaskOverrides(config, viewAgentName(config, candidate), td.workspace), errorField);
	}
}

package(cydo.server) string[] changedTaskOverrides(const TaskOverrides current, const TaskOverrides replacement)
{
	import std.traits : FieldNameTuple;

	string[] changed;
	foreach (field; FieldNameTuple!TaskOverrides)
		if (__traits(getMember, current, field) != __traits(getMember, replacement, field))
			changed ~= field;
	return changed;
}

string validateLiveOverrideChange(string[] changed, bool supportsLive, bool submissionInFlight,
	string driverDisplayName, string* errorField)
{
	import std.algorithm : filter, map;
	import std.array : array;

	auto restartFields = changed.filter!(field => field != "model_class" && field != "effort").array;
	if (restartFields.length > 0)
	{
		*errorField = restartFields.length == 1 ? restartFields[0] : null;
		return "End the task to change " ~ restartFields.map!taskOverrideLabel.join(", ");
	}
	*errorField = changed.length == 1 ? changed[0] : null;
	if (!supportsLive)
		return driverDisplayName ~ " can't switch models in a running session. End the task to change.";
	if (submissionInFlight)
		return betweenTurnsRejection;
	*errorField = null;
	return null;
}

string validateTaskOverrides(const ref CydoConfig config, const TaskData* td, TaskAgentName selected,
	const TaskTypeDef inherited, const TaskOverrides replacement, bool interactive,
	AgentDriver driver, void delegate(string field) validateTemplate, string* errorField = null)
{
	import std.traits : FieldNameTuple;

	string reject(string field, string reason)
	{
		if (errorField !is null)
			*errorField = field;
		return reason;
	}

	TaskOverrides privilegedChanges;
	TaskOverrides sandboxChanges;
	foreach (field; FieldNameTuple!TaskOverrides)
	{
		if (__traits(getMember, td.overrides, field) == __traits(getMember, replacement, field))
			continue;
		static if (field == "prompt_template" || field == "system_prompt_template")
		{
			static if (field == "prompt_template")
				if (td.firstSubmissionAccepted)
					return reject(field, "The first message template cannot change after the first message");
			__traits(getMember, privilegedChanges, field) = __traits(getMember, replacement, field);
		}
		else static if (field == "allow_native_subagents")
		{
			if (!replacement.allow_native_subagents.isNull && replacement.allow_native_subagents.get
				&& inherited.creatable_tasks.length > 0)
				return reject(field, "Native subagents require a task type that cannot create tasks");
		}
		else static if (field == "effort")
		{
			if (!replacement.effort.isNull && replacement.effort.get.length > 0
				&& !driverSupportsEffort(driver))
				return reject(field, "The configured agent does not support effort");
		}
		else static if (field != "model_class")
		{
			__traits(getMember, sandboxChanges, field) = __traits(getMember, replacement, field);
		}
	}

	string[] loosenedFields;
	if (sandboxChanges != TaskOverrides.init)
	{
		try
		{
			auto policy = resolveTaskSandboxPolicy(config, selected.require(), td.workspace,
				inherited, sandboxChanges, interactive, errorField);
			loosenedFields = policy.loosenedFields;
		}
		catch (Exception e)
			return e.msg;
	}
	auto error = privilegedTaskOverrideError(privilegedChanges, td.agentName, td.workspace,
		resolveAllowPrivilegedTaskOverrides(config, selected.require(), td.workspace), loosenedFields, errorField: errorField);
	if (error !is null)
		return error;

	try
		validateTaskReadOnly(inherited.read_only, sandboxChanges.read_only, td.hasWorktree, td.ownsWorktree());
	catch (Exception e)
		return reject("read_only", e.msg);

	static foreach (field; ["prompt_template", "system_prompt_template"])
		if (!__traits(getMember, privilegedChanges, field).isNull)
		{
			try
				validateTemplate(field);
			catch (Exception e)
				return reject(field, e.msg);
		}
	return null;
}

string validateUserTitle(string title, bool isDraft, out string trimmed) pure
{
	import std.algorithm : any;
	import std.range : walkLength;
	import std.utf : byDchar;

	// Unicode Cc (C0 and C1), Zl (line separator), and Zp (paragraph separator).
	if (title.byDchar.any!(c => c <= 0x1F || (c >= 0x7F && c <= 0x9F)
		|| c == '\u2028' || c == '\u2029'))
		return "Title must be a single line without control characters";
	trimmed = title.strip();
	if (!isDraft && trimmed.length == 0)
		return "Title cannot be empty after a task has started";
	if (trimmed.byDchar.walkLength >= 200)
		return "Title must be under 200 characters";
	return null;
}

private TaskSettingsDefaults taskSettingsDefaults(const ref CydoConfig config, string workspace,
	string agentName, const TaskTypeDef def, bool interactive, string modelClass, ModelSpec spec,
	string prompt, string role)
{
	import std.conv : to;

	TaskSettingsDefaults result;
	agentName = viewAgentName(config, agentName);
	auto configured = resolveConfiguredAgent(config, agentName);
	result.model_class = modelClass is null ? "" : modelClass;
	result.model = spec.model is null ? "" : spec.model;
	result.effort = spec.effort is null ? "" : spec.effort;
	result.supports_effort = driverSupportsEffort(configured.driver);
	auto policy = resolveTaskSandboxPolicy(config, agentName, workspace, def,
		TaskOverrides.init, interactive);
	result.read_only = policy.readOnly;
	result.allow_native_subagents = def.allow_native_subagents;
	result.native_subagents_permitted = def.creatable_tasks.length == 0;
	result.unsandboxed_command_execution = to!string(policy.verdict);
	result.allow_privileged_overrides = resolveAllowPrivilegedTaskOverrides(config, agentName, workspace);

	const SandboxConfig defaultWorkspaceSandbox;
	const(SandboxConfig)* workspaceSandbox = &defaultWorkspaceSandbox;
	foreach (ref candidate; config.workspaces)
		if (candidate.name == workspace)
		{
			workspaceSandbox = &candidate.sandbox;
			break;
		}
	ResolvedSandbox isolation;
	resolveIsolationFlags(isolation, config.sandbox, configured.config.sandbox,
		*workspaceSandbox, TaskIsolationOverrides.init);
	result.isolate_filesystem = isolation.isolate_filesystem;
	result.isolate_processes = isolation.isolate_processes;
	result.isolate_environment = isolation.isolate_environment;
	result.prompt_template = prompt is null ? "" : prompt;
	if (role !is null)
		result.system_prompt_template = role;
	return result;
}

void validateTemplateOverrides(const TaskOverrides overrides, bool usesPromptTemplate,
	string agentName, string workspace, lazy bool allowed, string* errorField = null)
{
	auto error = privilegedTaskOverrideError(overrides, agentName, workspace, allowed,
		usesPromptTemplate: usesPromptTemplate, errorField: errorField);
	if (error !is null)
		throw new PrivilegedTaskOverrideRefusal(error);
}

unittest
{
	import std.array : replicate;
	import std.conv : to;

	string trimmed;
	assert(validateUserTitle("  ", true, trimmed) is null && trimmed.length == 0);
	assert(validateUserTitle("  ", false, trimmed) == "Title cannot be empty after a task has started");
	foreach (c; 0 .. 0xA0)
		if (c <= 0x1F || c >= 0x7F)
		{
			auto control = (cast(dchar) c).to!string;
			assert(validateUserTitle(control ~ "title", true, trimmed)
				== "Title must be a single line without control characters");
			assert(validateUserTitle("first" ~ control ~ "second", false, trimmed)
				== "Title must be a single line without control characters");
		}
	foreach (separator; ["\u2028", "\u2029"])
		assert(validateUserTitle("first" ~ separator ~ "second", false, trimmed)
			== "Title must be a single line without control characters");
	auto valid = "é".replicate(199);
	assert(validateUserTitle(" " ~ valid ~ " ", false, trimmed) is null && trimmed == valid);
	foreach (length; [200, 201])
		assert(validateUserTitle("é".replicate(length), false, trimmed) == "Title must be under 200 characters");
}

unittest // The sandbox gate rejects each loosening field and accepts tightening.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	auto inherited = TaskTypeDef(name: "worker", read_only: true,
		unsandboxed_command_execution: "ask");

	foreach (field, changes; [
		"read_only": `{"read_only":false}`,
		"unsandboxed_command_execution": `{"unsandboxed_command_execution":"yes"}`,
		"isolate_filesystem": `{"isolate_filesystem":false}`,
		"isolate_processes": `{"isolate_processes":true}`,
		"isolate_environment": `{"isolate_environment":false}`,
	])
	{
		auto replacement = jsonParse!TaskOverrides(changes);
		config.sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
		auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
			false, AgentDriver.claude, null);
		assert(error.canFind(taskOverrideLabel(field)) && error.canFind("sandbox.allow_privileged_task_overrides"), error);

		config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
			false, AgentDriver.claude, null) is null, field);
	}

	config.sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
	inherited.read_only = false;
	auto tightening = jsonParse!TaskOverrides(`{"read_only":true,"unsandboxed_command_execution":"no"}`);
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, tightening,
		false, AgentDriver.claude, null) is null);
}

unittest // Opting into loosening cannot make a shared worktree writable.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	td.worktreeTid = 2;
	auto inherited = TaskTypeDef(name: "worker", read_only: true);
	auto replacement = jsonParse!TaskOverrides(`{"read_only":false}`);
	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null);
	assert(error.canFind("Read-only") && error.canFind("sandbox.allow_privileged_task_overrides"), error);

	config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	string errorField;
	error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null, &errorField);
	assert(errorField == "read_only" && error == "A shared worktree cannot be made writable. "
		~ "Reset the override or use a task with its own worktree.", error);
	replacement.model_class = "large";
	string compoundErrorField;
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null, &compoundErrorField) == error);
	assert(compoundErrorField == "read_only");

	td.worktreeTid = td.tid;
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null) is null);
}

unittest // A first message freezes its template. A stopped task can change its role template.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	td.description = "Already submitted";
	td.firstSubmissionAccepted = true;
	td.status = TaskStatus.completed;
	auto inherited = TaskTypeDef(name: "worker");
	td.overrides.prompt_template = "First message";
	td.overrides.system_prompt_template = "Role";

	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, TaskOverrides.init,
		false, AgentDriver.claude, null);
	assert(error == "The first message template cannot change after the first message", error);

	auto replacement = td.overrides;
	replacement.system_prompt_template.nullify();
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null) is null);


	config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	replacement.system_prompt_template = "Updated role";
	bool validated;
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, (string field) {
			assert(field == "system_prompt_template");
			validated = true;
		}) is null && validated);
}

unittest // A launched, stopped task can change or reset isolation settings.
{
	import configy.attributes : SetInfo;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	td.agentSessionId = "previous-session";
	td.status = TaskStatus.completed;
	auto inherited = TaskTypeDef(name: "worker");

	static foreach (field; ["isolate_filesystem", "isolate_processes", "isolate_environment"])
	{{
		td.overrides = TaskOverrides.init;
		__traits(getMember, td.overrides, field) = true;
		auto replacement = td.overrides;
		__traits(getMember, replacement, field) = false;

		config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
		assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
			false, AgentDriver.claude, null) is null);

		config.sandbox.allow_privileged_task_overrides = SetInfo!bool(false);
		assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, TaskOverrides.init,
			false, AgentDriver.claude, null) is null);
	}}
}

unittest // A disabled gate permits clearing a stored sandbox-loosening override.
{
	import configy.attributes : SetInfo;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	td.agentName = "claude";
	td.overrides.read_only = false;
	auto inherited = TaskTypeDef(name: "worker", read_only: true);
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, TaskOverrides.init,
		false, AgentDriver.claude, null) is null);
}

unittest // A template validation error names both the field and the unknown variable.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	config.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	auto td = TaskData(1, "", "");
	auto inherited = TaskTypeDef(name: "worker");
	auto replacement = jsonParse!TaskOverrides(
		`{"prompt_template":"{{ read_only }}"}`);
	string errorField;
	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, (string field) {
			assert(field == "prompt_template");
			throw new Exception("Unknown variable read_only");
		}, &errorField);
	assert(errorField == "prompt_template" && error == "Unknown variable read_only", error);
}

unittest // Native subagents conflict with a type that can create CyDo tasks.
{
	import configy.attributes : SetInfo;
	import cydo.domain.task_types.definition : CreatableTaskDef;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	auto inherited = TaskTypeDef(name: "worker");
	inherited.creatable_tasks = [
		CreatableTaskDef("execute", "implement", WorktreeMode.inherit, "", "",
			"Implement the requested change."),
	];
	auto replacement = jsonParse!TaskOverrides(`{"allow_native_subagents":true}`);
	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null);
	assert(error.canFind("Native subagents"), error);

	replacement.allow_native_subagents = false;
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null) is null);
}

unittest // Copilot rejects an effort override that a driver with effort support accepts.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = [
		"claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude)),
		"copilot": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.copilot)),
	];
	auto td = TaskData(1, "", "");
	auto inherited = TaskTypeDef(name: "worker");
	auto replacement = jsonParse!TaskOverrides(`{"effort":"high"}`);
	assert(validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null) is null);

	td.agentName = "copilot";
	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.copilot, null);
	assert(error.canFind("effort"), error);
}

unittest // The sandbox verdict override accepts literal verdicts only.
{
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;

	CydoConfig config;
	config.agents = ["claude": AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude))];
	auto td = TaskData(1, "", "");
	auto inherited = TaskTypeDef(name: "worker");
	auto replacement = jsonParse!TaskOverrides(
		`{"unsandboxed_command_execution":"{{ default }}"}`);
	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, replacement,
		false, AgentDriver.claude, null);
	assert(error.canFind("unsandboxed commands"), error);
}

@("Live model override validation enforces the idle supporting task boundary")
unittest
{
	import std.algorithm : canFind;

	string field;
	assert(validateLiveOverrideChange(["model_class", "effort"], true, false,
		"Claude", &field).length == 0);
	assert(validateLiveOverrideChange(["model_class", "read_only"], true, false,
		"Claude", &field).canFind("End the task to change"));
	assert(field == "read_only");
	field = null;
	assert(validateLiveOverrideChange(["model_class"], false, false,
		"Copilot", &field).canFind("Copilot can't switch models"));
	assert(field == "model_class");
	field = null;
	assert(validateLiveOverrideChange(["effort"], true, true,
		"Claude", &field).canFind("Model can be switched between turns"));
	assert(field == "effort");
}
