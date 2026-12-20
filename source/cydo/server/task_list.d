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
import cydo.protocol : TaskCapabilities, TaskCreatedMessage,
	TaskCatalogRow, TaskDetails, TaskDetailsMessage, TaskStatus;
import cydo.web.catalog_publisher : CatalogPublisher, CatalogPublisherHost;
public import cydo.web.catalog_store : TaskLaunchAvailability;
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

struct TaskListHost
{
	TaskData* delegate(int tid) getTask;
	void delegate(scope void delegate(ref TaskData td)) forEachTask;
	AgentSession delegate(int tid) sessionForTask;
	bool delegate(int tid, out string killScope, bool permitsStop) taskCanKill;
	string delegate(const TaskData* td) pauseUnavailable;
	string delegate(ref TaskData td, AgentSession liveSession) imageInputUnavailable;
	int[] delegate(int tid) dependents;
	void delegate(int tid) prepareTask;
	string delegate(const TaskData* td) tryEffectiveCwd;
	TaskCapabilities delegate(ref TaskData td, Agent* resolved, Agent* runtime) capabilities;
	string delegate(int tid) usageAgent;
	string delegate(int tid) usageModel;
	long delegate() draftImageSequence;
	NativeSessionOwners delegate() snapshotImportOfferOwners;
	TaskLaunchAvailability delegate(ref const TaskData td, bool logRefusals,
		scope const(NativeSessionOwners)* owners) launchAvailability;
	void delegate(string payload) broadcast;
}

final class TaskList
{
	private TaskListHost host;
	CatalogPublisher publisher;
	private TaskListBootstrap[Client] bootstraps;
	version (unittest) void delegate() onBuildTaskListRows;

	this(TaskListHost host)
	{
		this.host = host;
	}

	void seed(ClientHub hub)
	{
		import core.time : MonoTime;
		import std.logger : infof;

		auto started = MonoTime.currTime;
		auto seeded = new CatalogPublisher(CatalogPublisherHost(
			getTask: host.getTask,
			row: &currentCatalogRow,
			batchAvailability: (size_t importOffers) {
				Nullable!NativeSessionOwners owners;
				if (importOffers > 1)
					owners = host.snapshotImportOfferOwners();
				return (ref const TaskData task) =>
					host.launchAvailability(task, false, owners.isNull ? null : &owners.get());
			},
			dependents: host.dependents,
			childCountOf: &countTaskListChildrenOf,
			allChildCounts: () => countTaskListChildren(captureTaskListScopes()),
			details: &currentTaskDetails,
			prepareTask: (int tid) {
				version (unittest)
				{
					import cydo.domain.tasks.model : withTestProcessQueue;
					withTestProcessQueue(host.getTask(tid));
				}
				if (host.prepareTask)
					host.prepareTask(tid);
			},
			draftImagesSeq: host.draftImageSequence,
			visibleTids: () {
				int[] tids;
				host.forEachTask((ref TaskData task) {
					if (!task.catalogPending)
						tids ~= task.tid;
				});
				return tids;
			},
			hub: hub,
		));
		import cydo.foundation.server_epoch : serverEpoch;
		seeded.seed(serverEpoch());
		publisher = seeded;
		hub.beforeSend = &publisher.flush;
		version (unittest)
			hub.beforeFakeSend = { assert(!publisher.hasPending); };
		infof("catalog seed rows=%d elapsed_us=%d",
			captureTaskListScopes().length, (MonoTime.currTime - started).total!"usecs");
	}

	void catalogChanged(int tid)
	{
		if (publisher)
			publisher.taskChanged(tid);
	}

	void markDiscoveryImportOffers()
	{
		// Diagnose eligibility on discovery observations, without repeating
		// the reasons on every task snapshot or client connection.
		auto owners = host.snapshotImportOfferOwners();
		host.forEachTask((ref TaskData task) {
			if (task.status == TaskStatus.importable)
			{
				host.launchAvailability(task, true, &owners);
				catalogChanged(task.tid);
			}
		});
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
			if (!td.catalogPending && countsAsTaskListChild(parent,
				TaskListScope(td.tid, td.parentTid, td.workspace, td.projectPath)))
				count++;
		});
		return count;
	}

	TaskListScope[] captureTaskListScopes()
	{
		TaskListScope[] scopes;
		host.forEachTask((ref TaskData td) {
			if (!td.catalogPending)
				scopes ~= TaskListScope(td.tid, td.parentTid, td.workspace, td.projectPath);
		});
		return scopes;
	}

	void startBootstrap(Client ws, int focusTid, ClientHub hub, void delegate(Client, int) pushHistory)
	{
		auto bootstrap = new TaskListBootstrap(ws, focusTid, hub, &captureTaskListPlacements,
			&buildStoredTaskListRows, host.draftImageSequence, { bootstraps.remove(ws); },
			() => publisher.rev, publisher.epoch, pushHistory);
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
			if (td.catalogPending)
				return;
			auto session = host.sessionForTask(td.tid);
			placements ~= TaskListPlacement(td.tid, td.parentTid,
				td.archiving ? td.archivingTo : td.archived, cast(string) td.status,
				session !is null && session.alive, td.resource.isVirtual);
		});
		return placements;
	}

	private TaskCatalogRow[] buildStoredTaskListRows(int[] tids, Client connectingSocket)
	{
		version (unittest)
			if (onBuildTaskListRows)
				onBuildTaskListRows();
		foreach (tid; tids)
			if (host.getTask(tid).status == TaskStatus.importable)
				publisher.taskChanged(tid);
		return publisher.rowsForBootstrap(tids);
	}

	version (unittest) TaskCatalogRow[] buildCurrentTaskListRows(int[] tids, Client connectingSocket)
	{
		foreach (tid; tids)
			if (host.getTask(tid).status == TaskStatus.importable)
				publisher.taskChanged(tid);
		publisher.flush();
		auto childCounts = countTaskListChildren(captureTaskListScopes());
		auto owners = host.snapshotImportOfferOwners();
		TaskCatalogRow[] entries;
		foreach (tid; tids)
		{
			auto td = host.getTask(tid);
			auto row = currentCatalogRow(*td, host.launchAvailability(*td, false, &owners));
			row.childCount = childCounts[tid];
			entries ~= row;
		}
		return entries;
	}

	void openAttentionFeed(ClientHub hub, Client ws)
	{
		.openAttentionFeed(hub, ws, publisher.attentionTids());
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

	private TaskCatalogRow currentCatalogRow(ref TaskData td, const TaskLaunchAvailability availability)
	{
		auto session = host.sessionForTask(td.tid);
		string killScope;
		Agent agent;
		auto caps = host.capabilities(td, &agent, null);
		auto canKill = host.taskCanKill(td.tid, killScope, caps.stop);
		const alive = session !is null && session.alive;
		return buildCatalogRow(td, 0, alive, host.tryEffectiveCwd(&td),
			availability.browseOnly, caps, canKill, host.usageAgent(td.tid), host.usageModel(td.tid),
			agent is null ? null : to!string(agent.driver), host.imageInputUnavailable(td, alive ? session : null));
	}

	private TaskDetails currentTaskDetails(ref TaskData td, TaskLaunchAvailability availability)
	{
		Agent runtimeAgent;
		auto caps = host.capabilities(td, null, &runtimeAgent);
		string killScope;
		host.taskCanKill(td.tid, killScope, caps.stop);
		auto session = host.sessionForTask(td.tid);
		return buildTaskDetails(td,
			availability.importDestinations, availability.importUnavailableReason,
			runtimeAgent is null ? null : to!string(runtimeAgent.driver), host.pauseUnavailable(&td),
			killScope, snapshotInputState(session), session !is null && td.sessionEndPending);
	}

	HistoryEventPipeline createHistoryPipeline(HistoryEventPipelineHost pipelineHost)
	{
		auto send = pipelineHost.sendTo;
		pipelineHost.sendTaskDetails = (Client client, int tid) {
			send(client, Data(toJson(TaskDetailsMessage("task_details", tid,
				publisher.detailsFor(tid))).representation));
		};
		return new HistoryEventPipeline(pipelineHost);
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

version (unittest) private final class TaskListFixture
{
	import cydo.domain.tasks.model : TaskTable;
	import cydo.foundation.client : TestClient;

	TaskTable tasks;
	TaskLaunchAvailability[int] availability;
	TaskCapabilities[int] capabilities;
	string[int] imageRefusals;
	ClientHub hub;
	TestClient socket;
	TaskList list;

	this()
	{
		hub = new ClientHub;
		socket = new TestClient;
		hub.add(socket);
		list = new TaskList(TaskListHost(
			getTask: tid => tid in tasks,
			forEachTask: (scope void delegate(ref TaskData) visit) {
				foreach (ref task; tasks)
					visit(task);
			},
			sessionForTask: (int) => null,
			taskCanKill: (int, out string, bool) => false,
			pauseUnavailable: (const TaskData*) => cast(string) null,
			imageInputUnavailable: (ref TaskData task, AgentSession) => imageRefusals.get(task.tid, null),
			tryEffectiveCwd: (const TaskData* task) => task.projectPath,
			capabilities: (ref TaskData task, Agent*, Agent*) =>
				capabilities.get(task.tid, TaskCapabilities.init),
			usageAgent: (int) => cast(string) null,
			usageModel: (int) => cast(string) null,
			draftImageSequence: () => 0L,
			snapshotImportOfferOwners: () => NativeSessionOwners.init,
			launchAvailability: (ref const TaskData task, bool, scope const(NativeSessionOwners)*) =>
				availability.get(task.tid, TaskLaunchAvailability.init),
			broadcast: &hub.broadcast,
		));
	}

	void seed()
	{
		list.seed(hub);
		tasks.bindObserver(list.publisher);
	}
}

@("Catalog updates carry image refusal in the row and clear it")
unittest
{
	import cydo.foundation.json : jsonParse;
	import cydo.protocol : TaskCatalogUpdatedMessage;

	auto fixture = new TaskListFixture;
	fixture.tasks[1] = TaskData(1, "main", "/repo");
	fixture.seed();
	assert(fixture.list.buildCurrentTaskListRows([1], fixture.socket)[0].image_input_unavailable is null);
	enum reason = "The current model does not support image input";
	fixture.imageRefusals[1] = reason;
	fixture.list.catalogChanged(1);
	fixture.list.publisher.flush();
	assert(jsonParse!TaskCatalogUpdatedMessage(fixture.socket.sent[0]).task.image_input_unavailable == reason);

	fixture.imageRefusals.remove(1);
	fixture.list.catalogChanged(1);
	fixture.list.publisher.flush();
	assert(jsonParse!TaskCatalogUpdatedMessage(fixture.socket.sent[1]).task.image_input_unavailable is null);
}

@("Task list child counts agree across bootstrap and incremental publication")
unittest
{
	import cydo.foundation.json : jsonParse;
	import cydo.protocol : TaskCatalogUpdatedMessage, TaskUpdatedMessage;

	auto fixture = new TaskListFixture;
	foreach (tid; 1 .. 9)
		fixture.tasks[tid] = TaskData(tid, "main", "/repo");
	fixture.tasks[2].parentTid = 1;
	fixture.tasks[3].parentTid = 2;
	fixture.tasks[4].parentTid = 1;
	fixture.tasks[4].workspace = "other";
	fixture.tasks[5].parentTid = 1;
	fixture.tasks[5].projectPath = "/other-project";
	fixture.tasks[6].projectPath = "";
	fixture.tasks[7].parentTid = 6;
	fixture.tasks[7].projectPath = "";
	fixture.tasks[8].parentTid = 1;
	fixture.seed();

	auto expectedCounts = [1: 2, 2: 1, 3: 0, 4: 0, 5: 0, 6: 0, 7: 0, 8: 0];
	auto rows = fixture.list.buildCurrentTaskListRows(fixture.tasks.keys, fixture.socket);
	assert(rows.length == expectedCounts.length);
	foreach (row; rows)
	{
		assert(row.childCount == expectedCounts[row.tid]);
		assert(fixture.list.countTaskListChildrenOf(row.tid) == expectedCounts[row.tid]);
	}
	fixture.tasks[1].title = "First";
	fixture.tasks[2].title = "Second";
	fixture.list.publisher.flush();
	assert(fixture.socket.sent.length == 2);
	foreach (frame; fixture.socket.sent)
	{
		auto update = jsonParse!TaskCatalogUpdatedMessage(frame);
		assert(update.type == "task_catalog_updated");
		assert(update.task.childCount == expectedCounts[update.task.tid]);
	}
}

@("Task list publishes import availability and sends details to a connecting client")
unittest
{
	import cydo.foundation.json : jsonParse;
	import cydo.foundation.client : TestClient;
	import cydo.protocol : TaskDeletedMessage, TaskUpdatedMessage;

	auto fixture = new TaskListFixture;
	foreach (tid, workspace; [7: "main", 9: "independent"])
	{
		fixture.tasks[tid] = TaskData(tid, workspace, "/repo");
		fixture.tasks[tid].status = TaskStatus.importable;
		fixture.availability[tid] = TaskLaunchAvailability(
			importDestinations: Nullable!(string[])([workspace]));
	}
	fixture.seed();
	auto list = fixture.list;
	auto connectingSocket = new TestClient;
	fixture.hub.add(connectingSocket);

	void readDetails(int tid, string workspace)
	{
		assert(list.publisher.detailsFor(tid).import_workspaces.get == [workspace]);
	}
	auto rows = list.buildCurrentTaskListRows([7, 9], connectingSocket);
	assert(rows.length == 2 && !rows[0].browse_only && !rows[1].browse_only);
	readDetails(7, "main");
	readDetails(9, "independent");
	assert(fixture.socket.sent.length == 0);

	fixture.availability[7].importDestinations = ["other"];
	list.buildCurrentTaskListRows([7, 9], connectingSocket);
	assert(fixture.socket.sent.length == 1);
	auto update = jsonParse!TaskUpdatedMessage(fixture.socket.sent[0]);
	assert(update.type == "task_updated" && update.task.tid == 7);
	assert(update.details.import_workspaces.get == ["other"]);
	assert(connectingSocket.sent == fixture.socket.sent);
	readDetails(7, "other");

	fixture.availability[7] = TaskLaunchAvailability.init;
	fixture.tasks[7].status = TaskStatus.pending;
	list.publisher.flush();
	assert(fixture.socket.sent.length == 2);
	auto pending = jsonParse!TaskUpdatedMessage(fixture.socket.sent[1]);
	assert(pending.task.status == TaskStatus.pending && pending.details.import_workspaces.isNull);

	fixture.tasks.remove(7);
	list.publisher.flush();
	assert(fixture.socket.sent.length == 3);
	auto deleted = jsonParse!TaskDeletedMessage(fixture.socket.sent[2]);
	assert(deleted.type == "task_deleted" && deleted.tid == 7);
	readDetails(9, "independent");

	fixture.capabilities[9] = TaskCapabilities(promote: true);
	auto message = TaskCreatedMessage("task_created", 9);
	auto created = jsonParse!TaskCreatedMessage(list.encodeTaskCreated(message));
	assert(created.capabilities == fixture.capabilities[9]);
}
