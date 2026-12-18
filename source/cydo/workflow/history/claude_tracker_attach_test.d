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
	import cydo.workflow.history.jsonl_tracker : JsonlTracker;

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
	tracker.startJsonlWatch(1);
	assert(diagnostics.length == 0, diagnostics.join("\n"));
	assert(publishedTool, "Attach should publish the tool-use row");
}
