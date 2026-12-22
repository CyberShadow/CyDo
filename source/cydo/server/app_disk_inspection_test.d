module cydo.server.app_disk_inspection_test;

version (unittest):

import ae.net.asockets : DisconnectType;
import ae.utils.promise : Promise;
import std.algorithm : filter;
import std.array : array;

import cydo.domain.tasks.model : TurnPurpose, TurnResult;
import cydo.domain.tasks.yield_gate : YieldGate;
import cydo.foundation.json : jsonParse, toJson;
import cydo.foundation.testing : TestDir, drainNextTicks;
import cydo.foundation.testing.websocket : TestWebSocket;
import cydo.protocol : TaskDiskUsageMessage, TaskStatus, WsMessage, WsRequestType;
import cydo.server.app_test_support : GatedSubmissionFixture, TestPublicationProbe,
	assertTaskWriteResult, registerTestWebSocket, testSubmissionThroughExit;
import cydo.workflow.sessions.disk_usage : DiskEvaluation;

private enum ScanOutcome { failed, taskBecameBusy, turnCompleted }

private void verifyDiskCleanupRequest(ScanOutcome outcome)
{
	auto scratch = TestDir("disk-cleanup-request");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = app.lookupTask(tid);
	task.status = TaskStatus.alive;
	task.agentName = "test";
	task.resultText = "Saved work result";
	task.naggedYieldGates.mark(YieldGate.outputs);
	const previousGates = task.naggedYieldGates;

	auto runner = app.taskSessionRunner;
	auto scan = new Promise!DiskEvaluation;
	int scans;
	app.diskInspections.setScanForTest((int id) {
		assert(id == tid);
		++scans;
		return scan;
	});
	auto request = WsMessage(type: WsRequestType.request_disk_cleanup, tid: tid, correlation_id: "cleanup");
	const start = fixture.socket.sent.length;
	auto replies = () => fixture.socket.sent[start .. $]
		.filter!(frame => jsonParse!TestPublicationProbe(frame).type == "task_write_result").array;

	app.handleWsMessage(fixture.socket.client, toJson(request));
	drainNextTicks();
	assert(scans == 1 && replies().length == 0 && fixture.session.sendCalls == 0);

	if (outcome != ScanOutcome.failed)
	{
		auto work = runner.claimTurn(tid, TurnPurpose.userWork);
		task.acceptTurn(work);
		assert(task.turns.busy);
		if (outcome == ScanOutcome.turnCompleted)
		{
			task.recordTurnResult(TurnResult.init);
			task.takeTurnResult();
			assert(task.turns.quiescent);
		}
	}

	if (outcome == ScanOutcome.failed)
		scan.reject(new Exception("Disk scan failed"));
	else
		scan.fulfill(DiskEvaluation.init);
	drainNextTicks();

	assert(fixture.session.sendCalls == 0);

	auto results = replies();
	assert(results.length == 1);
	const error = outcome == ScanOutcome.failed ? "Disk scan failed" : "Task is busy";
	assertTaskWriteResult(results[0], request, error);
	assert(task.status == TaskStatus.alive && task.resultText == "Saved work result"
		&& task.failureText.length == 0 && task.naggedYieldGates == previousGates);
}

@("a failed disk scan returns its error without sending a cleanup turn")
unittest { verifyDiskCleanupRequest(ScanOutcome.failed); }

@("a turn started during a disk scan prevents manual cleanup delivery")
unittest { verifyDiskCleanupRequest(ScanOutcome.taskBecameBusy); }

@("a turn completed during a disk scan prevents manual cleanup delivery")
unittest { verifyDiskCleanupRequest(ScanOutcome.turnCompleted); }

@("manual disk cleanup preserves the result of an idle task")
unittest { testSubmissionThroughExit("manual disk cleanup on idle task"); }

@("manual disk cleanup wakes an ended root and leaves it alive")
unittest { testSubmissionThroughExit("manual disk cleanup wakes ended root"); }

@("manual disk cleanup leaves the automatic exit gate eligible")
unittest { testSubmissionThroughExit("manual disk cleanup before automatic gate"); }

@("manual disk cleanup wakes a completed child and closes after the aside")
unittest { testSubmissionThroughExit("manual disk cleanup wakes completed child"); }

@("scheduled disk cleanup sends a harness aside and preserves the idle task result")
unittest { testSubmissionThroughExit("scheduled disk cleanup on idle task"); }

@("scheduled disk cleanup reports a path resolution failure after a successful scan")
unittest { testSubmissionThroughExit("scheduled disk cleanup with path resolution failure"); }

@("scheduled disk cleanup releases its claim when the driver send throws")
unittest { testSubmissionThroughExit("scheduled disk cleanup with synchronous send failure"); }

@("scheduled disk cleanup releases its claim when the driver receipt rejects")
unittest { testSubmissionThroughExit("scheduled disk cleanup with rejected send"); }

@("scheduled disk cleanup fails fast and keeps its claim when receipt commit fails")
unittest { testSubmissionThroughExit("scheduled disk cleanup with receipt commit failure"); }

@("disk usage returns the measured snapshot only to the requesting socket")
unittest
{
	import ae.utils.promise : resolve;
	import std.typecons : Nullable;
	import cydo.protocol : HistoryOperations;
	import cydo.runtime.storage.disk_usage : DiskCategory, DiskTopPath;
	import cydo.runtime.storage.nix_roots : NixClosureEntry;

	auto scratch = TestDir("disk-usage-request");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto observer = new TestWebSocket;
	scope (exit) observer.disconnectIfConnected("test complete", DisconnectType.requested);
	registerTestWebSocket(app, observer);
	app.clientHub.subscribe(observer.client, tid, Nullable!HistoryOperations.init,
		app.lookupTask(tid).history.deliveryGeneration);

	DiskEvaluation evaluation;
	evaluation.taskDir = "/task";
	evaluation.temporaryDir = "/tmp/cydo-task";
	evaluation.measuredAt = 123;
	evaluation.usage.taskBytes = -5;
	evaluation.usage.totalBytes = -5;
	evaluation.usage.absentRoots = [DiskCategory.temporary];
	evaluation.usage.topPaths = [DiskTopPath(DiskCategory.task, "scratch", 7)];
	evaluation.usage.remainingFileCount = 2;
	evaluation.usage.remainingFileBytes = 3;
	evaluation.nix.entries = [
		NixClosureEntry(storePath: "/nix/store/b", closureSize: 20, linkPaths: ["/task/link-b"]),
		NixClosureEntry(storePath: "/nix/store/a", closureSize: 20, linkPaths: ["/task/link-a"]),
	];
	app.diskInspections.setScanForTest((int id) {
		assert(id == tid);
		return resolve(evaluation);
	});

	const before = fixture.socket.sent.length;
	const beforeObserver = observer.sent.length;
	auto request = WsMessage(type: WsRequestType.request_disk_usage, tid: tid, correlation_id: "usage");
	app.handleWsMessage(fixture.socket.client, toJson(request));
	drainNextTicks();
	assert(observer.sent.length == beforeObserver);
	assert(fixture.socket.sent.length == before + 1);
	auto reply = jsonParse!TaskDiskUsageMessage(fixture.socket.sent[before]);
	assert(reply.type == "task_disk_usage" && reply.tid == tid && reply.correlation_id == "usage");
	assert(reply.error.isNull && !reply.usage.isNull);
	auto view = reply.usage.get;
	assert(view.total_bytes == -5 && view.task_dir == "/task" && view.measured_at == 123);
	assert(view.absent == ["temporary"] && view.shared_temporary_bytes.isNull && view.shared_tmp_dir.isNull);
	assert(view.candidate_count == 3 && view.candidate_bytes == 10);
	assert(view.closure_count == 2 && view.largest_closure.get.store_path == "/nix/store/a");
}
