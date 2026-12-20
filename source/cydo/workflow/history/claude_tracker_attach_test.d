module cydo.workflow.history.claude_tracker_attach_test;

version (unittest):

import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.foundation.testing : TestDir;
import cydo.protocol : TranslatedEvent;
import cydo.workflow.history.claude_history_test : legacyThinking, legacySummary, legacyToolUse;

@("Claude tracker attaches across a legacy summary inside an API message")
unittest
{
	import std.array : join;
	import std.file : write;
	import cydo.agent.contract : LiveHistoryContext, LiveHistoryWatchResolution, LiveHistoryWatchTarget;
	import cydo.domain.tasks.model : TaskData, Watermark;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_tracker : ClaudeLaunchBaseline, JsonlTracker;

	auto scratch = TestDir("cl");
	auto path = scratch.path ~ "/history.jsonl";
	write(path, [legacyThinking, legacySummary, legacyToolUse].join("\n") ~ "\n");
	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	auto agent = new ClaudeCodeAgent();
	auto context = LiveHistoryContext(agent, NativeHistoryProfile(agent.driver, scratch.path), "session");
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.resolveLiveHistoryWatch = (int) =>
		LiveHistoryWatchResolution.target(LiveHistoryWatchTarget(context, path));
	string[] diagnostics;
	tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
	bool publishedTool;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) {
		publishedTool |= row == legacyToolUse;
	};
	scope(exit) tracker.stopJsonlWatch(1);
	tracker.startClaudeFeed(1, ClaudeLaunchBaseline.read(path));
	assert(diagnostics.length == 0, diagnostics.join("\n"));
	assert(publishedTool, "Attach should publish the tool-use row");
}

@("Claude feed attaches from the launch baseline when init reports another project's CWD")
unittest
{
	import std.array : join;
	import std.datetime.systime : SysTime;
	import std.exception : assertThrown;
	import std.file : mkdirRecurse, setTimes, write;
	import std.path : buildPath;
	import cydo.agent.contract : LiveHistoryContext, LiveHistoryWatchResolution, LiveHistoryWatchTarget;
	import cydo.domain.tasks.model : TaskData, Watermark;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_tracker : ClaudeLaunchBaseline, JsonlTracker;

	enum id = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
	enum movedCwd = "/home/user/proj-moved";
	auto scratch = TestDir("cl");
	auto originalDir = buildPath(scratch.path, "projects", "-home-user-proj");
	auto movedDir = buildPath(scratch.path, "projects", "-home-user-proj-moved");
	mkdirRecurse(originalDir);
	mkdirRecurse(movedDir);
	auto original = buildPath(originalDir, id ~ ".jsonl");
	auto duplicate = buildPath(movedDir, id ~ ".jsonl");
	auto rows = [legacyThinking, legacyToolUse];
	write(original, rows.join("\n") ~ "\n");

	foreach (hasDuplicate; [false, true])
	{
		auto agent = new ClaudeCodeAgent();
		auto profile = NativeHistoryProfile(agent.driver, scratch.path);
		agent.registerHistoryPath(id, original, profile);
		if (hasDuplicate)
		{
			write(duplicate, "");
			auto older = SysTime.fromUnixTime(1_000_000);
			auto newer = SysTime.fromUnixTime(2_000_000);
			setTimes(original, older, older);
			setTimes(duplicate, newer, newer);
		}
		import cydo.workflow.history.native_history : prepareHistoryIndexForTest;
		prepareHistoryIndexForTest(agent, profile);
		auto baseline = ClaudeLaunchBaseline.read(agent.historyPath(id, profile));
		if (hasDuplicate)
			assertThrown(agent.registerLiveHistoryPath(id, movedCwd, profile));
		else
			agent.registerLiveHistoryPath(id, movedCwd, profile);
		assert(agent.historyPath(id, profile) == baseline.path);

		auto task = TaskData(1, "", "");
		task.history.reset(Watermark.atBytes(0));
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(
			LiveHistoryWatchTarget(LiveHistoryContext(agent, profile, id, true), agent.historyPath(id, profile)));
		tracker.onHistoryError = (int, string body) { assert(false, body); };
		string[] received;
		tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { received ~= row; };
		scope(exit) tracker.stopJsonlWatch(1);
		tracker.startClaudeFeed(1, baseline);
		assert(received == rows);
	}
}
