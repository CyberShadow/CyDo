module cydo.workflow.history.last_work_recovery_test;

version (unittest):

import core.lifetime : move;
import std.datetime : SysTime;
import std.file : write;
import std.path : buildPath;

import cydo.agent.contract : HistoryAccess, HistoryTarget, TaskHistoryResolution,
	TaskResource, UnavailableHistory, UnavailableHistoryKind;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.drivers.codex : CodexAgent;
import cydo.domain.tasks.model : TaskData;
import cydo.foundation.testing : TestDir;
import cydo.protocol : TaskResourceKind;
import cydo.runtime.launch.types : NativeHistoryProfile;
import cydo.workflow.history.last_work : recoverLastActive;

@("recover last activity from history and persist only successful recoveries in visit order")
unittest
{
	auto scratch = TestDir("last-work-recovery");
	auto transcript = buildPath(scratch.path, "session.jsonl");
	auto missing = buildPath(scratch.path, "missing.jsonl");
	enum lastWork = "2026-03-30T14:00:00Z";
	write(transcript,
		`{"type":"user","timestamp":"2026-03-30T13:00:00Z"}` ~ "\n"
		~ `{"type":"assistant","timestamp":"` ~ lastWork ~ `"}` ~ "\n"
		~ `{"type":"attachment","timestamp":"2026-03-30T16:00:00Z"}` ~ "\n");
	const workTime = SysTime.fromISOExtString(lastWork).stdTime;

	auto claude = new ClaudeCodeAgent;
	auto claudeProfile = NativeHistoryProfile(claude.driver, scratch.path);
	auto codex = new CodexAgent;
	auto codexProfile = NativeHistoryProfile(codex.driver, scratch.path);
	alias Resolution = TaskHistoryResolution;

	// Resource access can resolve before its transcript exists. Whole-session
	// access requires an existing readable file at resolution time.
	auto missingAccess = HistoryAccess(claude, claudeProfile, "owner-session", missing,
		HistoryTarget(TaskResourceKind.claude_subagent, "subagent-id"));

	auto resolutions = [
		Resolution.noSession(),
		Resolution.unavailable(UnavailableHistory(UnavailableHistoryKind.context,
			"claude", "unavailable-session", "Profile root unavailable")),
		Resolution.access(HistoryAccess(claude, claudeProfile, "claude-session", transcript)),
		Resolution.orphanAgent("removed-agent", "orphan-session"),
		Resolution.access(missingAccess),
		Resolution.access(HistoryAccess.driverServed(codex, codexProfile, "codex-thread")),
	];

	// Visit tasks in an order distinct from task ID order.
	auto tids = [31, 92, 48, 15, 73, 26, 54];
	auto tasks = new TaskData[tids.length];
	foreach (i, tid; tids)
	{
		auto task = TaskData(tid, "test-workspace", scratch.path);
		task.createdAt = 100 + cast(long) i;
		tasks[i] = move(task);
	}
	tasks[$ - 1].lastActive = 500;

	struct PersistedActivity
	{
		int tid;
		long lastActive;
	}
	int[] resolved;
	PersistedActivity[] persisted;
	recoverLastActive(
		(scope void delegate(ref TaskData) visit) {
			foreach (ref task; tasks)
				visit(task);
		},
		(int tid) {
			resolved ~= tid;
			foreach (i, resolution; resolutions)
				if (tids[i] == tid)
					return resolution;
			assert(0, "Recovery resolved history for a task with lastActive already set");
		},
		(int tid, long lastActive) {
			persisted ~= PersistedActivity(tid, lastActive);
		},
	);

	assert(resolved == tids[0 .. $ - 1]);
	auto expected = [100L, 101L, workTime, 103L, 104L, 105L, 500L];
	foreach (i, ref task; tasks)
		assert(task.lastActive == expected[i]);
	assert(persisted == [
		PersistedActivity(31, 100),
		PersistedActivity(48, workTime),
		PersistedActivity(26, 105),
	]);
}

@("recovery skips virtual rows")
unittest
{
	auto kinds = [
		TaskResource(TaskResourceKind.claude_subagent, "a"),
		TaskResource(TaskResourceKind.claude_pre_undo, "u"),
		TaskResource(TaskResourceKind.codex_thread, "t"),
	];
	auto tasks = new TaskData[kinds.length];
	foreach (i, res; kinds)
	{
		auto task = TaskData(cast(int) (i + 1), "test-workspace", "/repo");
		task.resource = res;
		tasks[i] = move(task);
	}

	bool persisted;
	recoverLastActive(
		(scope void delegate(ref TaskData) visit) {
			foreach (ref task; tasks)
				visit(task);
		},
		delegate TaskHistoryResolution(int) {
			assert(0, "Recovery must not resolve history for virtual rows");
		},
		(int, long) {
			persisted = true;
		},
	);

	assert(!persisted);
	foreach (ref task; tasks)
		assert(task.lastActive == 0);
}
