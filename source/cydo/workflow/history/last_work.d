module cydo.workflow.history.last_work;

version (unittest) import cydo.foundation.testing : TestDir;

import std.datetime.stopwatch : StopWatch;
import std.logger : errorf, infof;
import std.typecons : Nullable;

import ae.utils.time.types : AbsTime;

import cydo.agent.contract : Agent, TaskHistoryResolution, TaskHistoryResolutionKind;
import cydo.domain.tasks.model : TaskData;
import cydo.foundation.platform.reverse_lines : foreachLineReverse;

Nullable!AbsTime lastWorkRecordTime(Agent agent, string path)
{
	Nullable!AbsTime result;
	foreachLineReverse(path, line => (result = agent.workRecordTime(line)).isNull);
	return result;
}

/// Fill lastActive for rows persisted before it was recorded at work boundaries.
/// Virtual rows take their timestamps from native discovery and live activity;
/// 0 means unknown and is never recovered here.
/// Logs a summary when it recovered anything.
void recoverLastActive(
	scope void delegate(scope void delegate(ref TaskData)) forEachTask,
	scope TaskHistoryResolution delegate(int tid) resolveHistory,
	scope void delegate(int tid, long lastActive) persistLastActive)
{
	StopWatch sw;
	sw.start();
	size_t recovered, scanned;
	forEachTask((ref TaskData td) {
		if (td.resource.isVirtual)
			return;
		if (td.lastActive != 0)
			return;

		++recovered;
		auto resolution = resolveHistory(td.tid);
		auto lastActive = td.createdAt;
		final switch (resolution.kind)
		{
			case TaskHistoryResolutionKind.access:
				auto access = resolution.requireAccess();
				if (!access.isDriverServed)
				{
					auto path = access.path;
					++scanned;
					Nullable!AbsTime workTime;
					try
						workTime = lastWorkRecordTime(access.agent, path);
					catch (Exception e)
					{
						errorf("last_active recovery for task %d failed: %s", td.tid, e.msg);
						td.lastActive = td.createdAt;
						return;
					}
					if (!workTime.isNull)
						lastActive = workTime.get.stdTime;
				}
				break;
			case TaskHistoryResolutionKind.noSession:
				break;
			case TaskHistoryResolutionKind.orphanAgent:
			case TaskHistoryResolutionKind.missingResource:
			case TaskHistoryResolutionKind.unavailable:
				td.lastActive = td.createdAt;
				return;
		}
		persistLastActive(td.tid, lastActive);
		td.lastActive = lastActive;
	});
	if (recovered != 0)
		infof("Recovered last_active for %d tasks (%d transcripts scanned) in %d ms",
			recovered, scanned, sw.peek.total!"msecs");
}

unittest
{
	import std.datetime : SysTime;
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto scratch = TestDir("lw");
	auto path = buildPath(scratch.path, "cydo-last-claude-work");
	scope (exit) remove(path);
	auto agent = new ClaudeCodeAgent;
	enum bookkeeping =
		"{\"type\":\"last-prompt\"}\n"
		~ "{\"type\":\"mode\"}\n"
		~ "{\"type\":\"session-owner\"}\n"
		~ "{\"type\":\"cost-state\"}\n"
		~ "{\"type\":\"attachment\",\"timestamp\":\"2026-03-30T16:00:00Z\"}\n";

	write(path,
		"{\"type\":\"user\",\"timestamp\":\"2026-03-30T12:00:00Z\"}\n"
		~ "{\"type\":\"assistant\",\"timestamp\":\"2026-03-30T13:00:00Z\"}\n"
		~ "{\"type\":\"assistant\",\"timestamp\":\"2026-03-30T14:00:00Z\"}\n"
		~ bookkeeping);
	assert(lastWorkRecordTime(agent, path).get.stdTime
		== SysTime.fromISOExtString("2026-03-30T14:00:00Z").stdTime);

	write(path, bookkeeping);
	assert(lastWorkRecordTime(agent, path).isNull);
}
