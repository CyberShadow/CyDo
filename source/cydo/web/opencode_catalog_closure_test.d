module cydo.web.opencode_catalog_closure_test;

version (unittest):
version (linux):

import std.conv : to;
import std.typecons : Nullable;

import ae.net.asockets : onNextTick, socketManager;

import cydo.agent.contract : TaskResource;
import cydo.agent.drivers.opencode.session : OpencodeFixtureClosure, runOpencodeClosureFixture;
import cydo.agent.session : AgentSession, InputState;
import cydo.domain.tasks.model : TaskData, TaskTable;
import cydo.foundation.client : TestClient;
import cydo.foundation.json : JSONPartial, jsonParse;
import cydo.protocol : AttentionProject, TaskCatalogRow, TaskCatalogUpdatedMessage, TaskInputState,
	TaskResourceKind, TaskStatus, TaskUpdatedMessage;
import cydo.web.catalog_publisher : CatalogPublisher, CatalogPublisherHost;
import cydo.web.catalog_store : TaskLaunchAvailability;
import cydo.web.client_hub : ClientHub;
import cydo.web.snapshots : buildCatalogRow, buildTaskDetails;

@("OpenCode closure never publishes a dead task with ready input")
unittest
{
	foreach (closure; [OpencodeFixtureClosure.leaseExit, OpencodeFixtureClosure.failure, OpencodeFixtureClosure.end])
		assertClosurePublication(closure);
}

private void assertClosurePublication(OpencodeFixtureClosure closure)
{
	auto socket = new TestClient;
	auto hub = new ClientHub;
	hub.add(socket);
	TaskTable tasks;
	AgentSession[int] sessions;
	auto tids = [1, 2, 3];
	foreach (tid; tids)
		tasks[tid] = TaskData(tid, "local", "/project");
	foreach (tid, id; [2: "a", 3: "b"])
	{
		tasks[tid].parentTid = 1;
		tasks[tid].resource = TaskResource(TaskResourceKind.opencode_session, id);
	}

	auto publisher = new CatalogPublisher(CatalogPublisherHost(
		getTask: (int tid) => tid in tasks,
		projectName: (ref const TaskData task) => Nullable!AttentionProject.init,
		row: (ref TaskData task, const TaskLaunchAvailability availability) {
			auto session = sessions.get(task.tid, null);
			return buildCatalogRow(task, 0, session !is null && session.alive, task.projectPath,
				availability.browseOnly, canKill: session !is null && session.canKill, driver: "opencode");
		},
		batchAvailability: (size_t) => delegate(ref const TaskData task) { return TaskLaunchAvailability.init; },
		childCountOf: (int tid) => tid == 1 ? size_t(2) : size_t(0),
		details: (ref TaskData task, TaskLaunchAvailability availability) =>
			buildTaskDetails(task, availability.importDestinations, availability.importUnavailableReason,
				sessionInput: Nullable!InputState(sessions[task.tid].publishedInputState)),
		draftImagesSeq: () => 0L,
		visibleTids: () => tids,
		hub: hub));
	hub.beforeSend = &publisher.flush;
	publisher.seed("test-epoch");
	tasks.bindObserver(publisher);

	void bind(int tid, AgentSession session)
	{
		sessions[tid] = session;
		tasks[tid].status = TaskStatus.active;
		session.onPublishedStateChanged = { publisher.taskChanged(tid); };
		publisher.taskChanged(tid);
	}

	size_t readyFrames;
	runOpencodeClosureFixture(closure, (owner, children, close) {
		bind(1, owner);
		foreach (i, child; children)
			bind(cast(int) i + 2, child);
		onNextTick(socketManager, {
			readyFrames = socket.sent.length;
			assert(readyFrames == tids.length, "Expected a ready publication for the owner and both children");
			foreach (i, frame; socket.sent)
			{
				auto update = jsonParse!TaskUpdatedMessage(frame);
				assert(update.type == "task_updated" && update.task.tid == tids[i]
					&& update.task.alive && update.details.input_state == TaskInputState.ready, frame);
			}
			close();
			assert(socket.sent.length == readyFrames, closure.to!string ~ " published during closure");
		});
	});

	@JSONPartial static struct FrameHeader { string type; }
	TaskCatalogRow[int] lastRows;
	TaskInputState[int] lastInputs;
	foreach (tid; tids)
		lastInputs[tid] = TaskInputState.ready;
	foreach (frame; socket.sent[readyFrames .. $])
	{
		TaskCatalogRow row;
		switch (jsonParse!FrameHeader(frame).type)
		{
		case "task_updated":
			auto update = jsonParse!TaskUpdatedMessage(frame);
			row = update.task;
			lastInputs[row.tid] = update.details.input_state;
			break;
		case "task_catalog_updated":
			row = jsonParse!TaskCatalogUpdatedMessage(frame).task;
			break;
		default:
			assert(false, frame);
		}
		assert(row.tid in sessions, frame);
		assert(row.alive || lastInputs[row.tid] != TaskInputState.ready,
			closure.to!string ~ " published a dead task with ready input: " ~ frame);
		lastRows[row.tid] = row;
	}
	foreach (tid; tids)
	{
		auto row = tid in lastRows;
		assert(row !is null && !row.alive && lastInputs[tid] == TaskInputState.busy,
			closure.to!string ~ " did not publish closed input and lost liveness for task " ~ tid.to!string);
	}
}
