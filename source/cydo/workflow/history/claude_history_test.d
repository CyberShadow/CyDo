module cydo.workflow.history.claude_history_test;

version (unittest):

import ae.utils.json : JSONOptional, JSONPartial, jsonParse;

import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeCodeSession, killAndAwaitExit;
import cydo.agent.drivers.claude_queue : ClaudeQueueOutcomeKind, classifyClaudeQueueRecords, claudeTwoSendMergeFixture;
import cydo.foundation.testing : TestDir;
import cydo.foundation.text.jsonl : jsonlRows;
import cydo.protocol : TranslatedEvent;

@("Claude history translates native user origins and omits human and absent origins")
unittest
{
	import std.algorithm : canFind;
	import cydo.protocol : ItemStartedEvent, translatedEventAs;
	import cydo.workflow.history.user_message_origin : UserMessageOrigin, UserMessageOriginHead,
		classifyUserMessageOrigin;

	enum prefix = `{"type":"user","uuid":"prompt","message":{"role":"user","content":"Message text"}`;
	foreach (fixture; [
		[`,"origin":{"kind":"task-notification"}`, "task-notification"],
		[`,"origin":{"kind":""}`, ""],
		[`,"origin":{"kind":"human"}`, null],
		[`,"origin":null`, null],
		["", null],
	])
	{
		auto raw = prefix ~ fixture[0] ~ "}";
		auto replay = new ClaudeCodeAgent().createHistoryReplay();
		auto events = replay.translateHistoryLine(raw, 1);
		assert(events.length == 1, raw);
		auto item = jsonParse!ItemStartedEvent(events[0].translated);
		assert(item.item_type == "user_message" && item.uuid == "prompt", raw);
		assert(item.native_origin == fixture[1], raw);
		assert(events[0].translated.canFind(`"native_origin":`) == (fixture[1] !is null), raw);
		auto head = translatedEventAs!UserMessageOriginHead(events[0].translated);
		auto origin = classifyUserMessageOrigin(head, "CYDO");
		alias Kind = UserMessageOrigin.Kind;
		assert(origin.kind == (fixture[1] is null ? Kind.human : Kind.agentInjected), raw);
		assert(origin.nativeKind == fixture[1], raw);
	}
}

@("Claude stdout echo with queue-operation text resolves to its own mirrored user row")
unittest
{
	import cydo.domain.tasks.model : TaskData, Watermark;
	import cydo.protocol : HistoryBoundary, HistoryBoundaryKind;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_tracker : JsonlTracker;
	import cydo.workflow.history.native_history : LiveHistoryContext, LiveHistoryWatchTarget,
		LiveHistoryWatchResolution;

	enum tid = 1;
	enum seq = 7;
	auto scratch = TestDir("cl");
	auto path = scratch.path ~ "/mirror.jsonl";
	enum enqueue = `{"type":"queue/operation","operation":"enqueue","content":"queue-operation"}`;
	enum dequeue = `{"type":"queue/operation","operation":"dequeue"}`;
	enum liveEcho = `{"type":"user","uuid":"prompt","isReplay":true,"message":{"role":"user","content":"queue-operation"}}`;
	enum mirrorEcho = `{"type":"user","uuid":"prompt","message":{"role":"user","content":"queue-operation"}}`;

	TaskData task = TaskData(tid, "", "");
	task.history.reset(Watermark.none());
	auto agent = new ClaudeCodeAgent();
	auto context = LiveHistoryContext(agent, NativeHistoryProfile(agent.driver, "/tmp"), "session");
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.resolveLiveHistoryWatch = (int) =>
		LiveHistoryWatchResolution.target(LiveHistoryWatchTarget(context, path));
	string[] resolved;
	tracker.onBoundaryResolved = (int, size_t eventSeq, HistoryBoundary boundary, bool publish, ulong) {
		assert(eventSeq == seq && publish && boundary.kind == HistoryBoundaryKind.user);
		resolved ~= boundary.anchor;
	};
	tracker.startJsonlWatch(tid);
	scope(exit) tracker.stopJsonlWatch(tid);
	tracker.ingestMirrorRows(tid, [enqueue, dequeue]);

	@JSONPartial static struct UserItem
	{
		string type;
		@JSONOptional string item_type;
		@JSONOptional string uuid;
	}
	auto session = new ClaudeCodeSession("true");
	scope(exit) killAndAwaitExit(session);
	TranslatedEvent[] events;
	session.onOutput = (TranslatedEvent event) {
		events ~= event;
		tracker.noteLiveBoundaryCandidate(tid, seq, event.translated, event.raw, event.sourceLine);
	};
	session.translateLiveLine(liveEcho);
	assert(events.length == 1, "stdout user echo must emit one event");
	auto item = jsonParse!UserItem(events[0].translated);
	assert(item.type == "item/started" && item.item_type == "user_message" && item.uuid == "prompt",
		"stdout user echo must retain its user item type and native identity");
	assert(resolved.length == 0, "queue rows must not resolve the canonical user item");

	tracker.ingestMirrorRows(tid, [mirrorEcho]);
	assert(resolved == ["prompt"], "the canonical mirrored row must resolve the live user item");
}

@("edited merge membership identifies a consumption echo despite interruption text")
unittest
{
	import std.array : replace;
	import cydo.workflow.history.jsonl_edit : replaceUserMessageContent;

	foreach (marker; ["[Request interrupted by user]", "[Request interrupted by user for tool use]"])
	{
		auto lines = claudeTwoSendMergeFixture.jsonlRows;
		string original;
		foreach (line; lines)
			original = line;
		auto content = claudeTwoSendMergeFixture.replace(original, replaceUserMessageContent(original, marker));
		auto result = classifyClaudeQueueRecords(content, null);
		assert(result.mergedSendUuids.length == 1);
		assert(result.outcomes[1].kind == ClaudeQueueOutcomeKind.turnStart);
		assert(result.outcomes[2].kind == ClaudeQueueOutcomeKind.turnStart);
	}
}
