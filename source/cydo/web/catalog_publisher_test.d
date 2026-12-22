module cydo.web.catalog_publisher_test;

version (unittest):

import core.exception : AssertError;
import std.algorithm : startsWith;
import std.exception : assertThrown, collectException;
import std.string : representation;
import std.typecons : Nullable;

import ae.sys.data : Data;
import cydo.foundation.json : jsonParse, toJson;

import cydo.agent.contract : TaskResource;
import cydo.domain.tasks.model : TaskData, TaskTable;
import cydo.foundation.client : Client, TestClient;
import cydo.foundation.observed : Observed;
import cydo.foundation.testing : drainNextTicks, drainNextTicksAndDueTimers;
import cydo.protocol : AttentionEntry, AttentionProject, ImportUnavailableReason, TaskResourceKind, AttentionSnapshotMessage, TaskAttentionMessage, TaskCatalogUpdatedMessage,
	TaskDeletedMessage, TasksListMessage, TaskStatus, TaskUpdatedMessage;
import cydo.protocol.fingerprint : serverProtocolFingerprint;
import cydo.web.catalog_publisher : CatalogPublisher, CatalogPublisherHost;
import cydo.web.catalog_store : TaskLaunchAvailability;
import cydo.web.client_hub : ClientHub;
import cydo.web.snapshots : TaskListPlacement, buildCatalogRow, buildTaskDetails;
import cydo.web.task_list_bootstrap : TaskListBootstrap;

private final class Fixture
{
	TaskTable tasks;
	TestClient socket;
	TestClient attention;
	ClientHub hub;
	CatalogPublisher publisher;
	TaskLaunchAvailability offer;
	string driver = "codex";
	Observed!bool alive;
	Observed!bool canKill;
	bool rawAlive;
	bool resourceChild;
	int[] preparedTids;

	this(bool importable = false)
	{
		tasks[1] = TaskData(1, "local", "/project");
		tasks[2] = TaskData(2, "local", "/project");
		tasks[1].status = TaskStatus.active;
		tasks[2].status = importable ? TaskStatus.importable : TaskStatus.active;
		if (importable)
			tasks[2].parentTid = 1;
		alive = importable;
		offer.importDestinations = Nullable!(string[])(["local"]);

		socket = new TestClient;
		attention = new TestClient;
		hub = new ClientHub;
		hub.add(socket);
		hub.addAttention(attention);
		publisher = new CatalogPublisher(CatalogPublisherHost(
			getTask: (int tid) => tid in tasks,
			row: (ref TaskData task, const TaskLaunchAvailability availability) {
				return buildCatalogRow(task, 0, task.tid == 1 && (alive || rawAlive),
					task.projectPath, availability.browseOnly, canKill: task.tid == 1 && canKill);
			},
			batchAvailability: (size_t) => (ref const TaskData task) =>
				task.status == TaskStatus.importable ? offer : TaskLaunchAvailability.init,
			dependents: (int tid) => resourceChild && tid == 1 ? [2] : null,
			prepareTask: (int tid) { preparedTids ~= tid; },
			projectName: (ref const TaskData task) => Nullable!AttentionProject(AttentionProject(task.workspace, "project")),
			childCountOf: (int tid) => importable && tid == 1 ? size_t(1) : size_t(0),
			allChildCounts: () {
				size_t[int] counts;
				foreach (tid, ref task; tasks)
					if (!task.catalogPending)
						counts[tid] = importable && tid == 1 ? 1 : 0;
				return counts;
			},
			details: (ref TaskData task, TaskLaunchAvailability availability) =>
				buildTaskDetails(task, availability.importDestinations,
					availability.importUnavailableReason, runtimeDriver: driver),
			draftImagesSeq: () => 0L,
			visibleTids: () {
				int[] visible;
				foreach (tid, ref task; tasks)
					if (!task.catalogPending)
						visible ~= tid;
				return visible;
			},
			hub: hub));
		hub.beforeSend = &publisher.flush;
		hub.beforeFakeSend = { assert(!publisher.hasPending); };
		publisher.seed("test");
		tasks.bindObserver(publisher);
		alive.bind({ publisher.taskChanged(1); });
		canKill.bind({ publisher.taskChanged(1); });
	}
}

@("Reading owner details prepares only that task on a clean catalog")
unittest
{
	auto f = new Fixture;
	f.resourceChild = true;
	f.tasks[2].parentTid = 1;
	f.tasks[2].resource = TaskResource(TaskResourceKind.codex_thread, "native-child");
	drainNextTicks();
	f.preparedTids = null;
	f.socket.sent = null;

	assert(f.publisher.detailsFor(1).runtime_driver == "codex");
	assert(f.preparedTids == [1], "A details read prepared an unrelated row");
	assert(f.socket.sent.length == 0);

	f.tasks[1].title = "Renamed";
	drainNextTicks();
	assert(f.preparedTids == [1, 1, 2], "An owner mutation must still prepare its child");
}

@("Catalog publication batches row edits and sends one attention notification")
unittest
{
	auto f = new Fixture;
	assert(f.publisher.rev == 0);
	f.tasks[2].title = "second";
	f.tasks[1].title = "first";
	f.tasks[1].draft = "draft";
	f.tasks[1].needsAttention = true;
	assert(f.socket.sent.length == 0 && f.attention.sent.length == 0);
	drainNextTicks();

	assert(f.socket.sent.length == 2 && f.attention.sent.length == 1);
	auto first = jsonParse!TaskCatalogUpdatedMessage(f.socket.sent[0]);
	auto row = jsonParse!TaskCatalogUpdatedMessage(f.socket.sent[1]);
	auto attention = jsonParse!TaskAttentionMessage(f.attention.sent[0]);
	assert(first.type == "task_catalog_updated" && first.catalog_rev == 1);
	assert(first.task.tid == 1 && first.task.title == "first" && first.task.draft == "draft");
	assert(first.task.needsAttention && f.publisher.rev == 2);
	assert(row.type == "task_catalog_updated" && row.catalog_rev == 2);
	assert(row.task.tid == 2 && row.task.title == "second");
	assert(attention.type == "task_attention" && attention.tid == 1);
	assert(attention.needsAttention && attention.title == "first");
}

@("Catalog publication ignores equal values and attention text while attention is clear")
unittest
{
	auto f = new Fixture;
	f.tasks[1].title = "new title";
	f.tasks[1].notificationBody = "unread notification text";
	drainNextTicks();

	assert(f.socket.sent.length == 1 && f.attention.sent.length == 0);
	auto row = jsonParse!TaskCatalogUpdatedMessage(f.socket.sent[0]);
	assert(row.type == "task_catalog_updated" && row.task.title == "new title");
	const revision = f.publisher.rev;

	f.tasks[1].title = "new title";
	f.tasks[1].notificationBody = "different notification text";
	drainNextTicks();
	assert(f.socket.sent.length == 1 && f.attention.sent.length == 0);
	assert(f.publisher.rev == revision);
}

@("The hub flushes catalog publication before sending an attention snapshot")
unittest
{
	auto f = new Fixture;
	f.tasks[1].needsAttention = true;
	assert(f.socket.sent.length == 0 && f.attention.sent.length == 0);
	// Use a prebuilt payload so the hub send is the only publication barrier.
	auto payload = toJson(AttentionSnapshotMessage("attention_snapshot", serverProtocolFingerprint(),
		[AttentionEntry(1, "", "", Nullable!AttentionProject(AttentionProject("local", "project")))]));
	f.hub.sendAttentionTo(f.attention, Data(payload.representation));

	assert(f.socket.sent.length == 1 && f.attention.sent.length == 2);
	assert(jsonParse!TaskCatalogUpdatedMessage(f.socket.sent[0]).task.needsAttention);
	assert(jsonParse!TaskAttentionMessage(f.attention.sent[0]).type == "task_attention");
	assert(f.attention.sent[1] == payload);
	drainNextTicks();
	assert(f.socket.sent.length == 1 && f.attention.sent.length == 2);
}

@("Deleting a published task emits one delta and removes the row from bootstrap")
unittest
{
	auto f = new Fixture;
	assert(f.tasks.remove(1));
	assert(f.socket.sent.length == 0);
	drainNextTicks();

	assert(f.socket.sent.length == 1);
	auto frame = jsonParse!TaskDeletedMessage(f.socket.sent[0]);
	assert(frame.type == "task_deleted" && frame.tid == 1 && frame.catalog_rev == 1);
	assert(f.publisher.rev == frame.catalog_rev);
	assertThrown!AssertError(f.publisher.rowsForBootstrap([1]));
}

@("A task created and deleted within one tick leaves the catalog unchanged")
unittest
{
	auto f = new Fixture;
	f.tasks[3] = TaskData(3, "local", "/project");
	assert(f.tasks.remove(3));
	drainNextTicks();
	assert(f.socket.sent.length == 0 && f.attention.sent.length == 0);
	assert(f.publisher.rev == 0);
}

@("A status transition publishes a full row with unchanged details")
unittest
{
	auto f = new Fixture;
	assert(f.publisher.detailsFor(1).runtime_driver == "codex");
	f.tasks[1].status = TaskStatus.failed;
	drainNextTicks();

	assert(f.socket.sent.length == 1);
	auto frame = jsonParse!TaskUpdatedMessage(f.socket.sent[0]);
	assert(frame.type == "task_updated" && frame.task.status == TaskStatus.failed);
	assert(frame.task.error.length == 0 && frame.catalog_rev == 1);
}

@("Details stay lazy until read or sent in a full update")
unittest
{
	auto f = new Fixture;
	assert(!f.publisher.hasStoredDetailsForTest(1));
	assert(!f.publisher.hasStoredDetailsForTest(2));
	assert(f.publisher.detailsFor(1).runtime_driver == "codex");
	assert(f.socket.sent.length == 0 && f.publisher.rev == 0);
	assert(f.publisher.hasStoredDetailsForTest(1));
	auto originalRow = f.publisher.rowsForBootstrap([1])[0];

	f.driver = "claude";
	f.publisher.taskChangedAll();
	drainNextTicks();

	assert(f.socket.sent.length == 1);
	auto frame = jsonParse!TaskUpdatedMessage(f.socket.sent[0]);
	assert(frame.type == "task_updated" && frame.task.tid == 1);
	assert(frame.task == originalRow && frame.details.runtime_driver == "claude");
	assert(frame.catalog_rev == 1 && f.publisher.rev == 1);
	assert(!f.publisher.hasStoredDetailsForTest(2));

	f.tasks[2].title = "Renamed";
	drainNextTicks();
	assert(f.socket.sent.length == 2);
	auto row = jsonParse!TaskCatalogUpdatedMessage(f.socket.sent[1]);
	assert(row.type == "task_catalog_updated" && row.task.tid == 2);
	assert(row.task.title == "Renamed" && row.catalog_rev == 2);
	assert(!f.publisher.hasStoredDetailsForTest(2));
}

@("An import availability change reaches both sockets and later bootstrap packets")
unittest
{
	auto f = new Fixture(true);
	auto peer = new TestClient;
	f.hub.add(peer);
	assert(f.publisher.detailsFor(2).import_workspaces.get == ["local"]);

	bool finished;
	auto bootstrap = new TaskListBootstrap(peer, 0, f.hub,
		() => [TaskListPlacement(1, 0, false, "active", true),
			TaskListPlacement(2, 1, false, "importable", false)],
		(int[] tids, Client) => f.publisher.rowsForBootstrap(tids),
		() => 0L, { finished = true; }, () => f.publisher.rev, f.publisher.epoch);
	bootstrap.step();
	assert(peer.sent.length == 1);
	auto first = jsonParse!TasksListMessage(peer.sent[0]);
	assert(first.type == "tasks_list" && !first.complete);
	assert(first.catalog_rev.isNull && first.catalog_epoch.length == 0);
	assert(first.tasks.length == 1 && first.tasks[0].tid == 1);

	f.offer.importDestinations = Nullable!(string[])(cast(string[]) null);
	f.offer.importUnavailableReason = ImportUnavailableReason.other;
	f.publisher.taskChanged(2);
	assert(peer.sent.length == 1 && f.socket.sent.length == 0);
	drainNextTicksAndDueTimers();

	assert(finished && f.socket.sent.length == 1);
	assert(peer.sent[1] == f.socket.sent[0]);
	auto update = jsonParse!TaskUpdatedMessage(peer.sent[1]);
	assert(update.type == "task_updated" && update.task.tid == 2 && update.task.browse_only);
	assert(update.details.import_workspaces.get.length == 0);
	assert(update.details.import_unavailable_reason == ImportUnavailableReason.other);

	auto second = jsonParse!TasksListMessage(peer.sent[2]);
	assert(second.type == "tasks_list" && !second.complete);
	assert(second.tasks.length == 1 && second.tasks[0].tid == 2 && second.tasks[0].browse_only);
	assert(second.tasks[0] == update.task);
	auto complete = jsonParse!TasksListMessage(peer.sent[$ - 1]);
	assert(complete.type == "tasks_list" && complete.complete && complete.catalog_epoch == "test");
	assert(complete.catalog_rev.get == update.catalog_rev && update.catalog_rev == f.publisher.rev);
}

@("An observed session edge publishes to both clients before runner settlement")
unittest
{
	auto f = new Fixture;
	auto peer = new TestClient;
	f.hub.add(peer);

	f.alive = true;
	drainNextTicks();
	assert(f.socket.sent == peer.sent && peer.sent.length == 1);
	assert(jsonParse!TaskCatalogUpdatedMessage(peer.sent[0]).task.alive);

	assert(!f.publisher.rowsForBootstrap([1])[0].canKill);
	f.canKill = true;
	drainNextTicks();
	assert(f.socket.sent == peer.sent && peer.sent.length == 2);
	assert(jsonParse!TaskCatalogUpdatedMessage(peer.sent[1]).task.canKill);

	f.alive = false;
	drainNextTicks();
	assert(f.socket.sent == peer.sent && peer.sent.length == 3);
	assert(!jsonParse!TaskCatalogUpdatedMessage(peer.sent[2]).task.alive);
}

@("Duplicate session marks with unchanged state produce no frames")
unittest
{
	auto f = new Fixture;
	f.alive = true;
	f.publisher.taskChanged(1);
	drainNextTicks();
	assert(f.socket.sent.length == 1);
	assert(jsonParse!TaskCatalogUpdatedMessage(f.socket.sent[0]).task.alive);

	f.socket.sent = null;
	f.publisher.taskChanged(1);
	f.publisher.taskChanged(1);
	drainNextTicks();

	assert(f.socket.sent.length == 0 && f.attention.sent.length == 0);
}

@("The verifier catches a derived edge that bypasses notification")
unittest
{
	auto f = new Fixture;
	f.rawAlive = true;
	scope (exit)
	{
		f.rawAlive = false;
		drainNextTicks();
	}
	f.tasks[2].title = "mark another task";

	auto error = collectException!AssertError(f.publisher.flush());
	assert(error !is null);
	assert(error.msg.startsWith("Unpublished catalog change for task 1: alive "), error.msg);
}


@("The verifier reports a derived details change that bypasses notification")
unittest
{
	auto f = new Fixture;
	assert(f.publisher.detailsFor(1).runtime_driver == "codex");
	f.driver = "claude";
	scope (exit)
	{
		f.driver = "codex";
		drainNextTicks();
	}
	f.tasks[2].title = "mark another task";

	auto error = collectException!AssertError(f.publisher.flush());
	assert(error !is null);
	assert(error.msg.startsWith("Unpublished catalog change for task 1: details: runtime_driver "), error.msg);
}
