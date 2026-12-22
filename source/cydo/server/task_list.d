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
import cydo.protocol : CatalogConnect, CatalogKey, CatalogKeyMessage, TaskActionRefusals, TaskCreatedMessage, TaskLiveModel,
	TaskCatalogRow, TaskDetails, TaskDetailsMessage, TaskStatus;
import cydo.web.catalog_publisher : CatalogPublisher, CatalogPublisherHost;
public import cydo.web.catalog_store : TaskLaunchAvailability;
import cydo.web.catalog_store : CatalogStore;
import cydo.server.attention_feed : attentionProjectFor, openAttentionFeed;
import cydo.runtime.config : WorkspaceConfig;
import cydo.web.client_hub : ClientHub;
import cydo.web.task_list_bootstrap : TaskListBootstrap;
import cydo.web.snapshots : buildCatalogRow, buildTaskDetails, buildTasksList, taskListFocusClosure, TaskListPlacement;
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
	const(WorkspaceConfig)[] delegate() configuredWorkspaces;
	TaskData* delegate(int tid) getTask;
	void delegate(scope void delegate(ref TaskData td)) forEachTask;
	AgentSession delegate(int tid, Nullable!TaskLiveModel* liveModel) sessionForTask;
	bool delegate(int tid, out string killScope, bool permitsStop) taskCanKill;
	string delegate(ref TaskData td, AgentSession liveSession) imageInputUnavailable;
	int[] delegate(int tid) dependents;
	void delegate(int tid) prepareTask;
	string delegate(const TaskData* td) tryEffectiveCwd;
	TaskActionRefusals delegate(ref TaskData td, Agent* resolved, Agent* runtime, bool* killAllowed) actionRefusals;
	string delegate(int tid) usageAgent;
	string delegate(int tid) usageModel;
	long delegate() draftImageSequence;
	NativeSessionOwners delegate() snapshotImportOfferOwners;
	TaskLaunchAvailability delegate(ref const TaskData td, bool logRefusals,
		scope const(NativeSessionOwners)* owners) launchAvailability;
	void delegate(string payload) broadcast;
	void delegate(int tid) taskChanged;
}

final class TaskList
{
	private TaskListHost host;
	CatalogPublisher publisher;
	private TaskListBootstrap[Client] bootstraps;
	version (unittest) void delegate() onBuildTaskListRows;
	version (unittest) size_t tombstoneCapForTest = 65_536;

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
			projectName: (ref const TaskData task) => attentionProjectFor(task, host.configuredWorkspaces()),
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
			taskChanged: host.taskChanged,
		));
		import cydo.foundation.server_epoch : serverEpoch;
		version (unittest) seeded.tombstoneCapForTest = tombstoneCapForTest;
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

	void catalogChangedAll()
	{
		if (publisher)
			publisher.taskChangedAll();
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

	/// Sends the catalog key before the socket can receive any catalog frame.
	void joinClient(Client ws, ClientHub hub, CatalogKey key)
	{
		hub.reply(ws, Data(toJson(CatalogKeyMessage("catalog_key", key.keyId, key.key)).representation));
		hub.add(ws);
	}

	void startBootstrap(Client ws, int focusTid, ClientHub hub, void delegate(Client, int) pushHistory,
		CatalogConnect catalog)
	{
		import core.time : MonoTime;
		import std.logger : infof;

		auto bootstrap = new TaskListBootstrap(ws, focusTid, hub, &captureTaskListPlacements,
			&buildStoredTaskListRows, host.draftImageSequence, { bootstraps.remove(ws); },
			() => publisher.rev, publisher.epoch, pushHistory);
		bootstraps[ws] = bootstrap;
		if (!catalog.base.isNull && catalog.offeredKeyId.length && catalog.offeredKeyId != catalog.key.keyId)
			infof("task-list-resume refused=key base=%d", catalog.base.get.rev);
		else if (!catalog.base.isNull)
		{
			auto buildStart = MonoTime.currTime;
			auto base = catalog.base.get;
			auto changes = publisher.changesSince(base.epoch, base.rev);
			if (changes.refusal == CatalogStore.Refusal.none)
			{
				auto closure = taskListFocusClosure(focusTid,
					(int tid) {
						auto task = host.getTask(tid);
						return task && !task.catalogPending ? task.parentTid : -1;
					},
					(int tid) {
						int[] children;
						host.forEachTask((ref TaskData child) {
							if (!child.catalogPending && child.parentTid == tid)
								children ~= child.tid;
						});
						return children;
					});
				foreach (tid; changes.changed)
					closure.remove(tid);
				auto rows = publisher.rowsForResume(changes.changed ~ closure.keys);
				bootstrap.resume(base.rev, changes.rev, changes.deleted, rows, buildStart, {
					host.forEachTask((ref TaskData task) {
						if (!task.catalogPending && task.status == TaskStatus.importable)
							publisher.taskChanged(task.tid);
					});
					publisher.flush();
				});
				return;
			}
			infof("task-list-resume refused=%s base=%d", changes.refusal, base.rev);
		}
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
			auto session = host.sessionForTask(td.tid, null);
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
		.openAttentionFeed(hub, ws, publisher.attentionSnapshot());
	}

	string encodeTaskCreated(TaskCreatedMessage message)
	{
		message.action_refusals = host.actionRefusals(*host.getTask(message.tid), null, null, null);
		return toJson(message);
	}

	void broadcastTaskCreated(TaskCreatedMessage message)
	{
		host.broadcast(encodeTaskCreated(message));
	}

	private TaskCatalogRow currentCatalogRow(ref TaskData td, const TaskLaunchAvailability availability)
	{
		Nullable!TaskLiveModel liveModel;
		auto session = host.sessionForTask(td.tid, &liveModel);
		string killScope;
		Agent agent;
		bool killAllowed = true;
		auto caps = host.actionRefusals(td, &agent, null, &killAllowed);
		auto canKill = host.taskCanKill(td.tid, killScope, killAllowed);
		const alive = session !is null && session.alive;
		return buildCatalogRow(td, 0, alive, host.tryEffectiveCwd(&td),
			availability.browseOnly, Nullable!TaskActionRefusals(caps), canKill, host.usageAgent(td.tid), host.usageModel(td.tid),
			agent is null ? null : to!string(agent.driver), host.imageInputUnavailable(td, alive ? session : null),
			liveModel);
	}

	private TaskDetails currentTaskDetails(ref TaskData td, TaskLaunchAvailability availability)
	{
		Agent runtimeAgent;
		bool killAllowed = true;
		host.actionRefusals(td, null, &runtimeAgent, &killAllowed);
		string killScope;
		host.taskCanKill(td.tid, killScope, killAllowed);
		auto session = host.sessionForTask(td.tid, null);
		return buildTaskDetails(td,
			availability.importDestinations, availability.importUnavailableReason,
			runtimeAgent is null ? null : to!string(runtimeAgent.driver),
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
	import cydo.protocol : CatalogBase, CatalogKey;
	import cydo.domain.tasks.model : TaskTable;
	import cydo.foundation.client : TestClient;
	import std.file : exists;

	TaskTable tasks;
	TaskLaunchAvailability[int] availability;
	string[int] importHistoryPaths;
	long draftImageSequence;
	TaskActionRefusals[int] actionRefusals;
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
			configuredWorkspaces: () => cast(const(WorkspaceConfig)[]) null,
			getTask: tid => tid in tasks,
			forEachTask: (scope void delegate(ref TaskData) visit) {
				foreach (ref task; tasks)
					visit(task);
			},
			sessionForTask: (int, Nullable!TaskLiveModel*) => null,
			taskCanKill: (int, out string, bool) => false,
			imageInputUnavailable: (ref TaskData task, AgentSession) => imageRefusals.get(task.tid, null),
			tryEffectiveCwd: (const TaskData* task) => task.projectPath,
			actionRefusals: (ref TaskData task, Agent*, Agent*, bool*) =>
				actionRefusals.get(task.tid, TaskActionRefusals.init),
			usageAgent: (int) => cast(string) null,
			usageModel: (int) => cast(string) null,
			draftImageSequence: () => draftImageSequence,
			snapshotImportOfferOwners: () => NativeSessionOwners.init,
			launchAvailability: (ref const TaskData task, bool, scope const(NativeSessionOwners)*) {
				if (auto path = task.tid in importHistoryPaths)
					if (!exists(*path))
						return TaskLaunchAvailability(importDestinations: Nullable!(string[])(null));
				return availability.get(task.tid, TaskLaunchAvailability.init);
			},
			broadcast: &hub.broadcast,
		));
	}

	void seed()
	{
		list.seed(hub);
		tasks.bindObserver(list.publisher);
	}

	static CatalogConnect connect(CatalogBase base)
	{
		return CatalogConnect(Nullable!CatalogBase(base));
	}

	// Match the App's status reply and the join that follows it.
	TestClient join(CatalogKey key = CatalogKey.init)
	{
		import ae.net.asockets : DisconnectType;
		auto client = new TestClient;
		hub.reply(client, Data(`{"type":"server_status"}`.representation));
		list.joinClient(client, hub, key);
		client.handleDisconnect = (string, DisconnectType) {
			hub.remove(client);
			list.cancelBootstrap(client);
		};
		return client;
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

	fixture.actionRefusals[9] = TaskActionRefusals(manage: Nullable!string("Refused manage"));
	auto message = TaskCreatedMessage("task_created", 9);
	auto created = jsonParse!TaskCreatedMessage(list.encodeTaskCreated(message));
	assert(created.action_refusals == fixture.actionRefusals[9]);
}

@("Catalog resume covers both sides of the socket join in its revision cut")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.json : jsonParse;
	import cydo.protocol : CatalogBase, TaskCatalogUpdatedMessage, TasksResumeMessage;
	import std.algorithm : startsWith;

	auto fixture = new TaskListFixture;
	foreach (tid; 1 .. 4)
		fixture.tasks[tid] = TaskData(tid, "main", "/repo");
	fixture.tasks[3].parentTid = 2;
	fixture.seed();
	fixture.draftImageSequence = 17;
	auto publisher = fixture.list.publisher;
	auto base = CatalogBase(publisher.epoch, publisher.rev);

	fixture.tasks[1].title = "Before server_status";
	auto client = fixture.join();
	assert(client.sent.length == 2 && client.sent[0] == `{"type":"server_status"}`);
	// The key precedes every catalog frame on the socket, pending deltas included.
	assert(client.sent[1].startsWith(`{"type":"catalog_key"`));
	assert(fixture.socket.sent.length == 1);
	auto before = jsonParse!TaskCatalogUpdatedMessage(fixture.socket.sent[0]);
	assert(before.task.tid == 1 && before.task.title == "Before server_status");

	fixture.tasks[2].title = "After join";
	int historyTid;
	fixture.list.startBootstrap(client, 2, fixture.hub, (Client target, int tid) {
		assert(target is client && client.sent.length == 4);
		historyTid = tid;
	}, fixture.connect(base));
	assert(client.sent.length == 4 && historyTid == 2);
	// The resume cut publishes the pending mark.
	auto after = jsonParse!TaskCatalogUpdatedMessage(client.sent[2]);
	assert(after.type == "task_catalog_updated" && after.task.tid == 2);
	assert(after.catalog_rev > before.catalog_rev);
	auto resume = jsonParse!TasksResumeMessage(client.sent[3]);
	assert(resume.type == "tasks_resume" && resume.history_tid == 2);
	assert(resume.catalog_epoch == base.epoch && resume.base_rev == base.rev);
	assert(resume.catalog_rev == after.catalog_rev && resume.draft_images_seq == 17);
	assert(resume.tasks.length == 3 && resume.deleted.length == 0);
	string[int] titles;
	foreach (row; resume.tasks)
	{
		assert(row.tid !in titles && row.childCount == 0);
		titles[row.tid] = row.title;
	}
	assert(titles == [1: "Before server_status", 2: "After join", 3: cast(string) null]);

	fixture.tasks[2].title = "After resume";
	socketManager.loop();
	assert(client.sent.length == 5);
	auto later = jsonParse!TaskCatalogUpdatedMessage(client.sent[4]);
	assert(later.catalog_rev > resume.catalog_rev && later.task.title == "After resume");
}

@("The catalog key precedes the reply and a foreign key ID is refused")
unittest
{
	import cydo.foundation.json : jsonParse;
	import cydo.protocol : CatalogBase, CatalogKey, TasksListMessage, TasksResumeMessage;

	auto fixture = new TaskListFixture;
	fixture.tasks[1] = TaskData(1, "main", "/repo");
	fixture.seed();
	auto publisher = fixture.list.publisher;
	auto base = CatalogBase(publisher.epoch, publisher.rev);
	auto key = CatalogKey("0123456789abcdef", "a2V5");

	foreach (offered; ["", key.keyId, "fedcba9876543210"])
	{
		auto client = fixture.join(key);
		fixture.list.startBootstrap(client, 0, fixture.hub, null,
			CatalogConnect(Nullable!CatalogBase(base), offered, key));
		assert(client.sent[1] == `{"type":"catalog_key","key_id":"0123456789abcdef","key":"a2V5"}`);
		if (offered == "fedcba9876543210")
			assert(jsonParse!TasksListMessage(client.sent[2]).type == "tasks_list");
		else
			assert(jsonParse!TasksResumeMessage(client.sent[2]).type == "tasks_resume");
		client.disconnect();
	}
}

@("A resume observes vanished import availability only while connected")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.json : jsonParse;
	import cydo.protocol : CatalogBase, TasksResumeMessage, TaskUpdatedMessage;
	import cydo.foundation.testing : TestDir;
	import std.file : remove, write;
	import std.path : buildPath;

	foreach (disconnect; [false, true])
	{
		auto fixture = new TaskListFixture;
		fixture.tasks[1] = TaskData(1, "main", "/repo");
		fixture.tasks[1].status = TaskStatus.importable;
		fixture.availability[1] = TaskLaunchAvailability(importDestinations: Nullable!(string[])(["main"]));
		auto dir = TestDir("import-history");
		auto path = buildPath(dir.path, "history.jsonl");
		write(path, "");
		fixture.importHistoryPaths[1] = path;
		fixture.seed();
		auto publisher = fixture.list.publisher;
		auto base = CatalogBase(publisher.epoch, publisher.rev);

		remove(path);
		auto client = fixture.join();
		fixture.list.startBootstrap(client, 0, fixture.hub, null, fixture.connect(base));
		assert(client.sent.length == 3 && fixture.socket.sent.length == 0);
		auto resume = jsonParse!TasksResumeMessage(client.sent[2]);
		assert(resume.type == "tasks_resume" && resume.catalog_rev == base.rev);
		assert(resume.tasks.length == 0 && resume.deleted.length == 0);
		if (disconnect)
			client.disconnect();
		socketManager.loop();

		if (disconnect)
		{
			assert(fixture.socket.sent.length == 0 && client.sent.length == 3);
			assert(publisher.rev == base.rev);
		}
		else
		{
			assert(fixture.socket.sent.length == 1 && client.sent.length == 4);
			assert(client.sent[3] == fixture.socket.sent[0]);
			auto update = jsonParse!TaskUpdatedMessage(client.sent[3]);
			assert(update.type == "task_updated" && update.catalog_rev > resume.catalog_rev);
			assert(update.task.tid == 1 && update.task.browse_only);
			assert(update.details.import_workspaces.get.length == 0);
		}
	}
}

@("Catalog reconnect converges from seeded checkpoints across progressive fallback and drops")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.json : JSONPartial, jsonParse;
	import cydo.protocol : CatalogBase, TaskCatalogUpdatedMessage, TaskDeletedMessage, TasksListMessage,
		TasksResumeMessage, TaskUpdatedMessage;
	import std.algorithm : sort;
	import std.random : Mt19937, uniform;

	@JSONPartial static struct FrameHeader { string type; }
	alias Rows = TaskCatalogRow[int];
	struct Checkpoint
	{
		CatalogBase base;
		Rows rows;
	}
	struct Interrupted
	{
		Checkpoint offered;
		Rows applied;
	}

	auto fixture = new TaskListFixture;
	fixture.list.tombstoneCapForTest = 2;
	int nextTid = 1;
	void create()
	{
		const tid = nextTid++;
		fixture.tasks[tid] = TaskData(tid, "main", "/repo");
	}
	foreach (_; 0 .. 10)
		create();
	fixture.seed();
	auto publisher = fixture.list.publisher;

	void upsert(ref Rows rows, TaskCatalogRow row)
	{
		row.childCount = 0;
		rows[row.tid] = row;
	}

	Rows serverRows()
	{
		Rows rows;
		foreach (row; fixture.list.buildCurrentTaskListRows(fixture.tasks.keys, fixture.socket))
			upsert(rows, row);
		return rows;
	}

	auto epoch = publisher.epoch;
	Checkpoint[] checkpoints = [Checkpoint(CatalogBase(epoch, publisher.rev), serverRows())];
	foreach (tid; 1 .. 4)
	{
		assert(fixture.tasks.remove(tid));
		publisher.flush();
	}

	auto rng = Mt19937(0xA3CADA1);
	size_t[5] mutations;
	void mutate()
	{
		auto tids = fixture.tasks.keys;
		tids.sort();
		const tid = tids[uniform(0, tids.length, rng)];
		const op = tids.length <= 4 ? 0 : uniform(0, 5, rng);
		++mutations[op];
		switch (op)
		{
		case 0: create(); break;
		case 1: fixture.tasks[tid].title = fixture.tasks[tid].title ~ " edit"; break;
		case 2: fixture.tasks[tid].archived = !fixture.tasks[tid].archived; break;
		case 3: assert(fixture.tasks.remove(tid)); break;
		case 4:
			fixture.tasks[tid].status = TaskStatus.importable;
			auto availability = fixture.availability.get(tid, TaskLaunchAvailability.init);
			auto destinations = availability.importDestinations;
			availability.importDestinations = destinations.isNull || destinations.get.length == 0
				? ["main"] : null;
			fixture.availability[tid] = availability;
			fixture.list.catalogChanged(tid);
			break;
		default: assert(0);
		}
	}

	size_t[bool] completions;
	size_t[bool] drops;
	Nullable!Interrupted interrupted;
	foreach (round; 0 .. 48)
	{
		auto checkpointIndex = round < 2 ? 0 : uniform(0, checkpoints.length, rng);
		auto offered = checkpoints[checkpointIndex];
		if (!interrupted.isNull)
			offered = interrupted.get.offered;
		else if (round % 3 == 2)
			offered = Checkpoint(CatalogBase(epoch, publisher.rev), serverRows());
		auto rows = interrupted.isNull ? offered.rows.dup : interrupted.get.applied;
		auto checkpoint = offered.base;
		mutate();
		auto client = fixture.join();
		mutate();
		fixture.list.startBootstrap(client, 0, fixture.hub, null, fixture.connect(offered.base));
		const resumed = jsonParse!FrameHeader(client.sent[$ - 1]).type == "tasks_resume";
		if (round < 2)
			assert(!resumed, "A base below the tombstone floor must get a list");
		if (round % 3 == 2 && interrupted.isNull)
			assert(resumed, "A fresh checkpoint must be accepted");

		bool[int] listed;
		bool complete;
		long revision;
		size_t packets;
		size_t cursor = 1; // server_status
		void consume(size_t end)
		{
			for (; cursor < end; ++cursor)
			{
				auto frame = client.sent[cursor];
				void delta(long rev)
				{
					assert(rev > revision, frame);
					revision = rev;
					if (complete) checkpoint.rev = rev;
				}

				switch (jsonParse!FrameHeader(frame).type)
				{
				case "catalog_key":
					assert(cursor == 1, "The key must precede every catalog frame");
					break;
				case "task_catalog_updated":
					auto update = jsonParse!TaskCatalogUpdatedMessage(frame);
					delta(update.catalog_rev);
					upsert(rows, update.task);
					break;
				case "task_updated":
					auto update = jsonParse!TaskUpdatedMessage(frame);
					delta(update.catalog_rev);
					upsert(rows, update.task);
					break;
				case "task_deleted":
					auto deletion = jsonParse!TaskDeletedMessage(frame);
					delta(deletion.catalog_rev);
					rows.remove(deletion.tid);
					break;
				case "tasks_list":
					auto packet = jsonParse!TasksListMessage(frame);
					assert(!complete && !resumed);
					++packets;
					foreach (row; packet.tasks)
					{
						listed[row.tid] = true;
						upsert(rows, row);
					}
					if (packet.complete)
					{
						assert(packets > 1 && packet.catalog_epoch == epoch);
						assert(packet.catalog_rev.get >= revision);
						revision = packet.catalog_rev.get;
						foreach (tid; rows.keys)
							if (tid !in listed) rows.remove(tid);
						checkpoint = CatalogBase(epoch, revision);
						complete = true;
					}
					break;
				case "tasks_resume":
					auto reply = jsonParse!TasksResumeMessage(frame);
					assert(resumed && !complete && reply.catalog_epoch == offered.base.epoch);
					assert(reply.base_rev == offered.base.rev && reply.catalog_rev >= revision);
					// The resume must suffice when replayed directly onto the offered checkpoint.
					auto replay = offered.rows.dup;
					foreach (tid; reply.deleted)
					{
						rows.remove(tid);
						replay.remove(tid);
					}
					foreach (row; reply.tasks)
					{
						assert(row.childCount == 0);
						upsert(rows, row);
						upsert(replay, row);
					}
					assert(rows == replay, "Resume does not cover the pre-reply deltas");
					revision = reply.catalog_rev;
					checkpoint = CatalogBase(epoch, revision);
					complete = true;
					break;
				default:
					assert(0, frame);
				}
			}
		}

		if (round % 7 == 0 || round == 2)
		{
			const sent = client.sent.length;
			// A refused list has already sent a non-final packet. Always
			// apply it on the first drop, and sample prefixes thereafter.
			const end = round == 0 ? sent : uniform(cursor, sent + 1, rng);
			consume(end);
			if (!complete)
				assert(checkpoint == offered.base, "Partial bootstrap advanced the checkpoint");
			if (round == 0)
				assert(!complete && packets == 1, "Expected an interrupted refused list");
			interrupted = Interrupted(complete ? Checkpoint(checkpoint, rows.dup) : offered, rows);
			client.disconnect();
			mutate();
			socketManager.loop();
			assert(client.sent.length == sent);
			++drops[resumed];
			continue;
		}

		interrupted.nullify();
		mutate(); // Run after the reply, between list packets on refusal.
		socketManager.loop();
		consume(client.sent.length);
		assert(complete && revision == publisher.rev, "Incomplete reconnect at round " ~ round.to!string);
		assert(rows == serverRows(), "Catalog mismatch at reconnect round " ~ round.to!string);
		checkpoints ~= Checkpoint(CatalogBase(epoch, revision), rows.dup);
		++completions[resumed];

		mutate();
		publisher.flush();
		consume(client.sent.length);
		assert(revision == publisher.rev && rows == serverRows(), "Catalog diverged after reconnect");
		client.disconnect();
	}
	assert(completions.length == 2 && drops.length == 2);
	foreach (count; mutations)
		assert(count > 0);
}
