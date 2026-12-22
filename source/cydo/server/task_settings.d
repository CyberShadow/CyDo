module cydo.server.task_settings;

import std.algorithm : filter;
import std.array : array, join;
import std.exception : enforce;
import std.format : format;
import std.logger : infof;
import std.typecons : Nullable;
import std.string : representation, strip;

import cydo.foundation.client : Client;
import ae.sys.data : Data;
import cydo.foundation.json : toJson;
import ae.utils.promise : Promise;

import cydo.agent.contract : Agent;
import cydo.agent.drivers.claude : normalizeClaudeEffort;
import cydo.agent.resolver : TaskAgent, TaskAgentName, TaskAgentState, isPoolName, resolveTaskAgentName,
	PrivilegedTaskOverrideRefusal, privilegedTaskOverrideError, taskOverrideLabel,
	resolveAllowPrivilegedTaskOverrides, resolveConfiguredAgent, displayNameForDriver,
	TaskAgentCheck, isSelectableAgentName, renderEntryDefaultAgent, resolveTaskAgentPolicy;
import cydo.agent.session : AgentSession, ModelChange, betweenTurnsRejection;
import cydo.domain.task_types.definition : TaskTypeDef, UserEntryPointDef, SingletonDef, byName,
	isInteractive, loadTaskTypeSystemPrompt, renderPromptSource, resolvePromptSource,
	resolveSystemPromptSource, applyTaskOverrides, copyTaskTypeDefinition, hasTaskSystemPrompt, singletonsOfferedTo, resolveModelClass, taskTypeChangeDestinations,
	taskTypeChangeDestinationRefusal, taskTypeChangeInteractiveSet, TaskOverrideCarry, TaskOverrideDrop;
import cydo.domain.task_types.status_file : evaluateStatusFile;
import cydo.domain.tasks.lifecycle : TaskTypeChange;
import cydo.domain.tasks.audience : TaskAudience, singletonOf, taskAudience;
import cydo.domain.tasks.model : TaskData, TaskTable, statusFilePromptVar;
import cydo.protocol : ErrorMessage, TaskOverrides, TaskSettingsDefaults, TaskSettingsMessage,
	TaskStatus, TaskTypeChangeChoice, WsMessage, WsRequestType;
import cydo.runtime.config : AgentDriver, CydoConfig, ModelSpec, SandboxConfig, driverSupportsEffort;
import cydo.runtime.launch.sandbox_resolver : resolveIsolationFlags;
import cydo.runtime.launch.types : ResolvedSandbox, TaskIsolationOverrides;
import cydo.server.runtime_state : RuntimeState;
import cydo.server.task_list : TaskList;
import cydo.web.snapshots : TaskSettingsDefaultsScope;
import cydo.workflow.history.native_history : ConfiguredNativeHistoryContext;
import cydo.workflow.sessions.task_runner : TaskSessionRunner, resolveCheckedTaskSandboxPolicy,
	resolveTaskSandboxPolicy, validateTaskReadOnly;
import cydo.workflow.tools.backend : taskTypeChangeResetReasons;

version (unittest)
{
	import cydo.foundation.json : jsonParse;
	import cydo.agent.resolver : resolveTaskAgentName;
	import cydo.domain.task_types.definition : WorktreeMode;
	import cydo.runtime.config : AgentConfig;
}

package(cydo):

private string taskSelectionNotice(string agentNotice, const TaskOverrideDrop[] drops)
{
	import std.algorithm : map;
	if (!drops.length)
		return agentNotice;
	auto reset = "Reset overrides: " ~ drops.map!(drop =>
		taskOverrideLabel(drop.field) ~ " (" ~ drop.reason ~ ")").join(", ");
	return agentNotice.length ? agentNotice ~ ". " ~ reset : reset;
}

struct TaskSettingsHost
{
	void delegate(Client, Data) reply;
	RuntimeState runtimeState;
	TaskAgent delegate(const TaskData* task) taskAgent;
	const(TaskTypeDef)[] delegate(string projectPath) taskTypesForProject;
	const(UserEntryPointDef)[] delegate(string projectPath) entryPointsForProject;
	string[] delegate(string projectPath) promptSearchPath;
	const(SingletonDef)[] delegate(string projectPath) singletonsForProject;
	string delegate(const TaskData* td) outputPath;
	TaskData* delegate(int tid) getTask;
	Agent delegate(int tid) agentForTask;
	AgentSession delegate(int tid) sessionForTask;
	ConfiguredNativeHistoryContext delegate(const TaskData* td) taskNativeHistoryContext;
	string delegate(int tid, ConfiguredNativeHistoryContext context, string[] isolationFields) validateHistoryProfile;
	void delegate(int tid, TaskOverrides overrides) persistTaskOverrides;
	void delegate(int tid) cancelTitleGeneration;
	void delegate(int tid, string title) persistTitle;
	void delegate(int tid, string title) broadcastTitleUpdate;
	void delegate(Client ws, WsMessage json, string error, string errorField, string notice) finishTaskWrite;
	void delegate(Client ws, WsMessage json, string error, string errorField, string notice) finishAsyncTaskWrite;
	void delegate(Exception e) failFast;
	bool delegate(ref const TaskData td) taskRunning;
	bool delegate(TaskData* task) isUnstartedDraft;
	string delegate(string projectPath) taskTypeLoadRefusal;
	TaskTypeChange delegate(const TaskData* task, const(TaskTypeDef) previous, const(TaskTypeDef) destination,
		string[] dirs) prepareContinuationChange;
	void delegate(int tid, string taskType) persistTaskType;
	void delegate(TaskData* task, string taskType, string entryPoint, string agentName,
		TaskOverrides overrides) commitTaskSelection;
}

private enum noStatusFileSystemPrompt = "Status file guidance requires a system prompt. This task has no system prompt.";

final class TaskSettings
{
	private TaskSettingsHost host;
	private bool[int] liveModelWrites;

	this(TaskSettingsHost host)
	{
		this.host = host;
	}

	private ref const(CydoConfig) config() => host.runtimeState.config;

	private bool startingDraft(TaskData* task)
	{
		return !task.firstSubmissionAccepted
			&& (task.outbox.length || host.sessionForTask(task.tid) !is null);
	}

	void validateSettingsWorkspace(string workspace)
	{
		import std.algorithm : canFind;
		enforce(workspace.length == 0 || config.workspaces.canFind!(ws => ws.name == workspace),
			"Unknown workspace: " ~ workspace);
	}

	string validateOverridesForTask(const TaskData* td, TaskOverrides replacement,
		string description, string* errorField, ModelSpec* resolvedModel = null,
		bool renderFirstPrompt = true)
	{
		import std.conv : to;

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
					if (renderFirstPrompt)
					{
						auto extraVars = ["tid": td.tid.to!string];
						if (auto singleton = singletonOf(*td, host.singletonsForProject(td.projectPath)))
						{
							extraVars["singleton"] = singleton.name;
							extraVars["steward_domain"] = singleton.steward_domain.strip;
						}
						renderPromptSource(description, source, output, extraVars);
					}
				}
				else
				{
					auto projectSingletons = host.singletonsForProject(td.projectPath);
					auto singletons = singletonsOfferedTo(types, entryPoints, projectSingletons, td.taskType);
					const audience = taskAudience(td, id => host.getTask(id), types, entryPoints, projectSingletons);
					auto patched = applyTaskOverrides(copyTaskTypeDefinition(def), replacement);
					auto statusFile = statusFilePromptVar(patched, audience == TaskAudience.userFacing,
						audience == TaskAudience.singleton, output);
					loadTaskTypeSystemPrompt(def, types, td.taskType, dirs,
						audience == TaskAudience.userFacing, config.suggestions, output,
						extraVars: ["tid": td.tid.to!string], singletons: singletons,
						sourceOverride: replacement.system_prompt_template,
						statusFile: statusFile);
				}
			}, errorField, !hasTaskSystemPrompt(typeDef, replacement.system_prompt_template)
				? noStatusFileSystemPrompt
				: td.firstSubmissionAccepted ? taskTypeChangeAgentRefusal(td, "Status file") : null);
		if (error.length)
			return error;
		auto effortChanged = td.overrides.effort != replacement.effort;
		auto modelChanged = td.overrides.model_class != replacement.model_class;
		if (!effortChanged && !modelChanged)
			return null;

		return validateModelOverrides(td.workspace, selected.name.require(), def, replacement,
			effortChanged, errorField, resolvedModel);
	}

	private string validateModelOverrides(string workspace, string agentName, const TaskTypeDef def,
		const TaskOverrides overrides, bool effortChanged,
		string* errorField, ModelSpec* resolvedModel = null)
	{
		import std.algorithm : canFind;

		auto agent = host.runtimeState.tryAgentByName(agentName);
		assert(agent !is null);
		auto spec = TaskSessionRunner.resolveTaskModel(workspace, agentName, agent, def, overrides);
		auto levels = agent.effortLevels;
		auto validationEffort = agent.driver == AgentDriver.claude ? normalizeClaudeEffort(spec.effort) : spec.effort;
		if (spec.effort.length && levels.length && !levels.canFind(validationEffort))
		{
			*errorField = effortChanged ? "effort" : "model_class";
			return "Invalid effort '" ~ spec.effort ~ "'. Choose " ~ levels.join(", ") ~ ".";
		}
		if (resolvedModel !is null)
			*resolvedModel = spec;
		return null;
	}

	TaskSettingsDefaultsScope resolveSnapshotSettings(string[] dirs)
	{
		return (const(TaskTypeDef) def, string edgeTemplate, bool interactive, string workspace,
			string agentName, string modelClass) {
			return resolveTaskSettingsDefaults(def, edgeTemplate, interactive, workspace,
				agentName, host.runtimeState.tryAgentByName(agentName), modelClass, dirs,
				interactive ? TaskAudience.userFacing : TaskAudience.agentic);
		};
	}

	TaskSettingsDefaults resolveTaskSettingsDefaults(const(TaskTypeDef) def, string edgeTemplate,
		bool interactive, string workspace, string agentName, Agent agent, string modelClass, string[] dirs,
		TaskAudience audience)
	{
		auto prompt = resolvePromptSource(def, dirs, edgeTemplate).text;
		auto role = resolveSystemPromptSource(def, dirs).text;
		return taskSettingsDefaults(config, workspace, agentName, def, interactive, modelClass,
			host.runtimeState.describeModelClass(agentName, agent, modelClass), prompt, role, audience);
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
	}

	void validateStoredTemplateOverrides(const TaskData* td, const TaskOverrides overrides, bool usesPromptTemplate)
	{
		validateStoredTemplateOverrides(td, overrides, usesPromptTemplate, host.taskAgent(td).name.require());
	}

	private void validateStoredTemplateOverrides(const TaskData* td, const TaskOverrides overrides,
		bool usesPromptTemplate, string candidate, string* errorField = null)
	{
		validateTemplateOverrides(overrides, usesPromptTemplate, candidate, td.workspace,
			resolveAllowPrivilegedTaskOverrides(config, candidate, td.workspace), errorField);
	}

	void setTaskOverrides(Client ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = host.getTask(tid);
		if (td is null)
			return host.finishTaskWrite(ws, json, "Task does not exist", null, null);
		if (startingDraft(td))
			return host.finishTaskWrite(ws, json, "The task is starting", null, null);

		auto changed = changedTaskOverrides(td.overrides, json.overrides);
		if (tid in liveModelWrites)
			return host.finishTaskWrite(ws, json, "A model change is already in progress",
				changed.length == 1 ? changed[0] : null, null);
		if (changed.length == 0)
			return host.finishTaskWrite(ws, json, null, null, null);

		void persist(bool asynchronous)
		{
			host.getTask(tid).overrides = json.overrides;
			host.persistTaskOverrides(tid, json.overrides);
			auto finish = asynchronous ? host.finishAsyncTaskWrite : host.finishTaskWrite;
			finish(ws, json, null, null, null);
		}

		auto session = host.sessionForTask(tid);
		auto alive = session !is null && session.alive;
		string errorField;
		ModelChange change;
		try
		{
			if (alive)
			{
				auto agent = host.agentForTask(tid);
				auto error = validateLiveOverrideChange(changed, agent.supportsLiveModelChange,
					!td.sending.isNull,
					displayNameForDriver(agent.driver), &errorField);
				if (error.length > 0)
					return host.finishTaskWrite(ws, json, error, errorField, null);
			}

			ModelSpec next;
			auto error = validateOverridesForTask(td, json.overrides, td.draft, &errorField, &next);
			if (error.length > 0)
				return host.finishTaskWrite(ws, json, error, errorField, null);
			if (td.agentSessionId.length)
			{
				import std.algorithm : filter, startsWith;
				import std.array : array;

				auto isolationFields = changed.filter!(field => field.startsWith("isolate_")).array;
				if (isolationFields.length)
				{
					// The isolation controls render their field errors together.
					errorField = isolationFields[0];
					auto context = host.taskNativeHistoryContext(td);
					context.isolation = TaskIsolationOverrides(json.overrides);
					error = host.validateHistoryProfile(tid, context, isolationFields);
					if (error.length)
						return host.finishTaskWrite(ws, json, error, errorField, null);
				}
			}
			if (alive)
			{
				import std.algorithm : canFind;

				auto modelChanged = changed.canFind("model_class");
				if (modelChanged)
					change.model = next.model;
				if (modelChanged || changed.canFind("effort"))
					change.effort = next.effort;
				assert(!change.model.isNull || !change.effort.isNull);
			}
		}
		catch (Exception e)
			return host.finishTaskWrite(ws, json, e.msg, errorField, null);

		if (!alive)
			return persist(false);

		liveModelWrites[tid] = true;
		Promise!void switched;
		try
			switched = session.setModel(change);
		catch (Exception e)
		{
			liveModelWrites.remove(tid);
			return host.finishTaskWrite(ws, json, e.msg, changed.length == 1 ? changed[0] : null, null);
		}
		switched.then(() {
			liveModelWrites.remove(tid);
			persist(true);
		}, (Exception e) {
			liveModelWrites.remove(tid);
			host.finishAsyncTaskWrite(ws, json, e.msg, changed.length == 1 ? changed[0] : null, null);
		}).except(host.failFast).ignoreResult();
	}

	void setTaskTitle(Client ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = host.getTask(tid);
		if (td is null)
			return host.finishTaskWrite(ws, json, "Task does not exist", null, null);

		const isDraft = td.status == TaskStatus.pending;
		string title;
		if (auto error = validateUserTitle(json.title, isDraft, title))
			return host.finishTaskWrite(ws, json, error, "title", null);

		if (title == td.title)
			return host.finishTaskWrite(ws, json, null, null, null);

		host.cancelTitleGeneration(tid);
		if (isDraft && title.length == 0)
			td.titleGenDone = false;
		td.title = title;
		host.persistTitle(tid, title);
		host.broadcastTitleUpdate(tid, title);
		host.finishTaskWrite(ws, json, null, null, null);
	}

	void requestTaskSettings(Client ws, WsMessage json)
	{
		try
		{
			auto td = host.getTask(json.tid);
			enforce(td !is null, "Task does not exist");
			auto agent = host.taskAgent(td).require();
			auto entryPoints = host.entryPointsForProject(td.projectPath);
			auto types = host.taskTypesForProject(td.projectPath);
			auto typeDef = types.byName(td.taskType);
			auto def = typeDef is null ? TaskTypeDef(name: td.taskType) : *typeDef;
			auto ep = entryPoints.byName(td.entryPoint);
			auto modelClass = resolveModelClass(def.model_class, td.workspace, td.agentName);
			auto audience = taskAudience(td, id => host.getTask(id), types, entryPoints,
				host.singletonsForProject(td.projectPath));
			auto defaults = resolveTaskSettingsDefaults(def, ep is null ? null : ep.prompt_template,
				types.isInteractive(entryPoints, td.taskType), td.workspace, td.agentName, agent, modelClass,
				host.promptSearchPath(td.projectPath), audience);
			if (!hasTaskSystemPrompt(typeDef, td.overrides.system_prompt_template))
			{
				defaults.status_file = false;
				defaults.status_file_refusal = noStatusFileSystemPrompt;
			}
			host.reply(ws, Data(toJson(TaskSettingsMessage(tid: json.tid, agent_name: td.agentName, task_type: td.taskType,
				task_types: taskTypeChangeChoice(td), defaults: defaults, overrides: td.overrides)).representation));
		}
		catch (Exception e)
			host.reply(ws, Data(toJson(ErrorMessage("error", e.msg, json.tid)).representation));
	}

	void setTaskType(Client ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = host.getTask(tid);
		auto destination = json.task_type;
		void reject(string error) { host.finishTaskWrite(ws, json, error, "task_type", null); }

		if (tid < 0 || td is null)
			return reject("Task does not exist");
		if (destination.length == 0)
			return reject("Unknown task type: ");
		if (destination == td.taskType)
			return host.finishTaskWrite(ws, json, null, null, null);
		if (host.taskRunning(*td))
			return reject("End the task to change type");
		if (!td.firstSubmissionAccepted)
			return reject("Choose an entry point to change a draft's type");
		if (auto refusal = host.taskTypeLoadRefusal(td.projectPath))
			return reject(refusal);

		if (auto refusal = taskTypeChangeAgentRefusal(td))
			return reject(refusal);

		auto types = host.taskTypesForProject(td.projectPath);
		auto entries = host.entryPointsForProject(td.projectPath);
		auto sources = taskTypeChangeInteractiveSet(types, entries);
		auto source = td.taskType;
		auto previous = types.byName(source);
		if (source !in sources || previous is null)
			return reject("Only interactive tasks can change type; '" ~ source ~ "' is not one");

		auto destinations = entries.filter!(entry => entry.allowsWorkspace(td.workspace)).array;
		if (auto refusal = taskTypeChangeDestinationRefusal(types, destinations, taskTypeChangeInteractiveSet(types, destinations),
			destination, td.hasWorktree))
			return reject(refusal);

		TaskTypeChange change;
		try
		{
			auto nextType = types.byName(destination);
			resolveTaskAgentPolicy(config, nextType, td.workspace).requireAllowed(td.agentName, TaskAgentCheck.keep);
			change = host.prepareContinuationChange(td, *previous,
				*nextType, host.promptSearchPath(td.projectPath));
		}
		catch (Exception e)
			return reject(e.msg);

		change.commit(td, tid, host.persistTaskType, host.persistTaskOverrides);
		auto reasons = taskTypeChangeResetReasons(change);
		infof("Type change: tid=%d %s → %s (user)%s", tid, source, destination,
			reasons.length ? " reset overrides: " ~ reasons : "");
		host.finishTaskWrite(ws, json, null, null, null);
	}

	void setEntryPoint(Client ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = host.getTask(tid);
		if (tid < 0 || td is null)
			return host.finishTaskWrite(ws, json, "Task does not exist", null, null);
		if (startingDraft(td))
			return host.finishTaskWrite(ws, json, "The task is starting", null, null);
		if (!host.isUnstartedDraft(td))
		{
			if (json.entry_point.length == 0)
				return host.finishTaskWrite(ws, json, "Unknown entry point: ", null, null);
			if (td.entryPoint == json.entry_point)
				return host.finishTaskWrite(ws, json, null, null, null);
			if (td.firstSubmissionAccepted)
				return host.finishTaskWrite(ws, json,
					"The entry point is fixed once the task has started; change its type instead", null, null);
			if (host.taskRunning(*td))
				return host.finishTaskWrite(ws, json, "End the task to change entry point", null, null);
		}
		auto result = applyDraftSelection(td, Nullable!string(json.entry_point), null, Nullable!TaskOverrides.init);
		host.finishTaskWrite(ws, json, result.error, result.errorField, result.notice);
	}

	void setAgentName(Client ws, WsMessage json)
	{
		auto tid = json.tid;
		auto td = host.getTask(tid);
		if (tid < 0 || td is null)
			return host.finishTaskWrite(ws, json, "Task does not exist", null, null);
		if (startingDraft(td))
			return host.finishTaskWrite(ws, json, "The task is starting", null, null);
		if (json.agent_name.length == 0)
			return host.finishTaskWrite(ws, json, "Unknown agent: ", null, null);
		if (td.agentName != json.agent_name && host.taskRunning(*td))
			return host.finishTaskWrite(ws, json, "End the task to change agent", null, null);
		if (!isSelectableAgentName(config, json.agent_name))
			return host.finishTaskWrite(ws, json, "Unknown agent: " ~ json.agent_name, "agent", null);
		if (host.isUnstartedDraft(td))
		{
			auto result = applyDraftSelection(td, Nullable!string.init, json.agent_name, Nullable!TaskOverrides.init);
			return host.finishTaskWrite(ws, json, result.error, result.errorField, result.notice);
		}
		if (isPoolName(config, json.agent_name))
			return host.finishTaskWrite(ws, json,
				"Pick a concrete agent; a pool assigns an agent when a draft's first message is sent.", "agent", null);
		try
		{
			auto type = host.taskTypesForProject(td.projectPath).byName(td.taskType);
			enforce(type !is null, "Unknown task type: " ~ td.taskType);
			resolveTaskAgentPolicy(config, type, td.workspace).requireAllowed(json.agent_name);
			if (td.agentName == json.agent_name)
				return host.finishTaskWrite(ws, json, null, null, null);
			auto error = validateAgentChange(td, json.agent_name);
			if (error.length)
				return host.finishTaskWrite(ws, json, error, "agent", null);
			validateStoredTemplateOverrides(td, td.overrides, !td.firstSubmissionAccepted, json.agent_name);
		}
		catch (Exception e)
			return host.finishTaskWrite(ws, json, e.msg, "agent", null);
		host.commitTaskSelection(td, td.taskType, td.entryPoint, json.agent_name, td.overrides);
		host.finishTaskWrite(ws, json, null, null, null);
	}

	void setDraftSelection(Client ws, WsMessage json)
	{
		if (json.agent_name !is null && !json.agent_name.length)
			return host.finishTaskWrite(ws, json, "Unknown agent: ", "agent", null);
		if (json.entry_point !is null && !json.entry_point.length)
			return host.finishTaskWrite(ws, json, "Unknown entry point: ", "entry_point", null);
		if (json.entry_point is null && !json.agent_name.length && json.selection_overrides.isNull)
			return host.finishTaskWrite(ws, json, "set_draft_selection requires a selection change", null, null);
		auto entry = json.entry_point is null ? Nullable!string.init : Nullable!string(json.entry_point);
		auto task = host.getTask(json.tid);
		if (task !is null && startingDraft(task))
			return host.finishTaskWrite(ws, json, "The task is starting", null, null);
		auto result = applyDraftSelection(task, entry, json.agent_name, json.selection_overrides);
		host.finishTaskWrite(ws, json, result.error, result.errorField, result.notice);
	}

	private void reconcileDraftAgentOverrides(string agentName, ref TaskOverrideCarry carry)
	{
		if (!carry.kept.effort.isNull
			&& !driverSupportsEffort(resolveConfiguredAgent(config, agentName).driver))
		{
			carry.kept.effort.nullify();
			carry.dropped ~= TaskOverrideDrop("effort", "agent '" ~ agentName ~ "' does not support effort");
		}
	}

	private struct DraftSelectionResult
	{
		string error;
		string errorField;
		string notice;
	}

	private DraftSelectionResult applyDraftSelection(TaskData* task, Nullable!string requestedEntry,
		string explicitAgent, Nullable!TaskOverrides overrides)
	{
		if (!host.isUnstartedDraft(task))
			return DraftSelectionResult("set_draft_selection requires an unstarted draft");

		string errorField;
		try
		{
			auto types = host.taskTypesForProject(task.projectPath);
			auto entries = host.entryPointsForProject(task.projectPath);
			auto entryPoint = requestedEntry.isNull ? task.entryPoint : requestedEntry.get;
			auto entry = requestedEntry.isNull ? null : entries.byName(entryPoint);
			if (!requestedEntry.isNull && (entry is null || !entry.allowsWorkspace(task.workspace)))
				return DraftSelectionResult("Unknown entry point: " ~ entryPoint, "entry_point");

			auto typeName = entry is null ? task.taskType : entry.resolvedType;
			auto changesEntryOrType = entryPoint != task.entryPoint || typeName != task.taskType;
			auto type = types.byName(typeName);
			if (type is null)
				return DraftSelectionResult("Unknown task type: " ~ typeName, "entry_point");

			auto policy = resolveTaskAgentPolicy(config, type, task.workspace);
			auto nextAgent = task.agentName;
			string switchNotice;
			errorField = "agent";
			if (explicitAgent.length)
			{
				policy.requireAllowed(explicitAgent);
				nextAgent = explicitAgent;
			}
			else if (changesEntryOrType)
			{
				auto disallowed = !policy.allows(task.agentName);
				bool usedPreviousDefault;
				if (!disallowed)
				{
					if (auto previous = types.byName(task.taskType))
					{
						try
							usedPreviousDefault = renderEntryDefaultAgent(config, previous, task.workspace) == task.agentName;
						catch (Exception)
						{
							// A broken source default does not establish that the saved agent was defaulted.
						}
					}
				}
				if (disallowed || usedPreviousDefault)
				{
					nextAgent = policy.entryDefault(config, entryPoint);
					switchNotice = disallowed
						? format("Agent switched to %s: %s allows [%s]", nextAgent, entryPoint, policy.allowed.join(", "))
						: format("Agent switched to %s: %s is the default for %s", nextAgent, nextAgent, entryPoint);
				}
			}

			if (!changesEntryOrType
				&& nextAgent == task.agentName && overrides.isNull)
				return DraftSelectionResult.init;

			auto base = overrides.isNull ? task.overrides : overrides.get;
			auto usesPromptTemplate = !task.firstSubmissionAccepted;
			errorField = null;
			auto proposed = TaskData(task.tid, task.workspace, task.projectPath);
			proposed.worktreeTid = task.worktreeTid;
			proposed.overrides = task.overrides;
			proposed.firstSubmissionAccepted = task.firstSubmissionAccepted;
			proposed.taskType = typeName;
			proposed.entryPoint = entryPoint;
			proposed.agentName = nextAgent;
			auto carry = TaskOverrideCarry(base);
			if (changesEntryOrType)
			{
				auto previous = types.byName(task.taskType);
				auto previousEntry = entries.byName(task.entryPoint);
				carry = TaskTypeChange(base, previous is null ? TaskTypeDef.init : *previous,
					*type, host.promptSearchPath(task.projectPath),
					previousEntry is null ? null : previousEntry.prompt_template,
					entry is null ? null : entry.prompt_template, usesPromptTemplate).carry;
			}
			if (isPoolName(config, nextAgent))
			{
				if (!overrides.isNull)
					resolveTaskAgentName(config, task.tid, nextAgent, false).require();
				foreach (field; changedTaskOverrides(TaskOverrides.init, carry.kept))
					carry.dropped ~= TaskOverrideDrop(field, "pool " ~ nextAgent ~ " assigns an agent when the draft is sent");
				carry.kept = TaskOverrides.init;
			}
			else
			{
				reconcileDraftAgentOverrides(nextAgent, carry);
				validateStoredTemplateOverrides(task, carry.kept, usesPromptTemplate, nextAgent, &errorField);
				resolveCheckedTaskSandboxPolicy(config, &proposed, host.taskAgent(&proposed).name, *type, carry.kept,
					types.isInteractive(entries, typeName), false, &errorField);
				if (!overrides.isNull)
				{
					auto error = validateOverridesForTask(&proposed, carry.kept, task.draft, &errorField);
					if (error.length)
						return DraftSelectionResult(error, errorField);
				}
			}

			auto notice = taskSelectionNotice(task.agentName != nextAgent ? switchNotice : null, carry.dropped);
			if (task.taskType != typeName || task.entryPoint != entryPoint
				|| task.agentName != nextAgent || task.overrides != carry.kept)
				host.commitTaskSelection(task, typeName, entryPoint, nextAgent, carry.kept);
			return DraftSelectionResult(null, null, notice);
		}
		catch (Exception e)
			return DraftSelectionResult(e.msg, errorField);
	}

	private string validateAgentChange(const TaskData* td, string newName)
	{
		auto selected = host.taskAgent(td);
		if (!td.agentBound && (td.status == TaskStatus.pending
			|| selected.name.state == TaskAgentState.unconfigured
			|| selected.name.state == TaskAgentState.unallocatedPool))
			return null;
		if (selected.agent is null)
			return "Agent '" ~ td.agentName
				~ "' is no longer configured; CyDo can't tell which driver this task's history needs";
		auto current = selected.require().driver;
		auto candidate = resolveConfiguredAgent(config, newName).driver;
		if (current != candidate)
			return format!"This task uses the %s driver; agent '%s' uses %s. A started task can only move to an agent with the same driver."(
				current, newName, candidate);
		if (td.agentSessionId.length == 0)
			return null;
		auto context = host.taskNativeHistoryContext(td);
		context.agentName = newName;
		return host.validateHistoryProfile(td.tid, context, null);
	}

	private TaskTypeChangeChoice taskTypeChangeChoice(const TaskData* td)
	{
		TaskTypeChangeChoice choice;
		if (!td.firstSubmissionAccepted)
			return choice;
		auto types = host.taskTypesForProject(td.projectPath);
		auto entries = host.entryPointsForProject(td.projectPath);
		choice.options = taskTypeChangeDestinations(types, entries, td.taskType, td.hasWorktree, td.workspace);
		choice.refusal = taskTypeChangeAgentRefusal(td);
		return choice;
	}

	private string taskTypeChangeAgentRefusal(const TaskData* td, string setting = "this task's type")
	{
		auto selected = host.taskAgent(td);
		if (selected.name.state == TaskAgentState.unconfigured)
			return "Agent '" ~ td.agentName
				~ "' is no longer configured; CyDo can't tell whether it can take a new system prompt";
		if (selected.name.state == TaskAgentState.boundPool || selected.name.state == TaskAgentState.unallocatedPool)
			return selected.name.unavailable;
		if (!selected.agent.supportsDeveloperPrompt)
			return "Agent '" ~ td.agentName
					~ "' can't receive a new system prompt when its session resumes, so " ~ setting ~ " can't change.";
		return null;
	}

	version (unittest) bool modelChangeInProgress(int tid) const => (tid in liveModelWrites) !is null;
}

private string[] changedTaskOverrides(const TaskOverrides current, const TaskOverrides replacement)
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
	AgentDriver driver, void delegate(string field) validateTemplate, string* errorField = null,
	lazy string statusFileRefusal = null)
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
		else static if (field == "status_file")
		{
			if (auto refusal = statusFileRefusal)
				return reject(field, refusal);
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
	import cydo.foundation.text.title : isTitleControlChar;

	if (title.byDchar.any!isTitleControlChar)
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
	string prompt, string role, TaskAudience audience)
{
	import std.conv : to;

	TaskSettingsDefaults result;
	auto configured = resolveConfiguredAgent(config, agentName);
	result.model_class = modelClass is null ? "" : modelClass;
	result.model = spec.model is null ? "" : spec.model;
	result.effort = spec.effort is null ? "" : spec.effort;
	result.supports_effort = driverSupportsEffort(configured.driver);
	auto policy = resolveTaskSandboxPolicy(config, agentName, workspace, def,
		TaskOverrides.init, interactive);
	result.read_only = policy.readOnly;
	result.status_file = evaluateStatusFile(def.status_file, "task type '" ~ def.name ~ "'",
		def.name, audience == TaskAudience.userFacing, audience == TaskAudience.singleton);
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
	td.overrides = TaskOverrides(
		prompt_template: Nullable!string("First message"),
		system_prompt_template: Nullable!string("Role"));

	auto error = validateTaskOverrides(config, &td, resolveTaskAgentName(config, td.tid, td.agentName, td.agentBound), inherited, TaskOverrides.init,
		false, AgentDriver.claude, null);
	assert(error == "The first message template cannot change after the first message", error);

	TaskOverrides replacement = td.overrides;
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
		TaskOverrides original;
		__traits(getMember, original, field) = true;
		td.overrides = original;
		TaskOverrides replacement = td.overrides;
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
	td.overrides = TaskOverrides(read_only: Nullable!bool(false));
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

unittest // Title writes validate, skip unchanged titles, and publish changes in order.
{
	import cydo.foundation.client : TestClient;

	enum tid = 1;
	TaskTable tasks;
	tasks[tid] = TaskData(tid, null, null);
	auto task = tid in tasks;
	task.title = "Original";
	task.titleGenDone = true;

	auto socket = new TestClient;
	scope (exit) socket.disconnect();
	string[] calls;
	string expectedError, expectedField, expectedTitle;
	WsMessage request;
	auto settings = new TaskSettings(TaskSettingsHost(
		getTask: id => id in tasks,
		cancelTitleGeneration: (id) {
			assert(id == tid);
			calls ~= "cancel";
		},
		persistTitle: (id, title) {
			assert(id == tid && title == expectedTitle && task.title == title);
			calls ~= "persist";
		},
		broadcastTitleUpdate: (id, title) {
			assert(id == tid && title == expectedTitle && task.title == title);
			calls ~= "broadcast";
		},
		finishTaskWrite: (ws, json, error, field, notice) {
			assert(ws is socket && json.tid == request.tid);
			assert(json.type == request.type && json.correlation_id == request.correlation_id);
			assert(error == expectedError && field == expectedField && notice.length == 0);
			calls ~= "finish";
		},
	));

	void setTitle(int id, string title, string result, string[] expectedCalls,
		string error = null, string field = null)
	{
		request = WsMessage(type: WsRequestType.set_task_title, tid: id, title: title, correlation_id: "title-write");
		expectedTitle = result;
		expectedError = error;
		expectedField = field;
		calls = null;
		settings.setTaskTitle(socket, request);
		assert(calls == expectedCalls);
		assert(task.title == result);
	}

	setTitle(tid + 1, "Other", "Original", ["finish"], "Task does not exist");
	setTitle(tid, " Original ", "Original", ["finish"]);
	assert(task.titleGenDone);
	setTitle(tid, " Updated ", "Updated", ["cancel", "persist", "broadcast", "finish"]);
	setTitle(tid, "two\nlines", "Updated", ["finish"],
		"Title must be a single line without control characters", "title");
	assert(task.titleGenDone);
	setTitle(tid, "", "", ["cancel", "persist", "broadcast", "finish"]);
	assert(!task.titleGenDone);
}

unittest // Draft model overrides persist in order without a live session.
{
	import std.file : write;
	import std.json : parseJSON;

	import cydo.agent.resolver : testTaskAgent;
	import cydo.foundation.testing : TestDir;
	import cydo.foundation.client : TestClient;
	import cydo.protocol : TaskCapabilities;
	import cydo.runtime.config : configPath;
	import cydo.server.config_resolution : loadRuntimeConfig;
	import cydo.server.runtime_state : RuntimeStateHost;
	import cydo.server.task_list : TaskLaunchAvailability, TaskListHost;
	import cydo.workflow.discovery.service : NativeSessionOwners;

	auto scratch = TestDir("task-settings-overrides");
	write(configPath(scratch.path), "workspaces: {}\n"
		~ "agents: {claude: {driver: claude}}\n");
	auto state = new RuntimeState(scratch.path, RuntimeStateHost());
	state.testConfig = loadRuntimeConfig(scratch.path);
	auto agent = state.tryAgentByName("claude");
	assert(agent !is null);

	enum tid = 1;
	TaskTable tasks;
	tasks[tid] = TaskData(tid, null, scratch.path);
	auto task = tid in tasks;
	task.taskType = "blank";
	task.agentName = "claude";
	auto replacement = jsonParse!TaskOverrides(`{"model_class":"small"}`);

	auto socket = new TestClient;
	scope (exit) socket.disconnect();
	string[] calls;
	size_t taskLookups, sessionLookups, validationCalls;
	TaskSettings settings;
	auto request = WsMessage(type: WsRequestType.set_task_overrides, tid: tid, correlation_id: "override-write");
	auto taskList = new TaskList(TaskListHost(
		getTask: id => id in tasks,
		forEachTask: (scope void delegate(ref TaskData) visit) {
			foreach (ref td; tasks)
				visit(td);
		},
		sessionForTask: (int) => null,
		taskCanKill: (int, out string, bool) => false,
		pauseUnavailable: (const TaskData*) => string.init,
		imageInputUnavailable: (ref TaskData, AgentSession) => string.init,
		tryEffectiveCwd: (const TaskData* td) => td.projectPath,
		capabilities: (ref TaskData, Agent*, Agent*) => TaskCapabilities.init,
		usageAgent: (int) => string.init,
		usageModel: (int) => string.init,
		draftImageSequence: () => 0L,
		launchAvailability: (ref const TaskData, bool, scope const(NativeSessionOwners)*) =>
			TaskLaunchAvailability.init,
	));
	import cydo.web.client_hub : ClientHub;
	auto hub = new ClientHub;
	hub.add(socket);
	taskList.seed(hub);
	tasks.bindObserver(taskList.publisher);
	taskList.publisher.detailsFor(tid);
	hub.beforeFakeSend = {
		assert(!taskList.publisher.hasPending);
		assert(task.overrides == replacement && !settings.modelChangeInProgress(tid));
		calls ~= "broadcast";
	};
	settings = new TaskSettings(TaskSettingsHost(
		runtimeState: state,
		getTask: (id) {
			++taskLookups;
			return id in tasks;
		},
		taskAgent: (td) {
			assert(td is task);
			assert(!settings.modelChangeInProgress(tid));
			++validationCalls;
			return testTaskAgent(td.agentName, agent);
		},
		taskTypesForProject: path => [TaskTypeDef(name: "blank")],
		entryPointsForProject: path => (UserEntryPointDef[]).init,
		promptSearchPath: path => (string[]).init,
		sessionForTask: (id) {
			assert(id == tid && !settings.modelChangeInProgress(tid));
			++sessionLookups;
			return AgentSession.init;
		},
		persistTaskOverrides: (id, overrides) {
			assert(id == tid && overrides == replacement && task.overrides == replacement);
			assert(!settings.modelChangeInProgress(tid));
			calls ~= "persist";
		},
		finishTaskWrite: (ws, json, error, field, notice) {
			assert(ws is socket && json.tid == tid);
			assert(json.type == request.type && json.correlation_id == request.correlation_id);
			assert(error.length == 0 && field.length == 0 && notice.length == 0, error);
			assert(!settings.modelChangeInProgress(tid));
			taskList.publisher.flush();
			calls ~= "finish";
		},
	));

	assert(!settings.modelChangeInProgress(tid));
	settings.setTaskOverrides(socket, request);
	assert(calls == ["finish"] && task.overrides == request.overrides);
	assert(taskLookups == 1 && sessionLookups == 1);
	assert(validationCalls == 0 && !settings.modelChangeInProgress(tid));

	calls = null;
	request.overrides = replacement;
	settings.setTaskOverrides(socket, request);
	assert(calls == ["persist", "broadcast", "finish"]);
	assert(parseJSON(socket.sent[0])["task"]["tid"].integer == tid);
	assert(task.overrides == replacement);
	assert(validationCalls == 1 && !settings.modelChangeInProgress(tid));
}

unittest // Draft selection rejects started tasks and explicitly empty agent names.
{
	import cydo.foundation.client : TestClient;

	enum tid = 1;
	TaskTable tasks;
	tasks[tid] = TaskData(tid, null, null);
	auto task = tid in tasks;
	task.firstSubmissionAccepted = true;
	task.entryPoint = "original";

	auto socket = new TestClient;
	scope (exit) socket.disconnect();
	WsMessage request;
	string expectedError, expectedField;
	size_t replies;
	auto settings = new TaskSettings(TaskSettingsHost(
		getTask: id => id in tasks,
		isUnstartedDraft: td => !td.firstSubmissionAccepted,
		commitTaskSelection: (td, taskType, entryPoint, agentName, overrides) {
			assert(0, "Refused draft selection must not commit");
		},
		finishTaskWrite: (ws, json, error, field, notice) {
			assert(ws is socket && json.tid == tid);
			assert(json.type == request.type && json.correlation_id == request.correlation_id);
			assert(error == expectedError, error);
			assert(field == expectedField && notice.length == 0);
			++replies;
		},
	));

	request = WsMessage(type: WsRequestType.set_draft_selection, tid: tid, entry_point: "replacement",
		correlation_id: "draft-entry");
	expectedError = "set_draft_selection requires an unstarted draft";
	settings.setDraftSelection(socket, request);
	assert(replies == 1 && task.entryPoint == "original");

	task.firstSubmissionAccepted = false;
	request = WsMessage(type: WsRequestType.set_draft_selection, tid: tid, agent_name: "",
		correlation_id: "draft-agent");
	expectedError = "Unknown agent: ";
	expectedField = "agent";
	settings.setDraftSelection(socket, request);
	assert(replies == 2);
}

unittest // Running tasks and unsubmitted drafts refuse type changes without persisting.
{
	import cydo.foundation.client : TestClient;

	enum tid = 1;
	TaskTable tasks;
	tasks[tid] = TaskData(tid, null, null);
	auto task = tid in tasks;
	task.taskType = "original";
	task.firstSubmissionAccepted = true;

	auto socket = new TestClient;
	scope (exit) socket.disconnect();
	auto request = WsMessage(type: WsRequestType.set_task_type, tid: tid, task_type: "replacement",
		correlation_id: "type-write");
	bool running = true;
	string expectedError = "End the task to change type";
	size_t replies;
	auto settings = new TaskSettings(TaskSettingsHost(
		getTask: id => id in tasks,
		taskRunning: (ref const TaskData td) => running,
		persistTaskType: (id, taskType) {
			assert(0, "Refused type change must not persist");
		},
		finishTaskWrite: (ws, json, error, field, notice) {
			assert(ws is socket && json.tid == tid);
			assert(json.type == request.type && json.correlation_id == request.correlation_id);
			assert(error == expectedError, error);
			assert(field == "task_type" && notice.length == 0);
			++replies;
		},
	));

	settings.setTaskType(socket, request);
	assert(replies == 1 && task.taskType == "original");

	running = false;
	task.firstSubmissionAccepted = false;
	expectedError = "Choose an entry point to change a draft's type";
	settings.setTaskType(socket, request);
	assert(replies == 2 && task.taskType == "original");
}

unittest // Accepted native titles always satisfy started-task user title validation.
{
	import std.array : join;
	import std.range : repeat;
	import cydo.foundation.text.title : normalizeNativeTitle;

	foreach (raw; [
		"  Fix\tthe\n widget  ",
		"a\u2028b",
		"a\u2029b\u0085c",
		"é".repeat(199).join,
	])
	{
		auto normalized = normalizeNativeTitle(raw);
		assert(normalized !is null);
		string trimmed;
		assert(validateUserTitle(normalized, false, trimmed) is null);
		assert(trimmed == normalized);
	}
}
