module cydo.server.task_type_subscriptions;

import std.string : representation;

import ae.net.http.websocket : WebSocketAdapter;
import ae.sys.data : Data;
import cydo.foundation.json : toJson;

import cydo.domain.task_types.catalog : TaskTypeCatalog;
import cydo.foundation.platform.path : canonicalProjectPath;
import cydo.protocol : ErrorMessage, WsMessage;
import cydo.server.notices : NoticeBoard;
import cydo.server.runtime_state : RuntimeState;
import cydo.server.task_settings : TaskSettings;
import cydo.web.snapshots : buildTaskTypesList, buildTaskTypesListForProject;

struct TaskTypeSubscriptionsHost
{
	RuntimeState runtimeState;
	TaskSettings taskSettings;
	NoticeBoard notices;
	TaskTypeCatalog delegate() taskTypeCatalog;
	void delegate(WebSocketAdapter, Data) sendTo;
}

final class TaskTypeSubscriptions
{
	private TaskTypeSubscriptionsHost host;
	private bool[WebSocketAdapter][string][string] subscribers;

	this(TaskTypeSubscriptionsHost host)
	{
		this.host = host;
	}

	void request(WebSocketAdapter ws, WsMessage json)
	{
		string projectPath;
		if (json.project_path.length)
		{
			try
				projectPath = canonicalProjectPath(json.project_path);
			catch (Exception)
			{
				ws.send(Data(toJson(ErrorMessage("error",
					"Project path must be an existing directory")).representation));
				return;
			}
		}
		serve(ws, json.workspace, projectPath);
	}

	void connectionClosed(WebSocketAdapter ws)
	{
		foreach (projectPath; subscribers.keys)
		{
			auto workspaces = &subscribers[projectPath];
			foreach (workspace; workspaces.keys)
			{
				auto sockets = &(*workspaces)[workspace];
				(*sockets).remove(ws);
				if (sockets.length == 0)
				{
					(*workspaces).remove(workspace);
					host.notices.reportEntryAgentErrors(workspace, projectPath, null);
				}
			}
			if (workspaces.length == 0)
				subscribers.remove(projectPath);
		}
	}

	string snapshot(string workspace, string projectPath)
	{
		auto catalog = host.taskTypeCatalog();
		auto types = catalog.getTaskTypesForProject(projectPath);
		auto entryPoints = catalog.getEntryPointsForProject(projectPath);
		auto settings = host.taskSettings.resolveSnapshotSettings(catalog.promptSearchPath(projectPath));
		auto state = host.runtimeState;
		string[] errors;
		auto snapshot = projectPath.length
			? buildTaskTypesListForProject(projectPath, types, entryPoints, workspace, state.config, errors, settings)
			: buildTaskTypesList(types, entryPoints, state.config.default_task_type, workspace, state.config, errors, settings);
		host.notices.reportEntryAgentErrors(workspace, projectPath, errors);
		return snapshot;
	}

	void serve(WebSocketAdapter ws, string workspace, string projectPath)
	{
		subscribers[projectPath][workspace][ws] = true;
		host.sendTo(ws, Data(snapshot(workspace, projectPath).representation));
	}

	void broadcastForPath(string projectPath)
	{
		foreach (workspace, sockets; subscribers.get(projectPath, null))
		{
			auto payload = Data(snapshot(workspace, projectPath).representation);
			foreach (ws; sockets.keys)
				host.sendTo(ws, payload);
		}
	}

	void broadcastAll()
	{
		foreach (projectPath; subscribers.keys)
			broadcastForPath(projectPath);
	}
}

version (unittest):

import std.file : mkdir, write;
import std.json : parseJSON;
import std.path : buildPath;

import cydo.foundation.testing : TestDir;
import cydo.foundation.testing.websocket : TestWebSocket;
import cydo.runtime.config : AgentConfig;
import cydo.server.notices : NoticeBoardHost, encodeNoticeKey;
import cydo.server.runtime_state : RuntimeStateHost;
import cydo.server.task_settings : TaskSettingsHost;

private struct SubscriptionFixture
{
	enum workspace = "local";

	TestDir scratch;
	string project, otherProject;
	NoticeBoard notices;
	TaskTypeSubscriptions subscriptions;

	this(string name)
	{
		scratch = TestDir(name);
		project = canonicalProjectPath(scratch.sub("project"));
		otherProject = canonicalProjectPath(scratch.sub("other-project"));
		auto configDir = scratch.sub("config");
		auto defs = scratch.sub("defs");
		auto definitions = buildPath(defs, "task-types.yaml");
		auto prompts = buildPath(defs, "prompts");
		mkdir(prompts);
		write(buildPath(prompts, "blank.md"), "Start\n");
		write(definitions, q"YAML
task_types:
  worker:
    agent: "{{ 'unknown' }}"
user_entry_points:
  start:
    task_type: worker
    description: Start
    prompt_template: prompts/blank.md
YAML");
		auto state = new RuntimeState(configDir, RuntimeStateHost.init);
		state.testConfig.default_agent = "claude";
		state.testConfig.agents["claude"] = AgentConfig.init;
		auto catalog = new TaskTypeCatalog(configDir, defs, definitions,
			(string name) => [name]);
		notices = new NoticeBoard(NoticeBoardHost(broadcast: (string) {}));
		subscriptions = new TaskTypeSubscriptions(TaskTypeSubscriptionsHost(
			runtimeState: state,
			taskSettings: new TaskSettings(TaskSettingsHost(runtimeState: state)),
			notices: notices,
			taskTypeCatalog: () => catalog,
			sendTo: (ws, payload) => ws.send(payload),
		));
	}

	void subscribe(TestWebSocket socket, string path)
	{
		subscriptions.request(socket, WsMessage(type: "request_task_types",
			workspace: workspace, project_path: path));
	}

	static string noticeId(string path)
	{
		return "task-types:entry-agents:" ~ encodeNoticeKey(workspace)
			~ ":" ~ encodeNoticeKey(path);
	}
}

@("Project task-type broadcasts reach both subscribers on the requested key")
unittest
{
	auto fixture = SubscriptionFixture("task-type-broadcast");
	auto first = new TestWebSocket;
	auto second = new TestWebSocket;
	auto other = new TestWebSocket;
	scope (exit)
	{
		first.disconnectIfConnected();
		second.disconnectIfConnected();
		other.disconnectIfConnected();
	}

	fixture.subscribe(first, fixture.project);
	fixture.subscribe(second, fixture.project);
	fixture.subscribe(other, fixture.otherProject);
	assert(first.sent.length == 1 && second.sent.length == 1 && other.sent.length == 1);
	first.sent = second.sent = other.sent = null;

	fixture.subscriptions.broadcastForPath(fixture.project);

	assert(first.sent.length == 1 && second.sent.length == 1);
	assert(other.sent.length == 0);
	foreach (socket; [first, second])
	{
		auto frame = parseJSON(socket.sent[0]);
		assert(frame["type"].str == "project_task_types_list");
		assert(frame["project_path"].str == fixture.project);
		assert(frame["entry_points"].array.length > 0, socket.sent[0]);
	}
}

@("Closing the last task-type subscription clears only its entry-agent notice")
unittest
{
	auto fixture = SubscriptionFixture("task-type-notice");
	auto first = new TestWebSocket;
	auto second = new TestWebSocket;
	auto other = new TestWebSocket;
	scope (exit)
	{
		first.disconnectIfConnected();
		second.disconnectIfConnected();
		other.disconnectIfConnected();
	}

	fixture.subscribe(first, fixture.project);
	fixture.subscribe(second, fixture.project);
	fixture.subscribe(other, fixture.otherProject);
	auto noticeId = fixture.noticeId(fixture.project);
	auto otherNoticeId = fixture.noticeId(fixture.otherProject);
	assert(noticeId in fixture.notices);
	assert(otherNoticeId in fixture.notices);

	fixture.subscriptions.connectionClosed(first);
	assert(noticeId in fixture.notices);

	fixture.subscriptions.connectionClosed(second);
	assert(noticeId !in fixture.notices);
	assert(otherNoticeId in fixture.notices);
}

@("An invalid task-type project path returns an error without subscribing")
unittest
{
	auto fixture = SubscriptionFixture("task-type-invalid");
	auto socket = new TestWebSocket;
	scope (exit) socket.disconnectIfConnected();

	fixture.subscribe(socket, buildPath(fixture.project, "missing"));

	assert(socket.sent.length == 1);
	auto error = parseJSON(socket.sent[0]);
	assert(error["type"].str == "error");
	assert(error["message"].str == "Project path must be an existing directory");

	fixture.subscriptions.broadcastAll();
	assert(socket.sent.length == 1);
}
