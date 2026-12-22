module cydo.web.snapshots;

version (unittest) import cydo.runtime.launch.types : NativeHistoryProfile, testLaunch;
version (unittest) import cydo.runtime.config : AgentDriver;
import std.algorithm : find, max, sort;
import std.conv : to;
import std.exception : enforce;
import std.file : exists, readText;
import std.logger : warningf;
import std.regex : matchAll, regex;
import std.typecons : Nullable;

import cydo.foundation.json : toJson;
import cydo.foundation.json : JsonOptions, encodeJson;
import cydo.foundation.json : SerializerOptions;

import cydo.agent.contract : Agent;
import cydo.domain.tasks.model : TaskData, stdTimeToUnixMillis, taskArchiveState;
import cydo.domain.task_types.definition : TaskTypeDef, UserEntryPointDef, byName,
	resolveModelClass, isInteractive;

import cydo.protocol : TaskLiveModel, TaskResourceKind, ConditionWaitView, EntryPointEntry, TaskSettingsDefaults, TypeInfoEntry, WorkspaceInfo, WorkspacesListMessage, AgentInfoEntry, AgentsListMessage, Notice, NoticesListMessage, ProjectTaskTypesListMessage, TaskCatalogRow, TaskDetails, TaskTypesListMessage, TasksListMessage, ImportUnavailableReason, TaskInputState, TaskStatus;
import cydo.runtime.config : CydoConfig, configPath, configWorkspaceName;
import cydo.agent.session : InputState;
import cydo.agent.resolver : TaskAgentCheck, TaskAgentPolicy, entryPointAllowed, resolveTaskAgentPolicy;
import cydo.protocol.fingerprint : serverProtocolFingerprint;
import cydo.protocol : HeicConversionStatus, ServerConfigEditorUi, ServerSidebarUi, ServerHistoryUi, ServerPerformanceUi, ServerRenderedTasksUi, ServerStatusMessage, ServerUi, ServerUsageUi, TaskActionRefusals, serverPathPrefix;

private string omitEmpty(string value)
{
	return value.length ? value : null;
}

TaskCatalogRow buildCatalogRow(ref TaskData td, size_t childCount, bool alive,
	string effectiveCwd, bool browseOnly, Nullable!TaskActionRefusals actionRefusals = Nullable!TaskActionRefusals.init,
	bool canKill = false, string usageAgent = null, string usageModel = null,
	string driver = null, string imageInputUnavailable = null, Nullable!TaskLiveModel liveModel = Nullable!TaskLiveModel.init)
{
	auto runningResource = td.resource.isVirtual && td.isRunning(alive);
	return TaskCatalogRow(
		tid: td.tid,
		agent_session_id: omitEmpty(td.agentSessionId),
		status: runningResource ? TaskStatus.active : td.status,
		childCount: childCount,
		parent_tid: td.parentTid,
		relation_type: omitEmpty(td.relationType),
		workspace: omitEmpty(td.workspace),
		project_path: omitEmpty(td.projectPath),
		// Explicit empty means unavailable, while absence uses the project path.
		effective_cwd: effectiveCwd == td.projectPath ? Nullable!string.init : Nullable!string(effectiveCwd.length ? effectiveCwd : ""),
		title: omitEmpty(td.title),
		task_type: omitEmpty(td.taskType),
		agent_bound: td.agentBound,
		error: omitEmpty(td.failureText),
		entry_point: omitEmpty(td.entryPoint),
		agent_name: omitEmpty(td.agentName),
		driver: omitEmpty(driver),
		image_input_unavailable: omitEmpty(imageInputUnavailable),
		overrides: td.overrides,
		live_model: liveModel,
		archived: td.archiving ? td.archivingTo : td.archived,
		archiving: td.archiving,
		alive: alive,
		resumable: td.agentSessionId.length > 0 && !alive && td.status != TaskStatus.importable && td.status != TaskStatus.sleeping,
		first_submission_accepted: td.firstSubmissionAccepted,
		isProcessing: td.processing || runningResource,
		ending: td.ending,
		end_requested: td.turns.endRequested,
		needsAttention: td.needsAttention,
		hasPendingQuestion: td.hasPendingQuestion,
		browse_only: browseOnly,
		last_active: stdTimeToUnixMillis(td.lastActive),
		draft: omitEmpty(td.draft),
		draft_rev: td.draftRev,
		outbox: td.outboxEntries(),
		draft_images: td.draftImages.dup,
		paused: td.paused,
		canKill: canKill,
		usage_agent: omitEmpty(usageAgent),
		usage_model: omitEmpty(usageModel),
		action_refusals: actionRefusals,
		resource_kind: td.resource.kind,
		resource_id: omitEmpty(td.resource.id),
		resource_missing: td.resourceMissing,
		tool_use_id: omitEmpty(td.resourceToolUseId));
}

TaskDetails buildTaskDetails(ref TaskData td,
	Nullable!(string[]) importWorkspaces, ImportUnavailableReason importUnavailableReason,
	string runtimeDriver = null, string killScope = null,
	Nullable!InputState sessionInput = Nullable!InputState.init, bool sessionEnding = false)
{
	assert(importWorkspaces.isNull == (td.status != TaskStatus.importable));
	auto inputState = sessionInput.isNull ? TaskInputState.stopped
		: sessionEnding ? TaskInputState.busy : sessionInput.get.to!string.to!TaskInputState;
	Nullable!ConditionWaitView conditionWait;
	if (!td.conditionWait.isNull)
	{
		const state = td.conditionWait.get();
		Nullable!long deadline;
		if (!state.spec.timeoutSeconds.isNull)
			deadline = state.startedAt + state.spec.timeoutSeconds.get * 1000;
		conditionWait = ConditionWaitView(state.spec.description, state.spec.command,
			state.spec.intervalSeconds, state.startedAt, deadline, state.lastCheckAt,
			state.nextCheckAt, state.checking, state.checkCount, state.consecutiveErrors, state.lastCheck);
	}
	return TaskDetails(inputState, conditionWait, omitEmpty(runtimeDriver),
		omitEmpty(killScope),
		td.creatorTid, stdTimeToUnixMillis(td.createdAt),
		// Explicit empty means an import offer has no eligible destinations.
		importWorkspaces, importUnavailableReason);
}

@("Task snapshots preserve pause state and the live pause refusal reason")
unittest
{
	import std.json : parseJSON;
	auto task = TaskData(1, "local", "/workspace/project");
	task.paused = true;
	auto dormant = buildCatalogRow(task, 0, false, task.projectPath, false);
	assert(dormant.paused && dormant.action_refusals.isNull);
	assert("action_refusals" !in parseJSON(toJson(dormant)));

	task.paused = false;
	auto admitted = buildCatalogRow(task, 0, true, task.projectPath, false,
		Nullable!TaskActionRefusals(TaskActionRefusals.init));
	assert(!admitted.paused && parseJSON(toJson(admitted))["action_refusals"].object.length == 0);

	enum reason = "Task is starting";
	auto starting = buildCatalogRow(task, 0, true, task.projectPath, false,
		Nullable!TaskActionRefusals(TaskActionRefusals(pause: Nullable!string(reason))));
	assert(!starting.paused && parseJSON(toJson(starting))["action_refusals"]["pause"].str == reason);
}

unittest
{
	auto task = TaskData(1, "local", "/workspace/project");
	auto draft = buildTaskDetails(task, Nullable!(string[]).init, ImportUnavailableReason.none);
	auto draftRow = buildCatalogRow(task, 0, false, task.projectPath, false);
	assert(!draftRow.agent_bound && !draftRow.first_submission_accepted);
	assert(draft.input_state == "stopped");

	{
		task.installLaunch(testLaunch(profile: NativeHistoryProfile(AgentDriver.claude, "/task-profile")).launch);
	}
	auto launching = buildTaskDetails(task, Nullable!(string[]).init, ImportUnavailableReason.none, sessionInput: Nullable!InputState(InputState.starting));
	assert(buildCatalogRow(task, 0, false, task.projectPath, false).agent_bound && !buildCatalogRow(task, 0, true, task.projectPath, false).resumable);
	assert(launching.input_state == "starting");
	auto failedLaunch = buildTaskDetails(task, Nullable!(string[]).init, ImportUnavailableReason.none,
		sessionInput: Nullable!InputState(InputState.starting), sessionEnding: true);
	assert(failedLaunch.input_state == "busy");
	auto stoppedWithProfile = buildCatalogRow(task, 0, false, task.projectPath, false);
	assert(stoppedWithProfile.agent_bound && !stoppedWithProfile.resumable);

	task.releaseLaunch();
	task.agentSessionId = "native-session";
	task.firstSubmissionAccepted = true;
	auto running = buildTaskDetails(task, Nullable!(string[]).init, ImportUnavailableReason.none, sessionInput: Nullable!InputState(InputState.ready));
	assert(buildCatalogRow(task, 0, false, task.projectPath, false).agent_bound && !buildCatalogRow(task, 0, true, task.projectPath, false).resumable
		&& buildCatalogRow(task, 0, true, task.projectPath, false).first_submission_accepted);
	assert(running.input_state == "ready");
	assert(buildCatalogRow(task, 0, true, task.projectPath, false).agent_session_id == task.agentSessionId);
	auto busy = buildTaskDetails(task, Nullable!(string[]).init, ImportUnavailableReason.none,
		sessionInput: Nullable!InputState(InputState.busy));
	assert(busy.input_state == "busy");
	auto ending = buildTaskDetails(task, Nullable!(string[]).init, ImportUnavailableReason.none,
		sessionInput: Nullable!InputState(InputState.ready), sessionEnding: true);
	assert(ending.input_state == "busy");
	auto stopped = buildTaskDetails(task, Nullable!(string[]).init, ImportUnavailableReason.none);
	auto stoppedRow = buildCatalogRow(task, 0, false, task.projectPath, false);
	assert(stoppedRow.agent_bound && stoppedRow.resumable && stoppedRow.agent_session_id == task.agentSessionId);
}

unittest
{
	import std.json : parseJSON;

	auto task = TaskData(1, "local", "/workspace/project");
	auto entry = buildCatalogRow(task, 0, true, task.projectPath, false, usageAgent: "/work", usageModel: "opus");
	assert(parseJSON(toJson(entry))["usage_model"].str == "opus");
}

string buildTasksList(TaskCatalogRow[] entries, bool complete, long draftImagesSeq, long revision = 0, string epoch = null, int historyTid = 0)
{
	return toJson(TasksListMessage("tasks_list", complete, draftImagesSeq, entries,
		complete ? Nullable!long(revision) : Nullable!long.init, complete ? epoch : null, historyTid));
}

struct TaskListPlacement
{
	int tid;
	int parent_tid;
	bool archived;
	string status;
	bool alive;
	bool virtualResource;
}

alias TaskListBuckets = int[][4];

bool[int] taskListFocusClosure(int focusTid,
	int delegate(int) parentOf, int[] delegate(int) childrenOf)
{
	bool[int] closure;
	for (auto tid = focusTid; tid > 0;)
	{
		auto parent = parentOf(tid);
		if (parent < 0)
			break;
		closure[tid] = true;
		tid = parent;
	}
	if (focusTid in closure)
		foreach (tid; childrenOf(focusTid))
			closure[tid] = true;
	return closure;
}

TaskListBuckets planTaskListPackets(TaskListPlacement[] entries, int focusTid = 0)
{
	size_t[int] indexByTid;
	int[][int] childrenByParent;
	int[] roots;
	int[] tids;

	foreach (index, ref entry; entries)
	{
		enforce(entry.tid > 0, "Task list entry tid must be positive");
		enforce((entry.tid in indexByTid) is null,
			"Task list entries must not contain duplicate tids");
		indexByTid[entry.tid] = index;
		tids ~= entry.tid;
	}

	foreach (ref entry; entries)
	{
		if (entry.parent_tid <= 0)
		{
			roots ~= entry.tid;
			continue;
		}
		enforce(entry.parent_tid != entry.tid,
			"Task list entries must not parent themselves");
		if (entry.parent_tid in indexByTid)
			childrenByParent[entry.parent_tid] ~= entry.tid;
		else
			roots ~= entry.tid;
	}

	sort(roots);
	sort(tids);
	foreach (tid; tids)
		if (auto children = tid in childrenByParent)
			sort(*children);

	enum VisitState { unvisited, visiting, visited }
	VisitState[int] visitStates;
	void validateAcyclic(int tid)
	{
		auto state = visitStates.get(tid, VisitState.unvisited);
		if (state == VisitState.visiting)
		{
			enforce(false, "Task list entries must not contain parent cycles");
			return;
		}
		if (state == VisitState.visited)
			return;

		visitStates[tid] = VisitState.visiting;
		if (auto children = tid in childrenByParent)
			foreach (childTid; *children)
				validateAcyclic(childTid);
		visitStates[tid] = VisitState.visited;
	}
	foreach (tid; tids)
		validateAcyclic(tid);

	auto focusClosure = taskListFocusClosure(focusTid,
		tid => tid in indexByTid ? max(0, entries[indexByTid[tid]].parent_tid) : -1,
		tid => childrenByParent.get(tid, null));

	TaskListBuckets buckets;
	bool[int] emitted;
	void emit(int tid, bool ancestorArchived, bool aliveStageOneRoot,
		bool traversalRoot)
	{
		auto entry = entries[indexByTid[tid]];
		auto archive = taskArchiveState(entry.archived, entry.virtualResource, ancestorArchived);
		auto stageOne = traversalRoot && entry.parent_tid <= 0
			&& !archive.effective && entry.status != "importable";
		size_t bucketIndex;
		if (archive.effective)
			bucketIndex = 3;
		else if (stageOne)
			bucketIndex = 0;
		else if (aliveStageOneRoot)
			bucketIndex = 1;
		else
			bucketIndex = 2;

		enforce((tid in emitted) is null,
			"Task list planner emitted a task more than once");
		emitted[tid] = true;
		buckets[(tid in focusClosure) ? 0 : bucketIndex] ~= tid;

		auto descendantAliveStageOneRoot = traversalRoot
			? stageOne && entry.alive
			: aliveStageOneRoot;
		if (auto children = tid in childrenByParent)
			foreach (childTid; *children)
				emit(childTid, archive.inheritedByChildren, descendantAliveStageOneRoot, false);
	}
	foreach (rootTid; roots)
		emit(rootTid, false, false, true);

	enforce(emitted.length == entries.length,
		"Task list planner did not emit every task exactly once");
	return buckets;
}

string buildWorkspacesList(WorkspaceInfo[] workspacesInfo)
{
	return toJson(WorkspacesListMessage("workspaces_list", workspacesInfo));
}

unittest // Virtual projects use the public key in the workspace list.
{
	import std.algorithm : canFind;

	auto workspace = WorkspaceInfo("w");
	workspace.projects = [typeof(workspace.projects[0])("p", "/p", true, false)];
	auto json = buildWorkspacesList([workspace]);
	assert(json.canFind(`"virtual":true`), json);
	assert(!json.canFind(`"virtual_":`), json);
}

alias TaskSettingsDefaultsScope = TaskSettingsDefaults delegate(
	const TaskTypeDef type, string edgeTemplate, bool interactive, string workspace, string agentName,
	string modelClass);

private enum taskTypesSerializer = SerializerOptions(
	SerializerOptions.NullHandling.asEmpty);

string buildTaskTypesList(
	const(TaskTypeDef)[] types,
	const(UserEntryPointDef)[] entryPoints,
	string defaultTaskType,
	string workspace,
	const ref CydoConfig config,
	out string[] agentErrors,
	TaskSettingsDefaultsScope settingsDefaults = null,
)
{
	TypeInfoEntry[] typeInfo;
	return encodeJson!(JsonOptions.init, taskTypesSerializer)(TaskTypesListMessage(
		"task_types_list",
		workspace,
		"",
		buildEntryPointEntries(types, entryPoints, workspace, config, settingsDefaults, typeInfo, agentErrors),
		typeInfo,
		defaultTaskType,
	));
}

string buildTaskTypesListForProject(
	string projectPath,
	const(TaskTypeDef)[] types,
	const(UserEntryPointDef)[] entryPoints,
	string workspace,
	const ref CydoConfig config,
	out string[] agentErrors,
	TaskSettingsDefaultsScope settingsDefaults = null,
)
{
	TypeInfoEntry[] typeInfo;
	return encodeJson!(JsonOptions.init, taskTypesSerializer)(ProjectTaskTypesListMessage(
		"project_task_types_list",
		workspace,
		projectPath,
		buildEntryPointEntries(types, entryPoints, workspace, config, settingsDefaults, typeInfo, agentErrors),
		typeInfo,
	));
}

string buildAgentsList(AgentInfoEntry[] entries, string defaultAgent)
{
	return toJson(AgentsListMessage("agents_list", entries, defaultAgent));
}

string readBuildId(string webDistDir)
{
	auto indexHtml = webDistDir ~ "index.html";
	if (!exists(indexHtml))
		return "";
	auto content = readText(indexHtml);
	auto m = matchAll(content, regex(serverPathPrefix ~ `/assets/index-([A-Za-z0-9_-]+)\.js`)).front;
	if (m.empty)
	{
		warningf("Could not extract build id from %s", indexHtml);
		return "";
	}
	return m[1].idup;
}

string buildServerStatus(bool authEnabled, string webDistDir, string configDir, const ref CydoConfig config,
	HeicConversionStatus heicConversion)
{
	const ui = config.ui;
	const renderedTasks = ui.performance.rendered_tasks;
	auto configEditor = ServerConfigEditorUi(config_path: configPath(configDir), workspace: "", project_path: "");
	if (ui.config_editor)
	{
		auto workspace = config.workspaces.find!(candidate => candidate.name == configWorkspaceName);
		configEditor = ServerConfigEditorUi(true, configEditor.config_path,
			configWorkspaceName, workspace[0].root, ["config.yaml", "task-types.yaml"]);
	}
	return toJson(ServerStatusMessage(
		"server_status",
		authEnabled,
		config.dev_mode,
		readBuildId(webDistDir),
		serverProtocolFingerprint(),
		ServerUi(ServerUsageUi(ui.usage.coloring, ui.usage.remaining),
			ServerSidebarUi(ui.sidebar.order, ui.sidebar.sort),
			ServerHistoryUi(ui.history.initial_events),
			ServerPerformanceUi(ServerRenderedTasksUi(renderedTasks.target,
				renderedTasks.unrenderAfter().total!"hnsecs" / 10_000.0,
				renderedTasks.idleDelay().total!"hnsecs" / 10_000.0)),
			configEditor),
		heicConversion,
		ui.custom_css.contents,
	));
}

unittest
{
	import cydo.foundation.json : JSONPartial, jsonParse;
	import core.time : msecs;
	import std.algorithm : canFind;

	struct UsageProbe
	{
		string coloring;
		bool remaining;
	}
	struct SidebarProbe
	{
		string order;
		string sort;
	}
	struct UiProbe
	{
		UsageProbe usage;
		SidebarProbe sidebar;
		ServerHistoryUi history;
		ServerPerformanceUi performance;
		ServerConfigEditorUi config_editor;
	}
	@JSONPartial struct StatusProbe
	{
		string protocol_fingerprint;
		UiProbe ui;
		HeicConversionStatus heic_conversion;
		string custom_css;
	}

	import std.file : write;
	import cydo.foundation.testing : TestDir;

	auto scratch = TestDir("ws");
	auto dist = scratch.path ~ "/";
	CydoConfig config;
	auto status = buildServerStatus(false, dist, scratch.path, config,
		HeicConversionStatus(false, "not configured")).jsonParse!StatusProbe;
	assert(status.protocol_fingerprint == serverProtocolFingerprint());
	assert(status.ui.usage == UsageProbe("pace", false));
	assert(status.ui.history.initial_events == 1000);
	assert(status.ui.performance.rendered_tasks.target == 4);
	assert(status.ui.performance.rendered_tasks.unrender_after_ms == 300_000);
	assert(status.ui.performance.rendered_tasks.idle_delay_ms == 2_000);
	assert(status.ui.sidebar == SidebarProbe("oldest_first", "creation"));
	assert(status.heic_conversion == HeicConversionStatus(false, "not configured"));
	assert(status.custom_css is null);

	write(dist ~ "index.html", `<script src="/_/assets/index-fixture.js"></script>`);
	auto ui = &config.ui;
	auto renderedTasks = &ui.performance.rendered_tasks;
	renderedTasks.target = 1;
	renderedTasks.unrender_after = typeof(renderedTasks.unrender_after)(125.msecs);
	renderedTasks.idle_delay = typeof(renderedTasks.idle_delay)(75.msecs);
	ui.custom_css.path = "/private/custom.css";
	ui.custom_css.contents = "body { color: red; }";
	auto wireStatus = buildServerStatus(false, dist, scratch.path, config,
		HeicConversionStatus(true));
	status = wireStatus.jsonParse!StatusProbe;
	assert(!wireStatus.canFind(ui.custom_css.path), wireStatus);
	assert(status.heic_conversion == HeicConversionStatus(true));
	assert(status.custom_css == ui.custom_css.contents);
	assert(status.ui.performance.rendered_tasks.target == 1);
	assert(status.ui.performance.rendered_tasks.unrender_after_ms == 125);
	assert(status.ui.performance.rendered_tasks.idle_delay_ms == 75);
	assert(readBuildId(dist) == "fixture");
}

@("Server status describes the config workspace only while enabled")
unittest
{
	import cydo.foundation.testing : TestDir;
	import cydo.runtime.config : WorkspaceConfig;
	import std.json : parseJSON;

	auto scratch = TestDir("config-editor-status");
	auto configDir = scratch.sub("config");
	auto projectPath = scratch.sub("canonical-config");
	auto dist = scratch.path ~ "/";
	CydoConfig config;

	auto disabled = parseJSON(buildServerStatus(false, dist, configDir, config,
		HeicConversionStatus.init))["ui"]["config_editor"];
	assert(!disabled["enabled"].boolean);
	assert(disabled["config_path"].str == configPath(configDir));
	assert(disabled["workspace"].str == "");
	assert(disabled["project_path"].str == "");
	assert(disabled["files"].array.length == 0);

	config.ui.config_editor = true;
	config.workspaces = [WorkspaceConfig(name: "cydo-config", root: projectPath)];
	auto enabled = parseJSON(buildServerStatus(false, dist, configDir, config,
		HeicConversionStatus.init))["ui"]["config_editor"];
	assert(enabled["enabled"].boolean);
	assert(enabled["config_path"].str == configPath(configDir));
	assert(enabled["workspace"].str == "cydo-config");
	assert(enabled["project_path"].str == projectPath);
	assert(enabled["files"].array.length == 2);
	assert(enabled["files"][0].str == "config.yaml");
	assert(enabled["files"][1].str == "task-types.yaml");
}

string buildNoticesList(Notice[string] activeNotices)
{
	return toJson(NoticesListMessage("notices_list", activeNotices));
}

@("Pool-only policy snapshots distinguish new choices from retained members")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : AgentConfig, AgentPoolConfig, PoolSpec;
	import std.json : parseJSON;

	CydoConfig config;
	config.agents["member"] = AgentConfig.init;
	config.agents.pools["pool"] = AgentPoolConfig(pool: PoolSpec(members: ["member"]));
	auto taskType = TaskTypeDef(name: "worker",
		allowed_agents: SetInfo!(string[])(["pool"], true));
	string[] agentErrors;
	auto snapshot = parseJSON(buildTaskTypesList([taskType], [], "", "", config, agentErrors));
	assert(agentErrors.length == 0);
	auto worker = snapshot["type_info"].array[0];
	assert(worker["allowed_agents"].array[0].str == "pool");
	assert(worker["allowed_agents"].array.length == 1);
	assert(worker["retained_agents"].array[0].str == "member");
	assert(worker["retained_agents"].array.length == 1);
}

private EntryPointEntry[] buildEntryPointEntries(
	const(TaskTypeDef)[] types,
	const(UserEntryPointDef)[] entryPoints,
	string workspace,
	const ref CydoConfig config,
	TaskSettingsDefaultsScope settingsDefaults,
	out TypeInfoEntry[] typeInfo,
	out string[] agentErrors,
)
{
	TaskAgentPolicy[string] policies;
	foreach (ref def; types)
	{
		auto policy = resolveTaskAgentPolicy(config, &def, workspace);
		policies[def.name] = policy;
		string[] retained;
		foreach (agent; config.agents.byKey)
			if (!policy.allows(agent) && policy.allows(agent, TaskAgentCheck.keep))
				retained ~= agent;
		retained.sort();
		typeInfo ~= TypeInfoEntry(def.name, def.icon, policy.allowed, retained);
	}
	EntryPointEntry[] entries;
	foreach (ref ep; entryPoints)
	{
		if (ep.system || !entryPointAllowed(config, ep, workspace))
			continue;
		auto typeDef = types.byName(ep.resolvedType);
		EntryPointEntry entry;
		entry.name = ep.name;
		entry.task_type = ep.resolvedType;
		entry.description = ep.description;
		if (typeDef !is null)
		{
			auto interactive = types.isInteractive(entryPoints, typeDef.name);
			auto policy = policies[typeDef.name];
			entry.allowed_agents = policy.allowed;
			try
				entry.default_agent = policy.entryDefault(config, ep.name);
			catch (Exception e)
			{
				entry.agent_error = e.msg;
				agentErrors ~= e.msg;
			}
			foreach (agent; config.agents.keys)
			{
				try
				{
					auto modelClass = resolveModelClass(typeDef.model_class, workspace, agent);
					entry.model_classes[agent] = modelClass is null ? "" : modelClass;
					if (settingsDefaults !is null)
						entry.settings_defaults[agent] = settingsDefaults(*typeDef, ep.prompt_template,
							interactive, workspace, agent, modelClass);
				}
				catch (Exception e)
				{
					if (settingsDefaults is null)
						throw e;
					entry.settings_defaults[agent] = TaskSettingsDefaults(error: e.msg);
				}
			}
			entry.model_class = entry.model_classes.get(entry.default_agent, "");
			entry.read_only = typeDef.read_only;
			entry.icon = typeDef.icon;
		}
		entries ~= entry;
	}
	return entries;
}

unittest
{
	import std.algorithm : canFind;

	TaskTypeDef type;
	type.name = "conversation";
	type.model_class = "{{ 'best' if agent == 'claude-personal' else 'large' }}";
	UserEntryPointDef entryPoint;
	entryPoint.name = "agentic";
	entryPoint.task_type = type.name;
	entryPoint.description = "Agentic";

	import cydo.runtime.config : AgentConfig;
	CydoConfig config;
	config.agents = ["claude-personal": AgentConfig.init, "codex": AgentConfig.init];
	config.default_agent = "claude-personal";
	string[] errors;
	auto personal = buildTaskTypesList([type], [entryPoint], "agentic", "home", config, errors);
	assert(errors.length == 0);
	assert(personal.canFind(`"model_class":"best"`), personal);
	assert(personal.canFind(`"model_classes":{"claude-personal":"best","codex":"large"}`)
		|| personal.canFind(`"model_classes":{"codex":"large","claude-personal":"best"}`),
		personal);
	config.default_agent = "codex";
	auto codex = buildTaskTypesList([type], [entryPoint], "agentic", "work", config, errors);
	assert(codex.canFind(`"model_class":"large"`), codex);
}

unittest // A queued archive exposes its requested state in the task list.
{
	auto task = TaskData(1, "ws", "/repo");
	task.archived = false;
	task.archiving = true;
	task.archivingTo = true;

	auto entry = buildCatalogRow(task, 0, false, task.projectPath, false);
	assert(entry.archived && entry.archiving);
}

@("Catalog packets retain populated outbox fields and the shared image sequence")
unittest
{
	import cydo.protocol : OutboxEntry, OutboxItemState;

	TaskCatalogRow row;
	row.tid = 7;
	row.status = TaskStatus.sleeping;
	row.draft = "Next prompt";
	row.draft_rev = 4;
	row.outbox = [OutboxEntry("sealed-1", "Queued", [], OutboxItemState.queued)];

	auto packet = buildTasksList([row], true, 5);
	assert(packet ==
		`{"type":"tasks_list","complete":true,"draft_images_seq":5,"tasks":[`
		~ `{"tid":7,"status":"sleeping","child_count":0,"draft":"Next prompt","draft_rev":4,`
		~ `"outbox":[{"id":"sealed-1","text":"Queued","images":[],"state":"queued"}]}],"catalog_rev":0}`, packet);
}

unittest
{
	import std.algorithm : canFind;
	import std.exception : assertThrown;

	TaskCatalogRow entry(int tid, int parentTid = 0, bool alive = false,
		bool archived = false, TaskStatus status = TaskStatus.completed, size_t childCount = 0)
	{
		TaskCatalogRow result;
		result.tid = tid;
		result.parent_tid = parentTid;
		result.alive = alive;
		result.archived = archived;
		result.status = status;
		result.childCount = childCount;
		return result;
	}

	auto exact = buildTasksList([entry(1, 0, false, false, TaskStatus.completed, 2)], true, 0);
	assert(exact == `{"type":"tasks_list","complete":true,"draft_images_seq":0,"tasks":[{"tid":1,"status":"completed","child_count":2}],"catalog_rev":0}`,
		exact);
	assert(!exact.canFind(`"stage"`), exact);
	assert(buildTasksList([], false, 0).canFind(`"complete":false`));

	auto entries = [
		entry(21, 20, false, false, TaskStatus.completed, 0),
		entry(4, 1, false, true, TaskStatus.completed, 0),
		entry(13, 999, false, false, TaskStatus.completed, 0),
		entry(3, 2, false, false, TaskStatus.completed, 0),
		entry(20, 0, false, true, TaskStatus.completed, 1),
		entry(12, 0, false, false, TaskStatus.importable, 0),
		entry(11, 10, false, false, TaskStatus.completed, 0),
		entry(10, 0, false, false, TaskStatus.completed, 1),
		entry(2, 1, false, false, TaskStatus.completed, 1),
		entry(1, 0, true, false, TaskStatus.completed, 2),
	];
	TaskListPlacement[] placements;
	foreach (ref row; entries)
		placements ~= TaskListPlacement(row.tid, row.parent_tid, row.archived, row.status, row.alive, row.resource_kind != TaskResourceKind.init);
	auto buckets = planTaskListPackets(placements);
	assert(buckets[0] == [1, 10]);
	assert(buckets[1] == [2, 3]);
	assert(buckets[2] == [11, 12, 13]);
	assert(buckets[3] == [4, 20, 21]);
	assert(planTaskListPackets(placements, 999) == buckets);
	assert(planTaskListPackets(placements, 21)[0] == [1, 10, 20, 21]);

	auto reordered = [
		placements[9], placements[8], placements[7], placements[6], placements[5],
		placements[4], placements[3], placements[2], placements[1], placements[0],
	];
	auto reorderedBuckets = planTaskListPackets(reordered);
	foreach (index; 0 .. buckets.length)
		assert(reorderedBuckets[index] == buckets[index]);

	auto emptyBuckets = planTaskListPackets([]);
	assert(emptyBuckets.length == 4);
	foreach (index, bucket; emptyBuckets)
	{
		assert(bucket.length == 0);
		auto complete = index + 1 == emptyBuckets.length;
		assert(buildTasksList([], complete, 0).canFind(complete ? `"complete":true` : `"complete":false`));
	}

	assertThrown!Exception(planTaskListPackets([TaskListPlacement(0)]));
	assertThrown!Exception(planTaskListPackets([TaskListPlacement(1), TaskListPlacement(1)]));
	assertThrown!Exception(planTaskListPackets([TaskListPlacement(1, 1)]));
	assertThrown!Exception(planTaskListPackets([TaskListPlacement(1, 2), TaskListPlacement(2, 1)]));
}

@("A sleeping task exposes its condition wait and cannot be resumed")
unittest
{
	import cydo.domain.tasks.model : ConditionWaitSpec, ConditionWaitState;

	auto task = TaskData(1, "local", "/project");
	task.status = TaskStatus.sleeping;
	task.agentSessionId = "saved-session";
	task.conditionWait = Nullable!ConditionWaitState(ConditionWaitState(ConditionWaitSpec("marker", "test -e marker", 60), 1000));
	assert(!buildCatalogRow(task, 0, false, task.projectPath, false).resumable);
	auto entry = buildTaskDetails(task, Nullable!(string[]).init, ImportUnavailableReason.none);
	assert(entry.condition_wait.get.description == "marker");
	assert(entry.condition_wait.get.interval_seconds == 60);
}

@("Task snapshots publish a hydrated failure reason")
unittest
{
	import cydo.domain.storage.persistence : Persistence;
	import cydo.domain.tasks.model : loadedTask;
	import std.json : parseJSON;

	foreach (status; ["failed", "completed", "pending"])
	{
		auto reason = status == "failed" ? "Agent exited" : null;
		auto row = Persistence.TaskRow(tid: 1, workspace: "local", status: status,
			overrides: "{}", firstSubmissionAccepted: true, failureText: reason is null ? "" : reason);
		auto task = loadedTask(row, null);
		auto entry = buildCatalogRow(task, 0, false, task.projectPath, false);
		assert(task.failureText == reason && entry.error == reason);
		if (reason is null)
			assert("error" !in parseJSON(toJson(entry)));
	}
}
