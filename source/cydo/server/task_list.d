module cydo.server.task_list;

import cydo.domain.tasks.model : TaskTable;
import cydo.foundation.client : Client;
import ae.sys.data : Data;
import cydo.foundation.json : toJson;
import std.exception : enforce;
import std.string : representation;
import std.conv : to;
import std.typecons : Nullable;
import cydo.agent.session : AgentSession, InputState;

import cydo.agent.contract : Agent;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : ImportUnavailableReason, TaskCapabilities, TaskCreatedMessage, TaskDeletedMessage,
	TaskCatalogRow, TaskDetails, TaskDetailsMessage, TaskStatus, TaskUpdatedMessage;
import cydo.server.attention_feed : openAttentionFeed;
import cydo.web.client_hub : ClientHub;
import cydo.web.task_list_bootstrap : TaskListBootstrap;
import cydo.web.snapshots : buildCatalogRow, buildTaskDetails, buildTasksList, TaskListPlacement;
import cydo.workflow.discovery.service : NativeSessionOwners;
import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

package(cydo):

private Nullable!InputState snapshotInputState(AgentSession session)
{
	return session is null ? Nullable!InputState.init : Nullable!InputState(session.publishedInputState);
}

struct TaskListScope
{
	int tid;
	int parentTid;
	string workspace;
	string projectPath;
}

private bool countsAsTaskListChild(TaskListScope parent, TaskListScope child)
{
	return child.parentTid == parent.tid
		&& parent.projectPath.length > 0
		&& child.workspace == parent.workspace
		&& child.projectPath == parent.projectPath;
}

size_t[int] countTaskListChildren(TaskListScope[] scopes)
{
	size_t[int] indexByTid;
	size_t[int] childCounts;
	foreach (index, taskScope; scopes)
	{
		auto tid = taskScope.tid;
		enforce(tid > 0, "Task list scope tid must be positive");
		enforce((tid in indexByTid) is null,
			"Task list scopes must not contain duplicate tids");
		indexByTid[tid] = index;
		childCounts[tid] = 0;
	}

	foreach (child; scopes)
	{
		auto parentIndex = child.parentTid in indexByTid;
		if (parentIndex is null)
			continue;
		auto parent = scopes[*parentIndex];
		if (countsAsTaskListChild(parent, child))
			childCounts[parent.tid]++;
	}
	return childCounts;
}

struct TaskLaunchAvailability
{
	bool nonOfferBrowseOnly;
	Nullable!(string[]) importDestinations;
	ImportUnavailableReason importUnavailableReason;

	bool browseOnly() const
	{
		return importDestinations.isNull ? nonOfferBrowseOnly : importDestinations.get.length == 0;
	}
}

struct TaskListHost
{
	TaskData* delegate(int tid) getTask;
	void delegate(scope void delegate(ref TaskData td)) forEachTask;
	AgentSession delegate(int tid) sessionForTask;
	bool delegate(int tid, out string killScope, bool permitsStop) taskCanKill;
	string delegate(const TaskData* td) pauseUnavailable;
	string delegate(ref TaskData td, AgentSession liveSession) imageInputUnavailable;
	void delegate(int tid) onTaskUpdatePublished;
	void delegate(const TaskData* task) publishAttention;
	string delegate(const TaskData* td) tryEffectiveCwd;
	TaskCapabilities delegate(ref TaskData td, Agent* resolved, Agent* runtime) capabilities;
	string delegate(int tid) usageAgent;
	string delegate(int tid) usageModel;
	long delegate() draftImageSequence;
	NativeSessionOwners delegate() snapshotImportOfferOwners;
	TaskLaunchAvailability delegate(ref const TaskData td,
		scope const(NativeSessionOwners)* owners) launchAvailability;
	void delegate(string payload) broadcast;
	void delegate(Client except, Data payload) broadcastExcept;
}

final class TaskList
{
	private TaskListHost host;
	private TaskLaunchAvailability[int] published;
	private bool[int]* collecting;
	private TaskListBootstrap[Client] bootstraps;
	version (unittest) void delegate() onBuildTaskListRows;

	this(TaskListHost host)
	{
		this.host = host;
	}

	/// The count `countTaskListChildren` yields for one task, without
	/// indexing every task.
	size_t countTaskListChildrenOf(int parentTid)
	{
		auto parentData = host.getTask(parentTid);
		assert(parentData !is null, "Child count requested for missing task");
		if (parentData.projectPath.length == 0)
			return 0;
		auto parent = TaskListScope(parentTid, parentData.parentTid,
			parentData.workspace, parentData.projectPath);
		size_t count;
		host.forEachTask((ref TaskData td) {
			if (countsAsTaskListChild(parent,
				TaskListScope(td.tid, td.parentTid, td.workspace, td.projectPath)))
				count++;
		});
		return count;
	}

	TaskListScope[] captureTaskListScopes()
	{
		TaskListScope[] scopes;
		host.forEachTask((ref TaskData td) {
			scopes ~= TaskListScope(td.tid, td.parentTid, td.workspace, td.projectPath);
		});
		return scopes;
	}

	void startBootstrap(Client ws, int focusTid, ClientHub hub)
	{
		auto bootstrap = new TaskListBootstrap(ws, focusTid, hub, &captureTaskListPlacements,
			&buildCurrentTaskListRows, host.draftImageSequence, { bootstraps.remove(ws); });
		bootstraps[ws] = bootstrap;
		bootstrap.step();
	}

	void cancelBootstrap(Client ws)
	{
		if (auto bootstrap = ws in bootstraps)
		{
			bootstrap.cancel();
			bootstraps.remove(ws);
		}
	}

	void cancelBootstraps()
	{
		foreach (bootstrap; bootstraps)
			bootstrap.cancel();
		bootstraps.clear();
	}

	private TaskListPlacement[] captureTaskListPlacements()
	{
		TaskListPlacement[] placements;
		host.forEachTask((ref TaskData td) {
			auto session = host.sessionForTask(td.tid);
			placements ~= TaskListPlacement(td.tid, td.parentTid,
				td.archiving ? td.archivingTo : td.archived, cast(string) td.status,
				session !is null && session.alive, td.resource.isVirtual);
		});
		return placements;
	}

	TaskCatalogRow[] buildCurrentTaskListRows(int[] tids, Client connectingSocket)
	{
		version (unittest)
			if (onBuildTaskListRows)
				onBuildTaskListRows();
		auto childCounts = countTaskListChildren(captureTaskListScopes());
		auto owners = host.snapshotImportOfferOwners();
		TaskCatalogRow[] entries;
		foreach (tid; tids)
		{
			auto td = host.getTask(tid);
			assert(td !is null, "Captured task disappeared while building task list");
			auto session = host.sessionForTask(tid);
			auto alive = session !is null && session.alive;
			string killScope;
			Agent agent;
			auto caps = host.capabilities(*td, &agent, null);
			auto canKill = host.taskCanKill(tid, killScope, caps.stop);
			auto availability = host.launchAvailability(*td, &owners);
			if (td.status == TaskStatus.importable)
			{
				// Send any change to existing clients; the connecting client receives
				// the same availability in its initial list.
				if (td.tid in published)
					publishAvailabilityChange(*td, availability, TaskLaunchAvailability.init, connectingSocket);
				else
					published[td.tid] = availability;
			}
			entries ~= buildCatalogRow(*td, childCounts[tid], alive, host.tryEffectiveCwd(td),
				availability.browseOnly, caps, canKill, host.usageAgent(tid), host.usageModel(tid),
				agent is null ? null : to!string(agent.driver), host.imageInputUnavailable(*td, alive ? session : null));
		}
		return entries;
	}

	void openAttentionFeed(ClientHub hub, Client ws)
	{
		.openAttentionFeed(hub, ws, host.forEachTask);
	}

	string encodeTaskCreated(TaskCreatedMessage message)
	{
		message.capabilities = host.capabilities(*host.getTask(message.tid), null, null);
		return toJson(message);
	}

	void broadcastTaskCreated(TaskCreatedMessage message)
	{
		host.broadcast(encodeTaskCreated(message));
	}

	void broadcastTaskUpdate(int tid)
	{
		auto td = host.getTask(tid);
		assert(td !is null, "Task update requested for missing task");
		sendTaskUpdate(*td, host.launchAvailability(*td, null));
	}

	void broadcastTaskUpdates(scope const(int)[] tids)
	{
		auto childCounts = tids.length > 1 ? countTaskListChildren(captureTaskListScopes()) : null;
		foreach (tid; tids)
		{
			auto task = host.getTask(tid);
			assert(task !is null, "Task update requested for missing task");
			sendTaskUpdate(*task, host.launchAvailability(*task, null), null, childCounts);
		}
	}

	void publishAvailabilityChange(ref TaskData task, TaskLaunchAvailability availability,
		TaskLaunchAvailability before = TaskLaunchAvailability.init, Client excluded = null)
	{
		if (task.status == TaskStatus.importable)
		{
			auto previous = task.tid in published;
			if (previous is null)
				return; // No client has received an availability snapshot for this offer.
			before = *previous;
		}
		if (before != availability)
			sendTaskUpdate(task, availability, excluded);
	}

	void sendTaskUpdate(ref TaskData td, TaskLaunchAvailability availability, Client excluded = null, size_t[int] childCounts = null)
	{
		auto tid = td.tid;
		if (collecting !is null)
		{
			(*collecting)[tid] = true;
			return;
		}
		auto effectiveCwd = host.tryEffectiveCwd(&td);
		if (td.status == TaskStatus.importable)
			published[tid] = availability;
		else
			published.remove(tid);
		Agent agent;
		Agent runtimeAgent;
		auto caps = host.capabilities(td, &agent, &runtimeAgent);
		string killScope;
		auto canKill = host.taskCanKill(tid, killScope, caps.stop);
		auto session = host.sessionForTask(tid);
		if (excluded is null)
			host.onTaskUpdatePublished(tid);
		if (host.publishAttention)
			host.publishAttention(&td);
		host.broadcastExcept(excluded, Data(toJson(TaskUpdatedMessage("task_updated", host.draftImageSequence(),
			buildCatalogRow(td, childCounts is null ? countTaskListChildrenOf(tid) : childCounts[tid],
				session !is null && session.alive, effectiveCwd, availability.browseOnly, caps, canKill,
				host.usageAgent(tid), host.usageModel(tid), agent is null ? null : to!string(agent.driver),
				host.imageInputUnavailable(td, session !is null && session.alive ? session : null)),
			currentTaskDetails(td, availability, runtimeAgent, killScope, session))).representation));
	}

	private TaskDetails currentTaskDetails(ref TaskData td, TaskLaunchAvailability availability,
		Agent runtimeAgent, string killScope, AgentSession session)
	{
		return buildTaskDetails(td,
			availability.importDestinations, availability.importUnavailableReason,
			runtimeAgent is null ? null : to!string(runtimeAgent.driver), host.pauseUnavailable(&td),
			killScope, snapshotInputState(session), session !is null && td.sessionEndPending);
	}

	HistoryEventPipeline createHistoryPipeline(HistoryEventPipelineHost pipelineHost)
	{
		auto send = pipelineHost.sendTo;
		pipelineHost.sendTaskDetails = (Client client, int tid) {
			auto td = host.getTask(tid);
			Agent runtimeAgent;
			auto caps = host.capabilities(*td, null, &runtimeAgent);
			string killScope;
			host.taskCanKill(tid, killScope, caps.stop);
			send(client, Data(toJson(TaskDetailsMessage("task_details", tid,
				currentTaskDetails(*td, host.launchAvailability(*td, null), runtimeAgent,
					killScope, host.sessionForTask(tid)))).representation));
		};
		return new HistoryEventPipeline(pipelineHost);
	}

	void sendTaskUpdates(TaskLaunchAvailability[int] updates)
	{
		if (updates.length)
		{
			auto childCounts = countTaskListChildren(captureTaskListScopes());
			foreach (tid, availability; updates)
				sendTaskUpdate(*host.getTask(tid), availability, null, childCounts);
		}
	}

	const(TaskLaunchAvailability)* publishedAvailability(int tid)
	{
		return tid in published;
	}

	bool[int] collectTaskUpdates(scope void delegate() dg)
	{
		bool[int] snapshots;
		assert(collecting is null);
		collecting = &snapshots;
		scope(exit) collecting = null;
		dg();
		return snapshots;
	}

	void publishTaskDeleted(int tid)
	{
		published.remove(tid);
		host.broadcast(toJson(TaskDeletedMessage("task_deleted", tid)));
	}
}

unittest
{
	auto childCounts = countTaskListChildren([
		TaskListScope(1, 0, "main", "/repo"),
		TaskListScope(2, 1, "main", "/repo"),
		TaskListScope(3, 2, "main", "/repo"),
		TaskListScope(4, 1, "main", "/other-project"),
		TaskListScope(5, 1, "other", "/repo"),
		TaskListScope(6, 0, "main", ""),
		TaskListScope(7, 6, "main", ""),
		TaskListScope(8, 1, "main", "/repo"),
	]);
	assert(childCounts[1] == 2,
		"Only same-workspace, same-project direct children count");
	assert(childCounts[2] == 1, "Grandchildren count only for their direct parent");
	assert(childCounts[6] == 0, "Parents without a project do not advertise children");
	assert(childCounts[3] == 0 && childCounts[4] == 0 && childCounts[5] == 0
		&& childCounts[7] == 0 && childCounts[8] == 0);
}

version (unittest) import std.json : JSONValue;

version (unittest) private final class TaskListFixture
{
	import std.json : parseJSON;

	struct Frame
	{
		Client excluded;
		JSONValue json;
	}

	TaskTable tasks;
	TaskLaunchAvailability[int] availability;
	TaskCapabilities[int] capabilities;
	string[int] imageRefusals;
	Frame[] frames;
	TaskList list;

	this()
	{
		list = new TaskList(TaskListHost(
			getTask: (int tid) => tid in tasks,
			forEachTask: (scope void delegate(ref TaskData) visit) {
				foreach (ref task; tasks)
					visit(task);
			},
			sessionForTask: (int) => null,
			taskCanKill: (int, out string, bool) => false,
			pauseUnavailable: (const TaskData*) => cast(string) null,
			imageInputUnavailable: (ref TaskData task, AgentSession) => imageRefusals.get(task.tid, null),
			onTaskUpdatePublished: (int) {},
			tryEffectiveCwd: (const TaskData* task) => task.projectPath,
			capabilities: (ref TaskData task, Agent*, Agent*) =>
				capabilities.get(task.tid, TaskCapabilities.init),
			usageAgent: (int) => cast(string) null,
			usageModel: (int) => cast(string) null,
			draftImageSequence: () => 0L,
			snapshotImportOfferOwners: () => NativeSessionOwners.init,
			launchAvailability: (ref const TaskData task, scope const(NativeSessionOwners)*) =>
				availability.get(task.tid, TaskLaunchAvailability.init),
			broadcast: (string payload) {
				frames ~= Frame(null, parseJSON(payload));
			},
			broadcastExcept: (Client excluded, Data payload) {
				frames ~= Frame(excluded, parseJSON(cast(string) payload.toGC()));
			},
		));
	}

	JSONValue taskUpdate(size_t index, int tid, Client excluded = null)
	{
		auto frame = frames[index];
		assert(frame.excluded is excluded);
		assert(frame.json["type"].str == "task_updated");
		auto task = frame.json["task"];
		assert(task["tid"].integer == tid);
		return task;
	}
}

@("Task list single and batch updates agree on scoped child counts")
unittest
{
	auto fixture = new TaskListFixture;
	fixture.tasks[1] = TaskData(1, "main", "/repo");
	fixture.tasks[2] = TaskData(2, "main", "/repo");
	fixture.tasks[3] = TaskData(3, "main", "/repo");
	fixture.tasks[4] = TaskData(4, "other", "/repo");
	fixture.tasks[5] = TaskData(5, "main", "/other-project");
	fixture.tasks[6] = TaskData(6, "main", "");
	fixture.tasks[7] = TaskData(7, "main", "");
	fixture.tasks[8] = TaskData(8, "main", "/repo");
	fixture.tasks[2].parentTid = 1;
	fixture.tasks[3].parentTid = 2;
	fixture.tasks[4].parentTid = 1;
	fixture.tasks[5].parentTid = 1;
	fixture.tasks[7].parentTid = 6;
	fixture.tasks[8].parentTid = 1;

	auto list = fixture.list;
	auto childCounts = countTaskListChildren(list.captureTaskListScopes());
	auto expectedCounts = [1: 2, 2: 1, 3: 0, 4: 0, 5: 0, 6: 0, 7: 0, 8: 0];
	assert(childCounts.length == expectedCounts.length);
	foreach (tid, count; expectedCounts)
	{
		assert(childCounts[tid] == count);
		assert(list.countTaskListChildrenOf(tid) == count);
	}

	list.broadcastTaskUpdate(1);
	list.broadcastTaskUpdate(2);
	list.broadcastTaskUpdates([2, 1]);
	assert(fixture.frames.length == 4);
	foreach (index, tid; [1, 2, 2, 1])
		assert(fixture.taskUpdate(index, tid)["child_count"].integer == expectedCounts[tid]);
}

@("Task catalog rows carry the image refusal and omit it when cleared")
unittest
{
	import std.json : parseJSON;

	auto fixture = new TaskListFixture;
	fixture.tasks[1] = TaskData(1, "main", "/repo");
	enum reason = "The current model does not support image input";
	fixture.imageRefusals[1] = reason;

	auto rows = fixture.list.buildCurrentTaskListRows([1], null);
	assert(rows[0].image_input_unavailable == reason);
	fixture.list.broadcastTaskUpdate(1);
	assert(fixture.frames[0].json["task"]["image_input_unavailable"].str == reason);

	fixture.imageRefusals.remove(1);
	fixture.list.broadcastTaskUpdate(1);
	assert("image_input_unavailable" !in fixture.frames[1].json["task"]);
}

@("Task snapshot collection defers single and batch updates")
unittest
{
	auto fixture = new TaskListFixture;
	fixture.tasks[1] = TaskData(1, "main", "/repo");
	fixture.tasks[2] = TaskData(2, "main", "/repo");
	fixture.tasks[3] = TaskData(3, "main", "/repo");
	fixture.tasks[4] = TaskData(4, "main", "/repo");
	auto list = fixture.list;

	auto snapshots = list.collectTaskUpdates({
		list.broadcastTaskUpdate(1);
		list.broadcastTaskUpdate(2);
		assert(fixture.frames.length == 0);

		list.broadcastTaskUpdates([3, 4]);
		assert(fixture.frames.length == 0);
	});
	assert(snapshots == [1: true, 2: true, 3: true, 4: true]);
	list.broadcastTaskUpdates([3, 4]);
	assert(fixture.frames.length == 2);
	fixture.taskUpdate(0, 3);
	fixture.taskUpdate(1, 4);

	list.broadcastTaskUpdate(1);
	assert(fixture.frames.length == 3);
	fixture.taskUpdate(2, 1);
}

version (unittest) private void assertImportWorkspace(JSONValue task, string workspace)
{
	auto workspaces = task["import_workspaces"].array;
	assert(workspaces.length == 1 && workspaces[0].str == workspace);
}

@("Task list publishes changes to cached import availability and clears obsolete entries")
unittest
{
	auto fixture = new TaskListFixture;
	fixture.tasks[1] = TaskData(1, "main", "/repo");
	fixture.tasks[2] = TaskData(2, "independent", "/independent-repo");
	auto task = &fixture.tasks[1];
	task.status = TaskStatus.importable;
	fixture.tasks[2].status = TaskStatus.importable;
	fixture.availability[1] = TaskLaunchAvailability(
		importDestinations: Nullable!(string[])(["main"]));
	fixture.availability[2] = TaskLaunchAvailability(
		importDestinations: Nullable!(string[])(["independent"]));
	auto list = fixture.list;

	list.broadcastTaskUpdate(2);
	assert(fixture.frames.length == 1);
	fixture.taskUpdate(0, 2);
	assertImportWorkspace(fixture.frames[0].json["details"], "independent");
	assert(*list.publishedAvailability(2) == fixture.availability[2]);

	list.publishAvailabilityChange(*task, fixture.availability[1]);
	assert(fixture.frames.length == 1);
	assert(list.publishedAvailability(1) is null);

	list.broadcastTaskUpdate(1);
	assert(fixture.frames.length == 2);
	fixture.taskUpdate(1, 1);
	assertImportWorkspace(fixture.frames[1].json["details"], "main");
	assert(*list.publishedAvailability(1) == fixture.availability[1]);

	list.publishAvailabilityChange(*task, fixture.availability[1]);
	assert(fixture.frames.length == 2);

	fixture.availability[1].importDestinations = ["other"];
	list.publishAvailabilityChange(*task, fixture.availability[1]);
	assert(fixture.frames.length == 3);
	fixture.taskUpdate(2, 1);
	assertImportWorkspace(fixture.frames[2].json["details"], "other");
	assert(*list.publishedAvailability(1) == fixture.availability[1]);
	assert(*list.publishedAvailability(2) == fixture.availability[2]);

	task.status = TaskStatus.pending;
	fixture.availability[1] = TaskLaunchAvailability.init;
	list.broadcastTaskUpdate(1);
	assert(fixture.frames.length == 4);
	auto pending = fixture.taskUpdate(3, 1);
	assert(pending["status"].str == "pending");
	assert("import_workspaces" !in fixture.frames[3].json["details"].object);
	assert(list.publishedAvailability(1) is null);
	assert(*list.publishedAvailability(2) == fixture.availability[2]);

	task.status = TaskStatus.importable;
	fixture.availability[1].importDestinations = ["reopened"];
	list.broadcastTaskUpdate(1);
	assert(fixture.frames.length == 5);
	fixture.taskUpdate(4, 1);
	assertImportWorkspace(fixture.frames[4].json["details"], "reopened");
	assert(*list.publishedAvailability(1) == fixture.availability[1]);

	list.publishTaskDeleted(1);
	assert(list.publishedAvailability(1) is null);
	assert(*list.publishedAvailability(2) == fixture.availability[2]);
	assert(fixture.frames.length == 6);
	auto deleted = fixture.frames[5];
	assert(deleted.excluded is null);
	assert(deleted.json["type"].str == "task_deleted");
	assert(deleted.json["tid"].integer == 1);
}

@("Task list sends import availability details separately for a connecting socket")
unittest
{
	import cydo.foundation.json : jsonParse;
	import std.json : parseJSON;
	import cydo.foundation.client : TestClient;

	auto fixture = new TaskListFixture;
	fixture.tasks[7] = TaskData(7, "main", "/repo");
	fixture.tasks[9] = TaskData(9, "independent", "/independent-repo");
	fixture.tasks[7].status = TaskStatus.importable;
	fixture.tasks[9].status = TaskStatus.importable;
	fixture.availability[7] = TaskLaunchAvailability(
		importDestinations: Nullable!(string[])(["main"]));
	fixture.availability[9] = TaskLaunchAvailability(
		importDestinations: Nullable!(string[])(["independent"]));
	auto list = fixture.list;
	auto connectingSocket = new TestClient;
	scope (exit) connectingSocket.disconnect();

	auto pipeline = list.createHistoryPipeline(HistoryEventPipelineHost(
		sendTo: (Client socket, Data data) => (cast(TestClient) socket).sendForTest(data),
	));

	void assertRows(string[long] expectedWorkspaces)
	{
		auto rows = list.buildCurrentTaskListRows([7, 9], connectingSocket);
		assert(rows.length == expectedWorkspaces.length);
		foreach (ref row; rows)
		{
			assert(row.status == TaskStatus.importable && !row.browse_only);
			pipeline.host_.sendTaskDetails(connectingSocket, row.tid);
			auto frame = parseJSON(connectingSocket.sent[$ - 1]);
			assert(frame["type"].str == "task_details" && frame["tid"].integer == row.tid);
			assertImportWorkspace(frame["details"], expectedWorkspaces[row.tid]);
			expectedWorkspaces.remove(row.tid);
		}
		assert(expectedWorkspaces.length == 0);
	}

	assertRows([7: "main", 9: "independent"]);
	assert(*list.publishedAvailability(7) == fixture.availability[7]);
	assert(*list.publishedAvailability(9) == fixture.availability[9]);
	assert(fixture.frames.length == 0);

	fixture.availability[7].importDestinations = ["other"];
	assertRows([7: "other", 9: "independent"]);
	assert(fixture.frames.length == 1);
	fixture.taskUpdate(0, 7, connectingSocket);
	assertImportWorkspace(fixture.frames[0].json["details"], "other");
	assert(*list.publishedAvailability(7) == fixture.availability[7]);
	assert(*list.publishedAvailability(9) == fixture.availability[9]);

	assertRows([7: "other", 9: "independent"]);
	assert(fixture.frames.length == 1);

	fixture.capabilities[7] = TaskCapabilities(send: true);
	fixture.capabilities[9] = TaskCapabilities(promote: true);
	foreach (tid, capabilities; fixture.capabilities)
	{
		auto message = TaskCreatedMessage("task_created", tid);
		message.capabilities = TaskCapabilities(manage: true);
		auto created = jsonParse!TaskCreatedMessage(list.encodeTaskCreated(message));
		message.capabilities = capabilities;
		assert(created == message);
	}
}
