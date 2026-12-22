module cydo.server.catalog_process_test;

version (unittest):
version (linux):

import core.sys.posix.signal : siginfo_t;
import core.sys.posix.sys.wait : waitid, idtype_t, WEXITED, WNOWAIT;
import std.algorithm : sort;
import std.exception : errnoEnforce;
import std.typecons : Nullable;

import ae.net.asockets : socketManager;
import cydo.foundation.json : jsonParse;

import cydo.agent.process : AgentProcess;
import cydo.domain.tasks.model : TaskData, TaskTable;
import cydo.foundation.client : TestClient;
import cydo.foundation.testing : HangGuard;
import cydo.protocol : AttentionProject, TaskDetails, TaskCatalogUpdatedMessage;
import cydo.web.catalog_publisher : CatalogPublisher, CatalogPublisherHost;
import cydo.web.catalog_store : TaskLaunchAvailability;
import cydo.web.client_hub : ClientHub;
import cydo.web.snapshots : buildCatalogRow;

@("A burst of child reaps publishes each task's Kill capability before the next callback")
unittest
{
	auto children = [new AgentProcess(["cat"]), new AgentProcess(["cat"])];
	auto guard = HangGuard("catalog sibling process exits", {
		foreach (child; children)
			child.kill();
	});
	scope (exit) guard.cancel();

	TaskTable tasks;
	auto tids = [1, 2];
	foreach (tid; tids)
		tasks[tid] = TaskData(tid, "local", "/project");

	auto hub = new ClientHub;
	auto socket = new TestClient;
	hub.add(socket);
	auto publisher = new CatalogPublisher(CatalogPublisherHost(
		getTask: (int tid) => tid in tasks,
		projectName: (ref const TaskData task) => Nullable!AttentionProject.init,
		row: (ref TaskData task, const TaskLaunchAvailability availability) =>
			buildCatalogRow(task, 0, true, task.projectPath, availability.browseOnly,
				canKill: children[task.tid - 1].canKill),
		batchAvailability: (size_t) => delegate(ref const TaskData task) { return TaskLaunchAvailability.init; },
		childCountOf: (int tid) => size_t(0),
		allChildCounts: () => [1: size_t(0), 2: size_t(0)],
		details: (ref TaskData task, TaskLaunchAvailability availability) =>
			TaskDetails.init,
		draftImagesSeq: () => 0L,
		visibleTids: () => tids,
		hub: hub));
	hub.beforeSend = &publisher.flush;
	publisher.seed("test");
	tasks.bindObserver(publisher);
	foreach (child; children)
		assert(child.canKill);

	size_t exits;
	void bindChild(int tid)
	{
		auto child = children[tid - 1];
		child.onExit = (int) {
			if (++exits == children.length)
				guard.cancel();
		};
		child.onStateChanged = {
			publisher.taskChanged(tid);
			publisher.flush();
		};
	}
	foreach (tid; tids)
		bindChild(tid);

	// Make both exits available to the same ae reaper scan.
	foreach (child; children)
		assert(child.kill());
	foreach (child; children)
	{
		siginfo_t info;
		errnoEnforce(waitid(idtype_t.P_PID, child.processId.processID, &info, WEXITED | WNOWAIT) == 0);
	}
	socketManager.loop();
	guard.assertNotFired();

	assert(socket.sent.length == 2);
	int[] changed;
	foreach (frame; socket.sent)
	{
		auto update = jsonParse!TaskCatalogUpdatedMessage(frame);
		assert(update.type == "task_catalog_updated" && !update.task.canKill);
		changed ~= update.task.tid;
	}
	assert(sort(changed).release == tids);
}
