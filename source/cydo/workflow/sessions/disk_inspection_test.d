module cydo.workflow.sessions.disk_inspection_test;

version (unittest):

import ae.net.asockets : socketManager;
import ae.utils.promise : Promise, Result, toResult;

import cydo.workflow.sessions.disk_inspection : DiskInspections;
import cydo.workflow.sessions.disk_usage : DiskEvaluation;

private class InspectionFixture
{
	enum tid = 12;
	alias Scan = Promise!DiskEvaluation;

	Scan[] scans;
	DiskInspections inspections;

	this()
	{
		inspections = new DiskInspections((int requestedTid) {
			assert(requestedTid == tid);
			auto scan = new Scan;
			scans ~= scan;
			return scan;
		});
	}

	Result!DiskEvaluation* fresh()
	{
		auto reply = new Result!DiskEvaluation;
		toResult(inspections.fresh(tid)).then((Result!DiskEvaluation result) { *reply = result; }).ignoreResult();
		return reply;
	}

	void complete(size_t index, long bytes)
	{
		DiskEvaluation evaluation;
		evaluation.usage.totalBytes = bytes;
		scans[index].fulfill(evaluation);
		socketManager.loop();
	}
}

unittest
{
	auto fixture = new InspectionFixture;
	auto first = fixture.fresh();
	auto second = fixture.fresh();
	assert(fixture.scans.length == 0);
	socketManager.loop();
	assert(fixture.scans.length == 1);

	fixture.complete(0, 10);
	assert(!first.error && first.value[0].usage.totalBytes == 10);
	assert(!second.error && second.value[0].usage.totalBytes == 10);
	assert(fixture.scans.length == 1);
}

unittest
{
	auto fixture = new InspectionFixture;
	auto first = fixture.fresh();
	socketManager.loop();
	assert(fixture.scans.length == 1);

	auto queued = [fixture.fresh(), fixture.fresh(), fixture.fresh()];
	socketManager.loop();
	assert(fixture.scans.length == 1);

	fixture.complete(0, 10);
	assert(fixture.scans.length == 2);
	assert(!first.error && first.value[0].usage.totalBytes == 10);
	foreach (reply; queued)
		assert(!reply.error && reply.value[0].usage.totalBytes == 0);

	fixture.complete(1, 20);
	foreach (reply; queued)
		assert(!reply.error && reply.value[0].usage.totalBytes == 20);
	assert(fixture.scans.length == 2);
}

unittest
{
	auto fixture = new InspectionFixture;
	auto first = fixture.fresh();
	auto second = fixture.fresh();
	socketManager.loop();
	assert(fixture.scans.length == 1);
	auto queued = fixture.fresh();

	auto failure = new Exception("scan failed");
	fixture.scans[0].reject(failure);
	socketManager.loop();
	assert(first.error is failure);
	assert(second.error is failure);
	assert(fixture.scans.length == 2);

	fixture.complete(1, 20);
	assert(!queued.error && queued.value[0].usage.totalBytes == 20);

	auto later = fixture.fresh();
	socketManager.loop();
	assert(fixture.scans.length == 3);
	fixture.complete(2, 30);
	assert(!later.error && later.value[0].usage.totalBytes == 30);
}
