module cydo.server.task_creation;

import std.exception : enforce;
import std.format : format;
import std.string : representation;

import ae.net.http.websocket : WebSocketAdapter;
import ae.sys.data : Data;
import cydo.foundation.json : jsonParse, toJson;
import ae.utils.promise : Promise, reject, resolve;

import cydo.agent.resolver : isPoolName, isSelectableAgentName, resolveTaskAgentPolicy;
import cydo.agent.session : MessageSource, SubmissionOutcome;
import cydo.domain.storage.persistence : Persistence;
import cydo.domain.task_types.definition : SingletonDef, TaskTypeDef, UserEntryPointDef, byName;
import cydo.domain.tasks.model : TaskData;
import cydo.foundation.platform.path : canonicalProjectPath;
import cydo.protocol : BrowserSubmissionRejectionKind, ContentBlock, ErrorMessage, TaskCreatedMessage,
	TaskOverrides, TaskStatus, WsMessage, extractContentText;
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
	RuntimeState runtimeState;
	TaskList taskList;
	TaskSettings taskSettings;
	TaskPrompts taskPrompts;
	Persistence* delegate() persistence;
	TaskData* delegate(int tid) getTask;
	void delegate(scope void delegate(ref TaskData td)) forEachTask;
	int delegate(string workspace, string projectPath, string agentName, string entryPoint,
		string draft, string draftSite) createTask;
	TaskTypeDef[] delegate(string projectPath) taskTypesForProject;
	UserEntryPointDef[] delegate(string projectPath) entryPointsForProject;
	SingletonDef[] delegate(string projectPath) singletonsForProject;
	string delegate(string projectPath) taskTypeLoadRefusal;
	void delegate(WebSocketAdapter ws, Data payload) sendTo;
	void delegate(WebSocketAdapter ws, int fromTid, int toTid) unicastFocusHint;
	bool delegate(WebSocketAdapter ws, string nonce, int tid) validateBrowserMessageNonce;
	void delegate(WebSocketAdapter ws, string correlationId, int tid, BrowserSubmissionRejectionKind kind,
		string reason, int attachment, string errorField) sendBrowserSubmissionRejected;
	void delegate(WebSocketAdapter ws, int tid, ContentBlock[] blocks, string nonce, ulong lineage) submitCreatedTaskMessage;
	Promise!SubmissionOutcome delegate(int tid, ContentBlock[] blocks, MessageSource source) submitInitialMessage;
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

	// Correlated browser creates report validation through the submission receipt.
	private void rejectBrowserTaskCreation(WebSocketAdapter ws, string correlationId, string reason, string errorField = null)
	{
		if (correlationId.length == 0)
			host.sendTo(ws, Data(toJson(ErrorMessage("error", reason)).representation));
		else
			host.sendBrowserSubmissionRejected(ws, correlationId, -1,
				BrowserSubmissionRejectionKind.validation, reason, -1, errorField);
	}

	void createTask(WebSocketAdapter ws, WsMessage json)
	{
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
		if (auto refusal = taskCreationRefusal(config, json.workspace, projectPath))
		{
			rejectBrowserTaskCreation(ws, json.correlation_id, refusal);
			return;
		}

		// Top-level user task creation must always come through a concrete entry point.
		// Internal tasks (subtasks, continuations, imports) are created through other paths.
		if (json.entry_point.length == 0)
		{
			auto reason = "Top-level task creation requires an entry point";
			rejectBrowserTaskCreation(ws, json.correlation_id, reason);
			return;
		}
		auto ep = validateBrowserEntryPoint(ws, projectPath, json.entry_point, json.correlation_id);
		if (ep is null)
			return;

		ContentBlock[] blocks;
		if (json.content.json !is null)
			blocks = jsonParse!(ContentBlock[])(json.content.json);
		if (blocks.length > 0 && !host.validateBrowserMessageNonce(ws, json.correlation_id, -1))
			return;
		foreach (ref block; blocks)
		{
			if (block.type != "image" && block.type != "draft_image")
				continue;
			auto reason = block.type == "image"
				? "inline images are not supported"
				: "draft images can only be sent in a message";
			host.sendBrowserSubmissionRejected(ws, json.correlation_id, -1,
				BrowserSubmissionRejectionKind.attachment_rejected, reason, 0, null);
			return;
		}
		createBrowserTask(ws, json, projectPath, ep, blocks);
	}

	private const(UserEntryPointDef)* validateBrowserEntryPoint(WebSocketAdapter ws,
		string projectPath, string entryPoint, string correlationId)
	{
		if (auto refusal = host.taskTypeLoadRefusal(projectPath))
		{
			rejectBrowserTaskCreation(ws, correlationId, refusal);
			return null;
		}
		auto ep = host.entryPointsForProject(projectPath).byName(entryPoint);
		if (ep !is null && !ep.system)
			return ep;

		auto reason = "Unknown entry point: " ~ entryPoint;
		rejectBrowserTaskCreation(ws, correlationId, reason);
		return null;
	}

	private void createBrowserTask(WebSocketAdapter ws, WsMessage json, string projectPath,
		const UserEntryPointDef* ep, ContentBlock[] blocks)
	{
		string agentName;
		string title;
		auto error = validateUserTitle(json.title, true, title);
		string errorField = error.length ? "title" : null;
		if (error.length == 0)
		{
			try
			{
				host.taskSettings.validateSettingsWorkspace(json.workspace);
				errorField = "agent";
				auto type = host.taskTypesForProject(projectPath).byName(ep.resolvedType);
				assert(type !is null);
				auto policy = resolveTaskAgentPolicy(config, type, json.workspace);
				if (json.agent_name !is null)
				{
					agentName = json.agent_name;
					enforce(isSelectableAgentName(config, agentName), "Unknown configured agent: " ~ agentName);
					policy.requireAllowed(agentName);
				}
				else
					agentName = policy.entryDefault(config, ep.name);
				errorField = null;
				if (json.overrides != TaskOverrides.init || isPoolName(config, agentName))
				{
					enum validationOnlyTid = 1;
					auto proposed = TaskData(validationOnlyTid, json.workspace, projectPath);
					proposed.agentName = agentName;
					proposed.entryPoint = ep.name;
					proposed.taskType = ep.resolvedType;
					error = host.taskSettings.validateOverridesForTask(&proposed, json.overrides,
						extractContentText(blocks), &errorField, renderFirstPrompt: json.draft.json is null || blocks.length > 0);
				}
			}
			catch (Exception e)
				error = e.msg;
		}
		if (error.length > 0)
		{
			rejectBrowserTaskCreation(ws, json.correlation_id, error, errorField);
			return;
		}

		auto draft = json.draft.json is null ? "" : jsonParse!string(json.draft.json);
		auto tid = createEntryPointTask(json.workspace, projectPath, agentName, ep, draft, "create-seed");
		auto td = host.getTask(tid);
		td.title = title;
		td.overrides = json.overrides;
		if (title.length > 0)
			host.persistence().setTitle(tid, title);
		if (json.overrides != TaskOverrides.init)
			host.persistence().setOverrides(tid, toJson(json.overrides));
		const nonce = json.correlation_id;
		const lineage = td.history.lineage;
		if (blocks.length > 0)
			td.inFlightUiNonceLineage[nonce] = lineage;
		// Send task_created only to the requesting client (unicast) so that
		// parallel test workers don't steal each other's task IDs.
		host.sendTo(ws, Data(host.taskList.encodeTaskCreated(TaskCreatedMessage("task_created", tid,
			json.workspace, projectPath, 0, "", json.correlation_id, td.agentName)).representation));
		host.unicastFocusHint(ws, 0, tid);
		// Broadcast updated task state so all other clients see the new task.
		host.taskList.broadcastTaskUpdate(tid);

		host.submitCreatedTaskMessage(ws, tid, blocks, nonce, lineage);
	}

	/// Create a top-level task at an entry point. It has no session until it
	/// is sent its first message.
	int createEntryPointTask(string workspace, string projectPath, string agentName,
		const UserEntryPointDef* ep, string draft = "", string draftSite = null)
	{
		auto tid = host.createTask(workspace, projectPath, agentName, ep.name, draft, draftSite);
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

		auto type = host.taskTypesForProject(spec.projectPath).byName(ep.resolvedType);
		assert(type !is null);
		auto agent = resolveTaskAgentPolicy(config, type, spec.workspace).entryDefault(config, ep.name);
		host.taskSettings.validateNewTaskPoolModel(spec.workspace, agent, *type);
		auto tid = createEntryPointTask(spec.workspace, spec.projectPath, agent, ep, spec.draft, "create-task-seed");
		auto task = host.getTask(tid);
		task.title = spec.title;
		task.creatorTid = spec.creatorTid;
		host.persistence().setTitle(tid, spec.title);
		host.persistence().setCreatorTid(tid, spec.creatorTid);
		host.taskList.broadcastTaskCreated(TaskCreatedMessage("task_created", tid, spec.workspace,
			spec.projectPath, 0, ""));
		host.taskList.broadcastTaskUpdate(tid);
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

	Promise!int singletonForTask(int callerTid, string name)
	{
		if (auto found = findExistingSingleton(callerTid, name))
			return startSingletonForRequest(found, name, host.taskPrompts.readPromptFile(
				"prompts/singleton_started_by_request.md", host.getTask(found).projectPath, null));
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
			host.taskSettings.validateNewTaskPoolModel(workspace, agentName, *typeDef);
			prompt = host.taskPrompts.readPromptFile("prompts/singleton_started_by_request.md", projectPath, null);
		}
		catch (Exception e)
			return reject!int(e);
		// `caller` dangles from here on: creating a task grows `tasks`.
		auto tid = createEntryPointTask(workspace, projectPath, agentName, ep);
		host.getTask(tid).title = singleton.title;
		host.persistence().setTitle(tid, host.getTask(tid).title);
		host.taskList.broadcastTaskCreated(TaskCreatedMessage("task_created", tid, workspace,
			projectPath, 0, ""));
		host.taskList.broadcastTaskUpdate(tid);
		return startSingletonForRequest(tid, name, prompt);
	}

	private Promise!int startSingletonForRequest(int tid, string name, lazy string prompt)
	{
		if (auto starting = tid in singletonStarts)
			return *starting;
		if (host.getTask(tid).firstSubmissionAccepted)
			return resolve(tid);

		Promise!SubmissionOutcome submission;
		try
			submission = host.submitInitialMessage(tid, [ContentBlock("text", prompt)], MessageSource.harness);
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
		return td.parentTid <= 0 && td.entryPoint.length > 0
			&& host.singletonsForProject(td.projectPath).byName(td.entryPoint) !is null;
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
	TaskData[int] tasks;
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
	TaskData[int] tasks = [
		1: TaskData(1, "main", "/workspace/project"),
		2: TaskData(2, "main", "/workspace/project"),
		3: TaskData(3, "main", "/outside/project"),
	];
	tasks[2].entryPoint = "service";
	tasks[2].firstSubmissionAccepted = true;
	auto creation = new TaskCreation(TaskCreationHost(
		runtimeState: state,
		getTask: tid => &tasks[tid],
		forEachTask: (scope void delegate(ref TaskData) visit) {
			foreach (ref task; tasks)
				visit(task);
		},
		createTask: delegate int(string workspace, string project, string agent, string entryPoint, string draft, string draftSite) {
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
	import cydo.foundation.json : JSONFragment;
	import cydo.foundation.testing.websocket : TestWebSocket;
	import cydo.runtime.config : WorkspaceConfig;
	import cydo.server.runtime_state : RuntimeStateHost;

	auto state = new RuntimeState(null, RuntimeStateHost.init);
	state.testConfig.workspaces = [WorkspaceConfig(name: "main", root: "/workspace")];
	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected();
	struct Rejection
	{
		BrowserSubmissionRejectionKind kind;
		string reason;
		int attachment;
	}
	Rejection[] rejections;
	auto creation = new TaskCreation(TaskCreationHost(
		runtimeState: state,
		createTask: delegate int(string workspace, string project, string agent, string entryPoint, string draft, string draftSite) {
			assert(false, "Unexpected browser task creation");
		},
		entryPointsForProject: (string) => [UserEntryPointDef(name: "start")],
		taskTypeLoadRefusal: (string project) => string.init,
		sendTo: (WebSocketAdapter ws, Data payload) {
			assert(ws is socket);
			ws.send(payload);
		},
		validateBrowserMessageNonce: (WebSocketAdapter ws, string nonce, int tid) {
			assert(ws is socket && nonce == "image" && tid == -1);
			return true;
		},
		sendBrowserSubmissionRejected: (WebSocketAdapter ws, string correlationId, int tid,
			BrowserSubmissionRejectionKind kind, string reason, int attachment, string errorField) {
			assert(ws is socket && tid == -1 && errorField is null);
			assert(correlationId == (rejections.length == 0 ? "unknown" : "image"));
			rejections ~= Rejection(kind, reason, attachment);
		},
	));

	creation.createTask(socket, WsMessage(type: "create_task", workspace: "main"));
	assert(socket.sent.length == 1 && rejections.length == 0);
	auto error = jsonParse!ErrorMessage(socket.sent[0]);
	assert(error.type == "error");
	assert(error.message == "Top-level task creation requires an entry point");

	creation.createTask(socket, WsMessage(type: "create_task", workspace: "main",
		entry_point: "x", correlation_id: "unknown"));
	assert(socket.sent.length == 1 && rejections == [
		Rejection(BrowserSubmissionRejectionKind.validation, "Unknown entry point: x", -1),
	]);

	creation.createTask(socket, WsMessage(type: "create_task", workspace: "main",
		entry_point: "start", correlation_id: "image", content: JSONFragment(toJson([ContentBlock("image")]))));
	assert(socket.sent.length == 1 && rejections == [
		Rejection(BrowserSubmissionRejectionKind.validation, "Unknown entry point: x", -1),
		Rejection(BrowserSubmissionRejectionKind.attachment_rejected, "inline images are not supported", 0),
	]);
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

	TaskData[int] tasks = [
		1: TaskData(1, "main", "/workspace/project"),
		2: TaskData(2, "main", "/workspace/project"),
	];
	tasks[2].entryPoint = "service";
	Promise!SubmissionOutcome[] attempts;
	auto creation = new TaskCreation(TaskCreationHost(
		taskPrompts: new TaskPrompts(TaskPromptsHost(
			promptSearchPath: (string) => [repositoryTestPath("defs")])),
		getTask: tid => &tasks[tid],
		forEachTask: (scope void delegate(ref TaskData) visit) {
			foreach (ref task; tasks)
				visit(task);
		},
		submitInitialMessage: (int tid, ContentBlock[] blocks, MessageSource source) {
			assert(tid == 2 && source == MessageSource.harness && blocks.length == 1);
			auto attempt = new Promise!SubmissionOutcome;
			attempts ~= attempt;
			return attempt;
		},
	));
	string[] errors;
	auto first = creation.singletonForTask(1, "service");
	auto second = creation.singletonForTask(1, "service");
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
	creation.singletonForTask(1, "service").ignoreResult();
	assert(attempts.length == 2);
}
