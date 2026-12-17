module cydo.server.history_operations_publisher_test;

version (unittest):

import std.typecons : Nullable;

import cydo.foundation.json : jsonParse;

import cydo.agent.contract : HistoryAccess, TaskHistoryResolution;
import cydo.agent.drivers.codex : CodexAgent;
import cydo.domain.tasks.model : TaskData, TaskTable;
import cydo.foundation.testing : drainNextTicks;
import cydo.foundation.testing.websocket : TestWebSocket;
import cydo.protocol : HistoryOperations, HistoryOperationsMessage, TaskStatus;
import cydo.runtime.launch.types : NativeHistoryProfile;
import cydo.server.history_operations_publisher : HistoryOperationsPublisher, HistoryOperationsPublisherHost;
import cydo.web.client_hub : ClientHub, addTestClient;

private final class Fixture
{
	enum tid = 1;

	ClientHub hub;
	TestWebSocket ws;
	HistoryOperationsPublisher publisher;
	TaskTable tasks;
	size_t resolutions;
	bool shuttingDown;

	this(TaskHistoryResolution resolution)
	{
		hub = new ClientHub;
		ws = new TestWebSocket;
		addTestClient(hub, ws);
		addTask();
		publisher = new HistoryOperationsPublisher(HistoryOperationsPublisherHost(
			clientHub: hub,
			getTask: id => id in tasks,
			resolveTaskHistory: (int id) {
				assert(id == tid);
				++resolutions;
				return resolution;
			},
			shuttingDown: () => shuttingDown,
		));
	}

	void addTask()
	{
		tasks[tid] = TaskData(tid, "local", "/repo");
		tasks[tid].status = TaskStatus.importable;
	}

	void subscribe()
	{
		hub.subscribe(ws.client, tid, Nullable!HistoryOperations.init, tasks[tid].history.deliveryGeneration);
	}

	HistoryOperationsMessage frame(size_t index)
	{
		auto message = jsonParse!HistoryOperationsMessage(ws.sent[index]);
		assert(message.type == "history_operations");
		assert(message.tid == tid);
		return message;
	}
}

private TaskHistoryResolution accessResolution()
{
	auto agent = new CodexAgent;
	return TaskHistoryResolution.access(
		HistoryAccess.driverServed(agent, NativeHistoryProfile(agent.driver, "/repo"), "session"));
}

@("History operations coalesce and preserve the undo append edge")
unittest
{
	auto f = new Fixture(accessResolution());
	scope (exit) f.ws.disconnectIfConnected();
	f.subscribe();

	f.publisher.schedule(f.tid);
	f.publisher.scheduleUndoHistoryAppended(f.tid);
	f.publisher.schedule(f.tid);
	assert(f.ws.sent.length == 0);
	drainNextTicks();
	assert(f.ws.sent.length == 1);
	assert(f.frame(0).undo_history_appended);
	assert(f.resolutions == 1);

	f.publisher.schedule(f.tid);
	drainNextTicks();
	assert(f.ws.sent.length == 1);

	f.publisher.scheduleUndoHistoryAppended(f.tid);
	drainNextTicks();
	assert(f.ws.sent.length == 2);
	assert(f.frame(1).undo_history_appended);
}

@("History operations skip shutdown and inactive subscriptions")
unittest
{
	auto f = new Fixture(accessResolution());
	scope (exit) f.ws.disconnectIfConnected();

	f.publisher.schedule(f.tid);
	drainNextTicks();
	assert(f.ws.sent.length == 0 && f.resolutions == 0);

	f.subscribe();
	f.shuttingDown = true;
	f.publisher.schedule(f.tid);
	drainNextTicks();
	assert(f.ws.sent.length == 0 && f.resolutions == 0);

	f.shuttingDown = false;
	f.publisher.schedule(f.tid);
	f.hub.unsubscribeAll(f.tid);
	drainNextTicks();
	assert(f.ws.sent.length == 0 && f.resolutions == 0);
}

@("History operations skip a task deleted before the tick")
unittest
{
	auto f = new Fixture(accessResolution());
	scope (exit) f.ws.disconnectIfConnected();
	f.subscribe();

	f.publisher.schedule(f.tid);
	f.tasks.remove(f.tid);
	drainNextTicks();
	assert(f.ws.sent.length == 0 && f.resolutions == 0);

	f.addTask();
	f.publisher.schedule(f.tid);
	drainNextTicks();
	assert(f.ws.sent.length == 1);
	assert(f.frame(0).history_operations == HistoryOperations.init);
}

@("History operations publish the empty matrix for a non-access resolution")
unittest
{
	auto f = new Fixture(TaskHistoryResolution.noSession());
	scope (exit) f.ws.disconnectIfConnected();
	// A pending task would need the runner if evaluated as an access resolution.
	f.tasks[f.tid].status = TaskStatus.pending;
	f.subscribe();

	f.publisher.schedule(f.tid);
	drainNextTicks();
	assert(f.ws.sent.length == 1);
	assert(f.resolutions == 1);
	assert(f.frame(0).history_operations == HistoryOperations.init);
}
