module cydo.web.snapshots;

import std.algorithm : find, sort;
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

import cydo.protocol : ConditionWaitView, TaskResourceKind, DraftImageList, EntryPointEntry, TaskSettingsDefaults, TypeInfoEntry, WorkspaceInfo, WorkspacesListMessage, AgentInfoEntry, AgentsListMessage, Notice, NoticesListMessage, ProjectTaskTypesListMessage, TaskListEntry, TaskTypesListMessage, TasksListMessage, ImportUnavailableReason, TaskInputState, TaskStatus;
import cydo.runtime.config : CydoConfig, configPath, configWorkspaceName;
import cydo.agent.session : InputState;
import cydo.agent.resolver : TaskAgentCheck, TaskAgentPolicy, resolveTaskAgentPolicy;
import cydo.protocol.fingerprint : serverProtocolFingerprint;
import cydo.protocol : HeicConversionStatus, ServerAgenticConfigUi, ServerSidebarUi, ServerHistoryUi, ServerPerformanceUi, ServerRenderedTasksUi, ServerStatusMessage, ServerUi, ServerUsageUi, TaskCapabilities, serverPathPrefix;

TaskListEntry buildTaskEntry(ref TaskData td, size_t childCount, bool alive,
	bool canKill, string effectiveCwd, Agent agent, string usageAgent, bool nonOfferBrowseOnly, long draftImagesSeq, TaskCapabilities capabilities, string imageInputUnavailable,
	string killScope = null, Nullable!(string[]) importWorkspaces = Nullable!(string[]).init,
	ImportUnavailableReason importUnavailableReason = ImportUnavailableReason.none, Agent runtimeAgent = null, string usageModel = null, string pauseUnavailable = null,
	Nullable!InputState sessionInput = Nullable!InputState.init, bool sessionEnding = false)
{
	assert(importWorkspaces.isNull == (td.status != "importable"));
	const browseOnly = importWorkspaces.isNull ? nonOfferBrowseOnly : importWorkspaces.get.length == 0;
	auto driver = agent is null ? null : to!string(agent.driver);
	auto runningResource = td.resource.isVirtual && td.isRunning(alive);
	const inputState = sessionInput.isNull ? TaskInputState.stopped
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
	return TaskListEntry(td.tid, td.agentSessionId.length ? td.agentSessionId : "", alive, inputState,
		td.agentSessionId.length > 0 && !alive && td.status != "importable" && td.status != TaskStatus.sleeping,
		browseOnly, td.agentBound, td.firstSubmissionAccepted,
		td.processing || runningResource, td.ending, td.turns.endRequested, canKill, Nullable!string(killScope), td.paused, Nullable!string(pauseUnavailable), Nullable!string(imageInputUnavailable), td.needsAttention, td.hasPendingQuestion, td.notificationBody,
		td.title, td.workspace, td.projectPath, effectiveCwd, td.parentTid, childCount, td.relationType,
		td.creatorTid, runningResource ? TaskStatus.active : td.status,
		td.taskType, td.entryPoint, td.agentName, Nullable!string(driver), Nullable!string(runtimeAgent is null ? null : to!string(runtimeAgent.driver)), Nullable!string(usageAgent), usageModel,
		td.archiving ? td.archivingTo : td.archived, td.archiving, td.draft, td.draftRev, td.outboxEntries(), DraftImageList(td.draftImages.dup, draftImagesSeq), td.failureText,
		stdTimeToUnixMillis(td.createdAt), stdTimeToUnixMillis(td.lastActive), td.overrides,
		importWorkspaces, importUnavailableReason, capabilities, td.resource.kind, Nullable!string(td.resource.id), td.resourceMissing, Nullable!string(td.resourceToolUseId), conditionWait);
}

@("Task snapshots preserve pause state and the live pause refusal reason")
unittest
{
	import std.json : JSONType, parseJSON;

	auto task = TaskData(1, "local", "/workspace/project");
	task.paused = true;
	auto dormant = buildTaskEntry(task, 0, false, false, task.projectPath, null, null, false, 0, TaskCapabilities.init, null);
	assert(dormant.paused && parseJSON(toJson(dormant))["pause_unavailable"].type == JSONType.null_);

	task.paused = false;
	enum reason = "Task is starting";
	auto starting = buildTaskEntry(task, 0, true, false, task.projectPath, null, null, false, 0, TaskCapabilities.init, null,
		pauseUnavailable: reason);
	assert(!starting.paused && parseJSON(toJson(starting))["pause_unavailable"].str == reason);
}

unittest
{
	import std.json : parseJSON;

	auto task = TaskData(1, "local", "/workspace/project");
	auto draft = buildTaskEntry(task, 0, false, false, task.projectPath, null, null, false, 0, TaskCapabilities.init, null);
	assert(!draft.agent_bound && !draft.first_submission_accepted);
	assert(draft.input_state == "stopped");
	assert(parseJSON(toJson(draft))["agent_session_id"].str == "");

	auto updatedLaunch = task.copyLaunch();
	updatedLaunch.nativeHistoryProfile.root = "/task-profile";
	task.installLaunch(updatedLaunch);
	auto launching = buildTaskEntry(task, 0, true, false, task.projectPath, null, null, false, 0, TaskCapabilities.init, null, sessionInput: Nullable!InputState(InputState.starting));
	assert(launching.agent_bound && !launching.resumable);
	assert(launching.input_state == "starting");
	auto failedLaunch = buildTaskEntry(task, 0, true, false, task.projectPath, null, null, false, 0, TaskCapabilities.init, null,
		sessionInput: Nullable!InputState(InputState.starting), sessionEnding: true);
	assert(failedLaunch.input_state == "busy");
	auto stoppedWithProfile = buildTaskEntry(task, 0, false, false, task.projectPath, null, null, false, 0, TaskCapabilities.init, null);
	assert(stoppedWithProfile.agent_bound && !stoppedWithProfile.resumable);

	updatedLaunch.nativeHistoryProfile.root = null;
	task.installLaunch(updatedLaunch);
	task.agentSessionId = "native-session";
	task.firstSubmissionAccepted = true;
	auto running = buildTaskEntry(task, 0, true, false, task.projectPath, null, null, false, 0, TaskCapabilities.init, null, sessionInput: Nullable!InputState(InputState.ready));
	assert(running.agent_bound && !running.resumable && running.first_submission_accepted);
	assert(running.input_state == "ready");
	assert(running.agent_session_id == task.agentSessionId);
	auto busy = buildTaskEntry(task, 0, true, false, task.projectPath, null, null, false, 0, TaskCapabilities.init, null,
		sessionInput: Nullable!InputState(InputState.busy));
	assert(busy.input_state == "busy");
	auto ending = buildTaskEntry(task, 0, true, false, task.projectPath, null, null, false, 0, TaskCapabilities.init, null,
		sessionInput: Nullable!InputState(InputState.ready), sessionEnding: true);
	assert(ending.input_state == "busy");
	auto stopped = buildTaskEntry(task, 0, false, false, task.projectPath, null, null, false, 0, TaskCapabilities.init, null);
	assert(stopped.agent_bound && stopped.resumable);
	assert(stopped.agent_session_id == task.agentSessionId);
}

unittest
{
	import std.json : parseJSON;

	auto task = TaskData(1, "local", "/workspace/project");
	auto entry = buildTaskEntry(task, 0, true, false, task.projectPath, null, "/work", false, 0, TaskCapabilities.init, null, usageModel: "opus");
	assert(parseJSON(toJson(entry))["usage_model"].str == "opus");
}

string buildTasksList(TaskListEntry[] entries, bool complete)
{
	return toJson(TasksListMessage("tasks_list", complete, entries));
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

	bool[int] focusClosure;
	if (focusTid in indexByTid)
	{
		for (auto tid = focusTid; tid in indexByTid; tid = entries[indexByTid[tid]].parent_tid)
			focusClosure[tid] = true;
		if (auto children = focusTid in childrenByParent)
			foreach (tid; *children)
				focusClosure[tid] = true;
	}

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
	auto agenticConfig = ServerAgenticConfigUi(config_path: configPath(configDir), workspace: "", project_path: "");
	if (ui.agentic_config)
	{
		auto workspace = config.workspaces.find!(candidate => candidate.name == configWorkspaceName);
		agenticConfig = ServerAgenticConfigUi(true, agenticConfig.config_path,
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
			agenticConfig),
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
		ServerAgenticConfigUi agentic_config;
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

	auto scratch = TestDir("agentic-config-status");
	auto configDir = scratch.sub("config");
	auto projectPath = scratch.sub("canonical-config");
	auto dist = scratch.path ~ "/";
	CydoConfig config;

	auto disabled = parseJSON(buildServerStatus(false, dist, configDir, config,
		HeicConversionStatus.init))["ui"]["agentic_config"];
	assert(!disabled["enabled"].boolean);
	assert(disabled["config_path"].str == configPath(configDir));
	assert(disabled["workspace"].str == "");
	assert(disabled["project_path"].str == "");
	assert(disabled["files"].array.length == 0);

	config.ui.agentic_config = true;
	config.workspaces = [WorkspaceConfig(name: "cydo-config", root: projectPath)];
	auto enabled = parseJSON(buildServerStatus(false, dist, configDir, config,
		HeicConversionStatus.init))["ui"]["agentic_config"];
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
		if (ep.system || !ep.allowsWorkspace(workspace))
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

	auto entry = buildTaskEntry(task, 0, false, false, task.projectPath, null, null, false, 0, TaskCapabilities.init, null);
	assert(entry.archived && entry.archiving);
}

@("Task list packets retain populated catalog fields")
unittest
{
	import cydo.protocol : ConditionWaitView, OutboxEntry, OutboxItemState;

	TaskListEntry entry;
	entry.tid = 7;
	entry.canKill = true;
	entry.creator_tid = 3;
	entry.status = TaskStatus.sleeping;
	entry.title = "Wait for build";
	entry.workspace = "work";
	entry.project_path = "/repo";
	entry.parent_tid = 3;
	entry.driver = Nullable!string("codex");
	entry.first_submission_accepted = true;
	entry.draft = "Next prompt";
	entry.draft_rev = 4;
	entry.outbox = [OutboxEntry("sealed-1", "Queued", [], OutboxItemState.queued)];
	entry.draft_images = DraftImageList([], 5);
	entry.condition_wait = Nullable!ConditionWaitView(ConditionWaitView(
		"Build ready", "test -f build.done", 10, 1000));

	TaskListEntry live;
	live.tid = 8;
	live.alive = true;
	live.input_state = TaskInputState.ready;
	live.status = TaskStatus.active;

	auto packet = buildTasksList([entry, live], true);
	assert(packet ==
		`{"type":"tasks_list","complete":true,"tasks":[`
		~ `{"tid":7,"agent_session_id":"","agent_bound":false,"first_submission_accepted":true,"canKill":true,"killScope":null,`
		~ `"paused":false,"pause_unavailable":null,"image_input_unavailable":null,"notificationBody":null,"title":"Wait for build",`
		~ `"workspace":"work","project_path":"/repo","parent_tid":3,"child_count":0,"creator_tid":3,`
		~ `"status":"sleeping","entry_point":null,"agent_name":null,"driver":"codex","runtime_driver":null,`
		~ `"usage_agent":null,"draft":"Next prompt","draft_rev":4,`
		~ `"outbox":[{"id":"sealed-1","text":"Queued","images":[],"state":"queued"}],`
		~ `"draft_images":{"images":[],"seq":5},"error":null,"created_at":0,"overrides":{},`
		~ `"capabilities":{"send":false,"interrupt":false,"stop":false,"resume":false,"fork":false,`
		~ `"undo":false,"edit_message":false,"edit_raw_event":false,"unsend":false,"send_now":false,"draft":false,`
		~ `"configure":false,"respond":false,"approve_retry":false,"manage":false,"promote":false,`
		~ `"ask_target":false,"file_revert":false,"background_tool_call":false,"mcp_status":false,"mcp_reconnect":false,"mcp_toggle":false},`
		~ `"resource_id":null,"resource_missing":false,"tool_use_id":null,`
		~ `"condition_wait":{"description":"Build ready","command":"test -f build.done","interval_seconds":10,`
		~ `"started_at":1000,"checking":false,"check_count":0,"consecutive_errors":0}},`
		~ `{"tid":8,"agent_session_id":"","alive":true,"input_state":"ready","agent_bound":false,"canKill":false,"killScope":null,`
		~ `"paused":false,"pause_unavailable":null,"image_input_unavailable":null,"notificationBody":null,"child_count":0,"creator_tid":0,`
		~ `"status":"active","entry_point":null,"agent_name":null,"driver":null,"runtime_driver":null,`
		~ `"usage_agent":null,"draft_images":{"images":[],"seq":0},"error":null,"created_at":0,"overrides":{},`
		~ `"capabilities":{"send":false,"interrupt":false,"stop":false,"resume":false,"fork":false,`
		~ `"undo":false,"edit_message":false,"edit_raw_event":false,"unsend":false,"send_now":false,"draft":false,`
		~ `"configure":false,"respond":false,"approve_retry":false,"manage":false,"promote":false,`
		~ `"ask_target":false,"file_revert":false,"background_tool_call":false,"mcp_status":false,"mcp_reconnect":false,"mcp_toggle":false},`
		~ `"resource_id":null,"resource_missing":false,"tool_use_id":null}]}`, packet);
}

unittest
{
	import std.algorithm : canFind;
	import std.exception : assertThrown;

	TaskListEntry entry(int tid, int parentTid = 0, bool alive = false,
		bool archived = false, TaskStatus status = TaskStatus.completed, size_t childCount = 0)
	{
		TaskListEntry result;
		result.tid = tid;
		result.parent_tid = parentTid;
		result.alive = alive;
		result.input_state = alive ? TaskInputState.ready : TaskInputState.stopped;
		result.archived = archived;
		result.status = status;
		result.childCount = childCount;
		return result;
	}

	auto exact = buildTasksList([entry(1, 0, false, false, TaskStatus.completed, 2)], true);
	assert(exact == `{"type":"tasks_list","complete":true,"tasks":[{"tid":1,"agent_session_id":"","agent_bound":false,"canKill":false,"killScope":null,"paused":false,"pause_unavailable":null,"image_input_unavailable":null,"notificationBody":null,"child_count":2,"creator_tid":0,"status":"completed","entry_point":null,"agent_name":null,"driver":null,"runtime_driver":null,"usage_agent":null,"draft_images":{"images":[],"seq":0},"error":null,"created_at":0,"overrides":{},"capabilities":{"send":false,"interrupt":false,"stop":false,"resume":false,"fork":false,"undo":false,"edit_message":false,"edit_raw_event":false,"unsend":false,"send_now":false,"draft":false,"configure":false,"respond":false,"approve_retry":false,"manage":false,"promote":false,"ask_target":false,"file_revert":false,"background_tool_call":false,"mcp_status":false,"mcp_reconnect":false,"mcp_toggle":false},"resource_id":null,"resource_missing":false,"tool_use_id":null}]}`,
		exact);
	assert(!exact.canFind(`"stage"`), exact);
	assert(buildTasksList([], false).canFind(`"complete":false`));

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
		assert(buildTasksList([], complete).canFind(complete ? `"complete":true` : `"complete":false`));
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
	auto entry = buildTaskEntry(task, 0, false, false, task.projectPath, null, null, false,
		0, TaskCapabilities.init, null);
	assert(!entry.resumable);
	assert(entry.condition_wait.get.description == "marker");
	assert(entry.condition_wait.get.interval_seconds == 60);
}

@("Task snapshots publish a hydrated failure reason")
unittest
{
	import cydo.domain.storage.persistence : Persistence;
	import cydo.domain.tasks.model : loadedTask;
	import std.json : JSONType, parseJSON;

	foreach (status; ["failed", "completed", "pending"])
	{
		auto reason = status == "failed" ? "Agent exited" : null;
		auto row = Persistence.TaskRow(tid: 1, workspace: "local", status: status,
			overrides: "{}", firstSubmissionAccepted: true, failureText: reason is null ? "" : reason);
		auto task = loadedTask(row, null);
		auto entry = buildTaskEntry(task, 0, false, false, task.projectPath, null, null,
			false, 0, TaskCapabilities.init, null);
		assert(task.failureText == reason && entry.error == reason);
		if (reason is null)
			assert(parseJSON(toJson(entry))["error"].type == JSONType.null_);
	}
}
