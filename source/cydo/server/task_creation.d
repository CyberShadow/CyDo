module cydo.server.task_creation;

import cydo.workflow.workspace.project_repos : ProjectRepoResolution;

import std.exception : enforce;
import std.format : format;
import std.string : representation;

import cydo.foundation.client : Client;
import ae.sys.data : Data;
import cydo.foundation.json : isOwnedJson, jsonParse, toJson;
import ae.utils.promise : Promise, reject, resolve;

import cydo.agent.resolver : entryPointAllowed, isSelectableAgentName, resolveTaskAgentPolicy;
import cydo.agent.session : SubmissionOutcome;
import cydo.domain.storage.persistence : Persistence;
import cydo.domain.task_types.definition : SingletonDef, TaskTypeDef, UserEntryPointDef, byName;
import cydo.domain.tasks.audience : singletonOf;
import cydo.domain.tasks.model : TaskData, TaskTable;
import cydo.foundation.platform.path : canonicalProjectPath;
import cydo.protocol : ContentBlock, ErrorMessage, TaskCreatedMessage, TaskWriteResultMessage,
	TaskOverrides, TaskStatus, WsMessage, WsRequestType;
import cydo.runtime.config : CydoConfig;
import cydo.server.runtime_state : RuntimeState;
import cydo.server.task_list : TaskList;
import cydo.server.task_prompts : TaskPrompts;
import cydo.server.task_settings : TaskSettings, validateUserTitle;
import cydo.workflow.tools.backend : UserTaskSpec;
import cydo.workflow.workspace.task_path_resolver : TaskPathResolver;

package(cydo):

struct TaskCreationHost
{
	Promise!void delegate(const(string)[] paths) admitProjects;
	void delegate(Exception e) failFast;
	RuntimeState runtimeState;
	TaskList taskList;
	TaskSettings taskSettings;
	TaskPrompts taskPrompts;
	Persistence* delegate() persistence;
	TaskData* delegate(int tid) getTask;
	void delegate(scope void delegate(ref TaskData td)) forEachTask;
	int delegate(string workspace, string projectPath, string agentName, string entryPoint,
		string draft, string draftSite, bool catalogPending) createTask;
	const(TaskTypeDef)[] delegate(string projectPath) taskTypesForProject;
	const(UserEntryPointDef)[] delegate(string projectPath) entryPointsForProject;
	const(SingletonDef)[] delegate(string projectPath) singletonsForProject;
	string delegate(string projectPath) taskTypeLoadRefusal;
	void delegate(Client ws, Data payload) sendTo;
	void delegate(Client ws, int fromTid, int toTid) unicastFocusHint;
	Promise!SubmissionOutcome delegate(int tid, ContentBlock[] blocks) submitInitialMessage;
}

final class TaskCreation
{
	private TaskCreationHost host;
	private Promise!int[int] singletonStarts;

	this(TaskCreationHost host)
	{
		this.host = host;
	}

	private ref const(CydoConfig) config() => host.runtimeState.config;

	// Correlated browser creates use the task-write result for refusals.
	private void rejectBrowserTaskCreation(Client ws, string correlationId, string reason, string errorField = null)
	{
		if (correlationId.length == 0)
			host.sendTo(ws, Data(toJson(ErrorMessage("error", reason)).representation));
		else
			host.sendTo(ws, Data(toJson(TaskWriteResultMessage(tid: -1, correlation_id: correlationId,
				error: reason, error_field: errorField)).representation));
	}

	private struct BrowserTaskRequest
	{
		string workspace, entry_point, correlation_id, title, agent_name;
		TaskOverrides overrides;
		string draft;
		bool draftProvided;
	}
	static assert(isOwnedJson!BrowserTaskRequest);

	void createTask(Client ws, WsMessage json)
	{
		enforce(json.entry_point.length, "Top-level task creation requires an entry point");
		auto draftProvided = json.draft.json !is null;
		auto draft = draftProvided ? jsonParse!string(json.draft.json) : "";
		string projectPath;
		if (json.project_path.length > 0)
		{
			try
				projectPath = canonicalProjectPath(json.project_path);
			catch (Exception)
			{
				auto reason = "Project path must be an existing directory";
				rejectBrowserTaskCreation(ws, json.correlation_id, reason);
				return;
			}
		}
		auto request = BrowserTaskRequest(json.workspace, json.entry_point, json.correlation_id,
			json.title, json.agent_name, json.overrides, draft, draftProvided);
		host.admitProjects([projectPath]).then({
			if (auto refusal = taskCreationRefusal(config, request.workspace, projectPath))
			{
				rejectBrowserTaskCreation(ws, request.correlation_id, refusal);
				return;
			}

			auto ep = validateBrowserEntryPoint(ws, request.workspace, projectPath, request.entry_point, request.correlation_id);
			if (ep is null)
				return;

			createBrowserTask(ws, request, projectPath, ep);
		}, (Exception e) => rejectBrowserTaskCreation(ws, request.correlation_id, e.msg))
			.except(host.failFast).ignoreResult();
	}

	private const(UserEntryPointDef)* validateBrowserEntryPoint(Client ws,
		string workspace, string projectPath, string entryPoint, string correlationId)
	{
		if (auto refusal = host.taskTypeLoadRefusal(projectPath))
		{
			rejectBrowserTaskCreation(ws, correlationId, refusal);
			return null;
		}
		auto ep = host.entryPointsForProject(projectPath).byName(entryPoint);
		if (ep !is null && !ep.system && entryPointAllowed(config, *ep, workspace))
			return ep;

		auto reason = "Unknown entry point: " ~ entryPoint;
		rejectBrowserTaskCreation(ws, correlationId, reason);
		return null;
	}

	private void createBrowserTask(Client ws, BrowserTaskRequest request, string projectPath,
		const UserEntryPointDef* ep)
	{
		string agentName;
		string title;
		auto error = validateUserTitle(request.title, true, title);
		string errorField = error.length ? "title" : null;
		if (error.length == 0)
		{
			try
			{
				host.taskSettings.validateSettingsWorkspace(request.workspace);
				errorField = "agent";
				auto type = host.taskTypesForProject(projectPath).byName(ep.resolvedType);
				assert(type !is null);
				auto policy = resolveTaskAgentPolicy(config, type, request.workspace);
				if (request.agent_name !is null)
				{
					agentName = request.agent_name;
					enforce(isSelectableAgentName(config, agentName), "Unknown configured agent: " ~ agentName);
					policy.requireAllowed(agentName);
				}
				else
					agentName = policy.entryDefault(config, ep.name);
				errorField = null;
				if (request.overrides != TaskOverrides.init)
				{
					enum validationOnlyTid = 1;
					auto proposed = TaskData(validationOnlyTid, request.workspace, projectPath);
					proposed.agentName = agentName;
					proposed.entryPoint = ep.name;
					proposed.taskType = ep.resolvedType;
					error = host.taskSettings.validateOverridesForTask(&proposed, request.overrides,
						null, &errorField, renderFirstPrompt: !request.draftProvided);
				}
			}
			catch (Exception e)
				error = e.msg;
		}
		if (error.length > 0)
		{
			rejectBrowserTaskCreation(ws, request.correlation_id, error, errorField);
			return;
		}

		auto tid = createEntryPointTask(request.workspace, projectPath, agentName, ep, request.draft, "create-seed");
		auto td = host.getTask(tid);
		td.title = title;
		td.overrides = request.overrides;
		if (title.length > 0)
			host.persistence().setTitle(tid, title);
		if (request.overrides != TaskOverrides.init)
			host.persistence().setOverrides(tid, toJson(request.overrides));
		// Send task_created only to the requesting client (unicast) so that
		// parallel test workers don't steal each other's task IDs.
		host.sendTo(ws, Data(host.taskList.encodeTaskCreated(TaskCreatedMessage("task_created", tid,
			request.workspace, projectPath, 0, "", request.correlation_id, td.agentName)).representation));
		host.unicastFocusHint(ws, 0, tid);
		td.catalogPending = false;
	}

	/// Create a top-level task at an entry point. It has no session until it
	/// is sent its first message.
	int createEntryPointTask(string workspace, string projectPath, string agentName,
		const UserEntryPointDef* ep, string draft = "", string draftSite = null)
	{
		auto tid = host.createTask(workspace, projectPath, agentName, ep.name, draft, draftSite, true);
		// Call getTaskTypesForProject() after getEntryPointsForProject() so the cache is populated.
		auto taskTypes = host.taskTypesForProject(projectPath);
		host.persistence().setEntryPoint(tid, ep.name);
		host.getTask(tid).taskType = ep.resolvedType;
		if (taskTypes.byName(ep.resolvedType) !is null)
			host.persistence().setTaskType(tid, ep.resolvedType);
		return tid;
	}

	int createUserTask(UserTaskSpec spec)
	{
		auto ep = host.entryPointsForProject(spec.projectPath).byName(spec.entryPoint);
		assert(ep !is null && !ep.system, "CreateTask target must be a user entry point");
		enforce(entryPointAllowed(config, *ep, spec.workspace),
			"Entry point '" ~ ep.name ~ "' is not available in workspace '" ~ spec.workspace ~ "'");

		auto type = host.taskTypesForProject(spec.projectPath).byName(ep.resolvedType);
		assert(type !is null);
		auto agent = resolveTaskAgentPolicy(config, type, spec.workspace).entryDefault(config, ep.name);
		auto tid = createEntryPointTask(spec.workspace, spec.projectPath, agent, ep, spec.draft, "create-task-seed");
		auto task = host.getTask(tid);
		task.title = spec.title;
		task.creatorTid = spec.creatorTid;
		host.persistence().setTitle(tid, spec.title);
		host.persistence().setCreatorTid(tid, spec.creatorTid);
		host.taskList.broadcastTaskCreated(TaskCreatedMessage("task_created", tid, spec.workspace,
			spec.projectPath, 0, ""));
		host.getTask(tid).catalogPending = false;
		return tid;
	}

	/// Find the newest available singleton in the caller's project and workspace.
	int findExistingSingleton(int callerTid, string name)
	{
		auto caller = host.getTask(callerTid);
		int found;
		host.forEachTask((ref TaskData td) {
			if (td.tid > found && td.parentTid <= 0 && td.entryPoint == name
				&& td.projectPath == caller.projectPath && td.workspace == caller.workspace
				&& !td.archived && !td.archiving && td.status != TaskStatus.importable)
				found = td.tid;
		});
		return found;
	}

	Promise!int singletonForTask(int callerTid, string name, Exception delegate() beforeWrite = null)
	{
		if (auto found = findExistingSingleton(callerTid, name))
			return startSingletonForRequest(found, name, host.taskPrompts.readPromptFile(
				"prompts/singleton_started_by_request.md", host.getTask(found).projectPath, null), beforeWrite);
		auto caller = host.getTask(callerTid);
		if (auto refusal = taskCreationRefusal(config, caller.workspace, caller.projectPath))
			return reject!int(new Exception(refusal));

		auto singleton = host.singletonsForProject(caller.projectPath).byName(name);
		assert(singleton !is null, "Request target must be an enabled singleton");
		auto ep = host.entryPointsForProject(caller.projectPath).byName(name);

		auto typeDef = host.taskTypesForProject(caller.projectPath)
			.byName(ep.resolvedType);
		if (typeDef is null)
			assert(false, "Singleton entry point '" ~ ep.name
				~ "' has unknown task type '" ~ ep.resolvedType ~ "'");
		auto workspace = caller.workspace;
		auto projectPath = caller.projectPath;
		// A singleton serves every task in its workspace, so it is nobody's
		// child: its `parent_agent_type` is the workspace's default agent.
		string agentName, prompt;
		try
		{
			agentName = resolveTaskAgentPolicy(config, typeDef, workspace).entryDefault(config, ep.name);
			prompt = host.taskPrompts.readPromptFile("prompts/singleton_started_by_request.md", projectPath, null);
		}
		catch (Exception e)
			return reject!int(e);
		if (beforeWrite !is null)
			if (auto refusal = beforeWrite())
				return reject!int(refusal);
		// `caller` dangles from here on: creating a task grows `tasks`.
		auto tid = createEntryPointTask(workspace, projectPath, agentName, ep);
		host.getTask(tid).title = singleton.title;
		host.persistence().setTitle(tid, host.getTask(tid).title);
		host.taskList.broadcastTaskCreated(TaskCreatedMessage("task_created", tid, workspace,
			projectPath, 0, ""));
		host.getTask(tid).catalogPending = false;
		return startSingletonForRequest(tid, name, prompt);
	}

	private Promise!int startSingletonForRequest(int tid, string name, lazy string prompt,
		Exception delegate() beforeWrite = null)
	{
		if (auto starting = tid in singletonStarts)
			return *starting;
		if (host.getTask(tid).firstSubmissionAccepted)
			return resolve(tid);

		Promise!SubmissionOutcome submission;
		try
		{
			auto blocks = [ContentBlock("text", prompt)];
			if (beforeWrite !is null)
				if (auto refusal = beforeWrite())
					return reject!int(refusal);
			submission = host.submitInitialMessage(tid, blocks);
		}
		catch (Exception e)
			return reject!int(e);
		auto start = submission.then((SubmissionOutcome outcome) {
			singletonStarts.remove(tid);
			if (auto failure = outcome.rejection)
				throw new Exception(format!"Could not start singleton %s (task %d): %s"(name, tid, failure.msg));
			return tid;
		}, delegate int(Exception e) {
			singletonStarts.remove(tid);
			throw e;
		});
		singletonStarts[tid] = start;
		return start;
	}

	bool isSingletonTask(const TaskData* td)
	{
		return singletonOf(*td, host.singletonsForProject(td.projectPath)) !is null;
	}
}

enum outsideWorkspaceReason =
	"Tasks cannot be started for projects outside their configured workspace. Add or update a workspace in config.yaml.";

string taskCreationRefusal(const ref CydoConfig config, string workspace, string projectPath)
{
	foreach (ref configured; config.workspaces)
		if (configured.name == workspace && workspace.length > 0)
			return projectPath.length == 0 || TaskPathResolver.pathIsUnderRoot(projectPath, configured.root)
				? null : outsideWorkspaceReason;
	return outsideWorkspaceReason;
}

string unresolvedProjectRefusal(const ref CydoConfig config, string projectPath)
{
	foreach (ref configured; config.workspaces)
		if (TaskPathResolver.pathIsUnderRoot(projectPath, configured.root))
			return null;
	return outsideWorkspaceReason;
}

unittest // Select the newest available singleton in the caller's project and workspace.
{
	TaskTable tasks;
	foreach (tid; 1 .. 12)
	{
		tasks[tid] = TaskData(tid, "main", "/workspace/project");
		tasks[tid].entryPoint = "service";
	}
	tasks[1].entryPoint = "request";
	tasks[4].archived = true;
	tasks[5].archiving = true;
	tasks[6].status = TaskStatus.importable;
	tasks[7].parentTid = 1;
	tasks[8].projectPath = "/workspace/other";
	tasks[9].workspace = "other";
	tasks[10].entryPoint = "other-service";

	auto creation = new TaskCreation(TaskCreationHost(
		getTask: tid => &tasks[tid],
		forEachTask: (scope void delegate(ref TaskData) visit) {
			foreach (tid; [1, 2, 11, 3, 4, 5, 6, 7, 8, 9, 10])
				visit(tasks[tid]);
		},
	));

	assert(creation.findExistingSingleton(1, "service") == 11);
	tasks[11].entryPoint = "other-service";
	assert(creation.findExistingSingleton(1, "service") == 3);
	tasks[3].entryPoint = "other-service";
	assert(creation.findExistingSingleton(1, "service") == 2);
	tasks[2].entryPoint = "other-service";
	assert(creation.findExistingSingleton(1, "service") == 0);
}

unittest // Reuse an existing singleton and refuse creation outside configured workspaces.
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.config : WorkspaceConfig;
	import cydo.server.runtime_state : RuntimeStateHost;

	auto state = new RuntimeState(null, RuntimeStateHost.init);
	state.testConfig.workspaces = [WorkspaceConfig(name: "main", root: "/workspace")];
	TaskTable tasks;
	tasks[1] = TaskData(1, "main", "/workspace/project");
	tasks[2] = TaskData(2, "main", "/workspace/project");
	tasks[3] = TaskData(3, "main", "/outside/project");
	tasks[2].entryPoint = "service";
	tasks[2].firstSubmissionAccepted = true;
	auto creation = new TaskCreation(TaskCreationHost(
		runtimeState: state,
		getTask: tid => &tasks[tid],
		forEachTask: (scope void delegate(ref TaskData) visit) {
			foreach (ref task; tasks)
				visit(task);
		},
		createTask: delegate int(string workspace, string project, string agent, string entryPoint, string draft, string draftSite, bool catalogPending) {
			assert(false, "Unexpected singleton creation");
		},
	));

	int reusedTid;
	string refusal;
	creation.singletonForTask(1, "service").then((int tid) {
		reusedTid = tid;
	}, (Exception e) {
		assert(false, e.msg);
	}).ignoreResult();
	creation.singletonForTask(3, "service").then((int) {
		assert(false, "Outside-workspace singleton request succeeded");
	}, (Exception e) {
		refusal = e.msg;
	}).ignoreResult();
	drainNextTicks();
	assert(reusedTid == 2);
	assert(refusal == outsideWorkspaceReason);
}

unittest // Browser creation refusals report the error without creating a task.
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.foundation.client : TestClient;
	import cydo.runtime.config : WorkspaceConfig;
	import cydo.server.runtime_state : RuntimeStateHost;

	auto state = new RuntimeState(null, RuntimeStateHost.init);
	state.testConfig.workspaces = [WorkspaceConfig(name: "main", root: "/workspace")];
	auto socket = new TestClient;
	scope (exit) socket.disconnect();
	auto creation = new TaskCreation(TaskCreationHost(
		admitProjects: paths => resolve(),
		failFast: e => assert(false, e.msg),
		runtimeState: state,
		createTask: delegate int(string workspace, string project, string agent, string entryPoint, string draft, string draftSite, bool catalogPending) {
			assert(false, "Unexpected browser task creation");
		},
		entryPointsForProject: (string) => [UserEntryPointDef(name: "start")],
		taskTypeLoadRefusal: (string project) => string.init,
		sendTo: (Client ws, Data payload) {
			assert(ws is socket);
			(cast(TestClient) ws).sendForTest(payload);
		},
	));

	import std.exception : assertThrown;
	assertThrown(creation.createTask(socket, WsMessage(type: WsRequestType.create_task, workspace: "main")));
	assert(socket.sent.length == 0);

	creation.createTask(socket, WsMessage(type: WsRequestType.create_task, workspace: "main",
		entry_point: "x", correlation_id: "unknown"));
	drainNextTicks();
	assert(socket.sent.length == 1);
	auto result = jsonParse!TaskWriteResultMessage(socket.sent[0]);
	assert(result.type == "task_write_result" && result.tid == -1);
	assert(result.correlation_id == "unknown" && result.error == "Unknown entry point: x");
}

unittest // Creation requires a known workspace and a project inside its root when provided.
{
	import cydo.runtime.config : WorkspaceConfig;

	CydoConfig config;
	config.workspaces = [WorkspaceConfig(name: "main", root: "/workspace")];

	assert(taskCreationRefusal(config, "main", "/workspace/project") is null);
	assert(taskCreationRefusal(config, "main", "/workspace-other/project") == outsideWorkspaceReason);
	assert(taskCreationRefusal(config, "unknown", "/workspace/project") == outsideWorkspaceReason);
	assert(taskCreationRefusal(config, "", "/workspace/project") == outsideWorkspaceReason);
	assert(taskCreationRefusal(config, "main", "") is null);

	assert(unresolvedProjectRefusal(config, "/workspace/project") is null);
	assert(unresolvedProjectRefusal(config, "/workspace-other/project") == outsideWorkspaceReason);
}

@("Concurrent singleton Requests join one bootstrap and can retry a failed attempt")
unittest
{
	import cydo.foundation.testing : drainNextTicks, repositoryTestPath;
	import cydo.server.task_prompts : TaskPromptsHost;

	TaskTable tasks;
	tasks[1] = TaskData(1, "main", "/workspace/project");
	tasks[2] = TaskData(2, "main", "/workspace/project");
	tasks[2].entryPoint = "service";
	Promise!SubmissionOutcome[] attempts;
	auto creation = new TaskCreation(TaskCreationHost(
		taskPrompts: new TaskPrompts(TaskPromptsHost(
			projectRepo: path => ProjectRepoResolution(path, false),
			promptSearchPath: (string) => [repositoryTestPath("defs")])),
		getTask: tid => &tasks[tid],
		forEachTask: (scope void delegate(ref TaskData) visit) {
			foreach (ref task; tasks)
				visit(task);
		},
		submitInitialMessage: (int tid, ContentBlock[] blocks) {
			assert(tid == 2 && blocks.length == 1);
			auto attempt = new Promise!SubmissionOutcome;
			attempts ~= attempt;
			return attempt;
		},
	));
	string[] errors;
	auto first = creation.singletonForTask(1, "service", delegate Exception() {
		assert(attempts.length == 0);
		return null;
	});
	auto second = creation.singletonForTask(1, "service",
		delegate Exception() { assert(false, "Joining startup must defer validation until the question write"); });
	assert(first is second && attempts.length == 1);
	foreach (start; [first, second])
		start.except((Exception error) { errors ~= error.msg; return 0; }).ignoreResult();
	attempts[0].fulfill(SubmissionOutcome(new Exception("launch failed")));
	drainNextTicks();
	assert(errors == ["Could not start singleton service (task 2): launch failed",
		"Could not start singleton service (task 2): launch failed"] && attempts.length == 1);

	int started;
	creation.singletonForTask(1, "service").then((int tid) { started = tid; }).ignoreResult();
	assert(attempts.length == 2);
	tasks[2].firstSubmissionAccepted = true;
	attempts[1].fulfill(SubmissionOutcome());
	drainNextTicks();
	assert(started == 2);
	creation.singletonForTask(1, "service",
		delegate Exception() { assert(false, "A started singleton needs no write before the question"); }).ignoreResult();
	assert(attempts.length == 2);
}

version (unittest) private void testBrowserProjectAdmission(bool failAdmission)
{
	import cydo.agent.contract : Agent;
	import cydo.foundation.json : JSONFragment;
	import cydo.foundation.client : TestClient;
	import cydo.foundation.testing : drainNextTicks, TestDir;
	import cydo.protocol : TaskActionRefusals;
	import cydo.runtime.config : AgentConfig, WorkspaceConfig;
	import cydo.server.runtime_state : RuntimeStateHost;
	import cydo.domain.storage.persistence : Durability;
	import cydo.server.task_list : TaskListHost;
	import cydo.server.task_settings : TaskSettingsHost;
	import cydo.workflow.workspace.project_repos : ProjectRepoRegistry;

	auto scratch = TestDir("browser-project-admission");
	auto root = canonicalProjectPath(scratch.path);
	auto project = canonicalProjectPath(scratch.sub("project"));
	auto resolution = ProjectRepoResolution(root, true);
	auto probe = new Promise!(ProjectRepoResolution[string]);
	string[][] admitted;
	auto registry = new ProjectRepoRegistry((immutable(string)[] paths) {
		admitted ~= paths.dup;
		return probe;
	});
	auto state = new RuntimeState(null, RuntimeStateHost.init);
	state.testConfig.workspaces = [WorkspaceConfig(name: "main", root: root)];
	state.testConfig.agents = ["claude": AgentConfig.init];
	state.testConfig.default_agent = "claude";

	auto persistence = Persistence(":memory:", Durability.fast);
	TaskTable tasks;
	auto socket = new TestClient;
	scope (exit) socket.disconnect();
	auto creation = new TaskCreation(TaskCreationHost(
		admitProjects: &registry.admit,
		failFast: e => assert(false, e.msg),
		runtimeState: state,
		taskList: new TaskList(TaskListHost(
			configuredWorkspaces: () => state.config.workspaces,
			getTask: tid => tid in tasks,
			actionRefusals: (ref TaskData, Agent*, Agent*, bool*) => TaskActionRefusals.init,
		)),
		taskSettings: new TaskSettings(TaskSettingsHost(runtimeState: state)),
		persistence: () => &persistence,
		getTask: tid => tid in tasks,
		createTask: (string workspace, string path, string agent, string entryPoint,
			string draft, string draftSite, bool catalogPending) {
			assert(path == project && registry.lookup(path) == resolution);
			assert(draft == "deferred draft");
			auto tid = persistence.createTask(workspace, path, agent, entryPoint, draft);
			tasks[tid] = TaskData(tid, workspace, path, catalogPending);
			tasks[tid].agentName = agent;
			return tid;
		},
		entryPointsForProject: (string) => [UserEntryPointDef("start", "blank")],
		taskTypesForProject: (string) => [TaskTypeDef(name: "blank")],
		taskTypeLoadRefusal: (string) => string.init,
		sendTo: (Client ws, Data payload) {
			assert(ws is socket);
			socket.sendForTest(payload);
		},
		unicastFocusHint: (Client, int, int) {},
	));

	auto draftBuffer = `"deferred draft"`.dup;
	creation.createTask(socket, WsMessage(type: WsRequestType.create_task, workspace: "main",
		project_path: project, entry_point: "start", correlation_id: "admission", draft: JSONFragment(draftBuffer)));
	draftBuffer[] = 'x';
	drainNextTicks();
	assert(admitted == [[project]]);
	assert(persistence.loadTasks().length == 0 && socket.sent.length == 0);

	if (failAdmission)
		probe.reject(new Exception("repository probe failed"));
	else
		probe.fulfill([project: resolution]);

	drainNextTicks();
	assert(socket.sent.length == 1);
	auto rows = persistence.loadTasks();
	if (failAdmission)
	{
		assert(rows.length == 0 && tasks.length == 0);
		auto result = jsonParse!TaskWriteResultMessage(socket.sent[0]);
		assert(result.type == "task_write_result" && result.tid == -1);
		assert(result.correlation_id == "admission" && result.error == "repository probe failed");
	}
	else
	{
		assert(rows.length == 1 && rows[0].projectPath == project);
		assert(!tasks[rows[0].tid].catalogPending);
		assert(registry.lookup(project) == resolution);
		auto result = jsonParse!TaskCreatedMessage(socket.sent[0]);
		assert(result.type == "task_created" && result.tid == rows[0].tid);
		assert(result.correlation_id == "admission" && result.project_path == project);
	}
}

@("Browser task creation waits for project admission")
unittest { testBrowserProjectAdmission(false); }

@("Browser task creation returns a correlated admission error")
unittest { testBrowserProjectAdmission(true); }
