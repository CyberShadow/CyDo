module cydo.server.history_lineage_test;

import cydo.domain.tasks.model : TaskTable;
version (unittest):

import core.time : MonoTime;
import std.file : remove, write;
import std.path : buildPath;
import std.typecons : Nullable;

import ae.sys.timing : Timer;

import cydo.agent.contract : HistoryAccess, TaskHistoryResolution, UnavailableHistory, UnavailableHistoryKind;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.drivers.codex : CodexAgent;
import cydo.agent.drivers.codex.history : CodexHistoryMode;
import cydo.domain.storage.persistence : LoadedHistory;
import cydo.domain.tasks.model : TaskData, Watermark;
import cydo.foundation.json : jsonParse, toJson;
import cydo.foundation.testing : drainNextTicks, TestDir;
import cydo.foundation.testing.websocket : TestWebSocket;
import cydo.protocol : HistoryOperations, HistoryOperationsMessage, TaskDiagnosticEvent, TaskDiagnosticSeverity, TaskReloadReason, TaskStatus;
import cydo.runtime.launch.types : NativeHistoryProfile;
import cydo.server.history_lineage : HistoryLineage, HistoryLineageHost;
import cydo.server.history_operations_publisher : HistoryOperationsPublisher, HistoryOperationsPublisherHost;
import cydo.web.client_hub : addTestClient, ClientHub;
import cydo.workflow.history.jsonl_tracker : JsonlTracker;
import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;
import cydo.workflow.sessions.task_runner : HistoryOwner, makeTestTaskSessionRunner, TaskSessionRunner,
	TaskSessionRunnerHost, YieldGateTestSession;

private final class Fixture
{
	enum tid = 1;

	ClientHub hub;
	TestWebSocket ws;
	Timer timer;
	HistoryLineage lineage;
	HistoryOperationsPublisher publisher;
	TaskSessionRunner runner;
	HistoryEventPipeline pipeline;
	JsonlTracker tracker;
	TaskTable tasks;
	TaskHistoryResolution resolution;
	bool shuttingDown;
	TaskReloadReason[] reloads;

	this(TaskHistoryResolution resolution, Watermark watermark)
	{
		this.resolution = resolution;
		hub = new ClientHub;
		ws = new TestWebSocket;
		addTestClient(hub, ws);
		tasks[tid] = TaskData(tid, "local", "/repo");
		task.status = TaskStatus.importable;
		task.history.reset(watermark);

		runner = makeTestTaskSessionRunner(TaskSessionRunnerHost());
		pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: &getTask,
			makeTaskDiagnosticEventJson: (string subject, string body) =>
				toJson(TaskDiagnosticEvent(severity: TaskDiagnosticSeverity.error, subject: subject, body: body)),
			sendToSubscribed: &hub.sendToSubscribed,
		));
		publisher = new HistoryOperationsPublisher(HistoryOperationsPublisherHost(
			clientHub: hub,
			getTask: &getTask,
			resolveTaskHistory: &resolveHistory,
			shuttingDown: () => shuttingDown,
		));
		lineage = new HistoryLineage(HistoryLineageHost(
			clientHub: hub,
			jsonlTracker: &tracker,
			historyOperationsPublisher: publisher,
			taskSessionRunner: () => runner,
			historyPipeline: () => pipeline,
			getTask: &getTask,
			resolveTaskHistory: &resolveHistory,
			emitTaskReload: (int id, TaskReloadReason reason, string) {
				assert(id == tid);
				reloads ~= reason;
			},
			shuttingDown: () => shuttingDown,
		));
		lineage.testTimer = timer = new Timer;
	}

	TaskData* getTask(int id) { return id in tasks; }
	@property TaskData* task() { return getTask(tid); }

	TaskHistoryResolution resolveHistory(int id)
	{
		assert(id == tid);
		return resolution;
	}

	void subscribe()
	{
		hub.subscribe(ws.client, tid, Nullable!HistoryOperations.init, task.history.deliveryGeneration);
	}

	void expire()
	{
		auto expiry = lineage.pendingTimer(tid);
		assert(expiry !is null && expiry.when > MonoTime.currTime);
		assert(timer.prod(expiry.when));
		assert(lineage.pendingTimer(tid) is null);
	}
}

private TaskHistoryResolution fileResolution(string path)
{
	auto agent = new ClaudeCodeAgent;
	return TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, "/repo"), "session", path));
}

@("History lineage releases idle file history at the current file watermark")
unittest
{
	auto scratch = TestDir("history-lineage");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, "{}\n");
	auto f = new Fixture(fileResolution(path), Watermark.none());
	scope (exit) f.ws.disconnectIfConnected();

	auto lineage = f.task.history.lineage;
	f.task.reserveNativeSubmission("submission", true, f.task.history.generation);
	assert(f.task.unconsumedNativeSubmission("submission"));
	f.lineage.schedule(f.tid);
	f.expire();

	assert(!f.task.history.isLoaded && !f.task.history.isLoading);
	assert(f.task.history.lineage == lineage);
	assert(f.task.history.watermark == Watermark.atBytes(3));
	assert(!f.task.unconsumedNativeSubmission("submission"));
	assert(f.reloads.length == 0);
}

@("History lineage keeps loaded history at expiry when release is ineligible")
unittest
{
	auto scratch = TestDir("history-lineage");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, "{}\n");
	auto file = fileResolution(path);
	auto disappearingPath = buildPath(scratch.path, "disappearing.jsonl");
	write(disappearingPath, "{}\n");
	auto missing = fileResolution(disappearingPath);
	remove(disappearingPath);

	foreach (guard; ["shutdown", "subscriber", "owner", "pending history", "no deferred watermark"])
	{
		auto f = new Fixture(guard == "no deferred watermark" ? missing : file, Watermark.none());
		scope (exit) f.ws.disconnectIfConnected();
		auto generation = f.task.history.generation;
		f.lineage.schedule(f.tid);
		f.shuttingDown = guard == "shutdown";
		// Leave the timer active to exercise the release guard itself.
		if (guard == "subscriber")
			f.subscribe();
		if (guard == "owner")
		{
			auto access = file.requireAccess();
			f.runner.mapTestSession(f.tid,
				new YieldGateTestSession, access.agent, access.profile);
			assert(f.runner.historyOwner(f.tid) == HistoryOwner.unbound);
		}
		if (guard == "pending history")
			f.pipeline.whenHistoryLoaded(f.tid, () {
				assert(f.pipeline.hasPendingHistory(f.tid));
				f.expire();
			}, error => assert(false, error));
		else
			f.expire();
		assert(f.task.history.isLoaded && f.task.history.generation == generation, guard);
		assert(f.lineage.pendingTimer(f.tid) is null, guard);
	}
}

@("History lineage checks served mode for publication on a submission reset")
unittest
{
	auto agent = new CodexAgent;
	auto access = HistoryAccess.driverServed(agent, NativeHistoryProfile(agent.driver, "/repo"), "session");
	foreach (continuingLineage; [false, true])
	{
		auto f = new Fixture(TaskHistoryResolution.access(access), Watermark.driverServed());
		scope (exit) f.ws.disconnectIfConnected();
		auto generation = f.task.history.beginDriverLoad();
		f.task.history.completeDriverLoad(generation, LoadedHistory.init, CodexHistoryMode.paginated);
		assert(f.publisher.servedHistoryMode(f.tid) == CodexHistoryMode.paginated);
		f.subscribe();
		auto lineage = f.task.history.lineage;

		// Observe scheduling at the service boundary. The reload hook records
		// the notification without removing the subscription.
		if (continuingLineage)
			f.lineage.resetHistoryWatermarkAfterExit(f.tid);
		else
			f.lineage.resetHistoryWatermarkOnly(f.tid);
		assert((f.task.history.lineage == lineage) == continuingLineage,
			continuingLineage ? "Exit reset must retain lineage" : "Submission reset must change lineage");
		assert(f.publisher.servedHistoryMode(f.tid) == 0);
		assert(f.reloads == [TaskReloadReason.exit]);
		assert(f.ws.sent.length == 0);
		drainNextTicks();
		assert(f.ws.sent.length == (continuingLineage ? 0 : 1));
		if (!continuingLineage)
			assert(jsonParse!HistoryOperationsMessage(f.ws.sent[0]).type == "history_operations");
	}
}

@("A driver read failure appends a load diagnostic without resetting history")
unittest
{
	auto unavailable = TaskHistoryResolution.unavailable(
		UnavailableHistory(UnavailableHistoryKind.driverRead, "codex", "session", "read failed"));
	auto f = new Fixture(unavailable, Watermark.none());
	scope (exit) f.ws.disconnectIfConnected();
	auto generation = f.task.history.generation;
	f.lineage.reportUnavailableHistory(f.tid, unavailable);

	assert(f.task.history.generation == generation && f.task.history.isLoaded);
	assert(f.task.history.length == 1 && f.reloads.length == 0);
	f.task.history.reload(Watermark.none());
	assert(f.task.history.length == 0);
}

@("A submission reset with unchanged served mode does not publish history operations")
unittest
{
	auto scratch = TestDir("history-lineage");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, "{}\n");
	auto f = new Fixture(fileResolution(path), Watermark.none());
	scope (exit) f.ws.disconnectIfConnected();
	f.subscribe();
	assert(f.publisher.servedHistoryMode(f.tid) == 0);
	f.lineage.resetHistoryWatermarkOnly(f.tid);
	assert(f.publisher.servedHistoryMode(f.tid) == 0);
	assert(f.reloads == [TaskReloadReason.exit]);
	drainNextTicks();
	assert(f.ws.sent.length == 0, "Unchanged served mode must not schedule an operations publication");
}
