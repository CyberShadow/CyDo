module cydo.workflow.history.claude_history_test;

version (unittest):

import cydo.foundation.json : JSONOptional, JSONPartial, jsonParse;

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
	import cydo.agent.contract : LiveHistoryContext, LiveHistoryWatchTarget, LiveHistoryWatchResolution;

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

@("Claude transcript capture drains respect the live run tail")
unittest
{
	import cydo.domain.tasks.model : ResourceRunTail;
	import std.json : parseJSON;
	import cydo.foundation.json : toJson;
	import cydo.agent.contract : HistoryReplay, HistoryTarget, ResourceDiscovery, TaskResource;
	import cydo.protocol : TaskResourceKind;
	import cydo.foundation.text.jsonl : jsonlRows;

	struct CaptureResource
	{
		string id;
		string disk;
		size_t flushes;
	}

	void check(string capture, string owner, CaptureResource[] resources)
	{
		struct Replay
		{
			ResourceRunTail tail;
			HistoryReplay history;
			TranslatedEvent[] events;
			size_t flushed;
		}
		Replay[string] replays;
		auto agent = new ClaudeCodeAgent;
		foreach (resource; resources)
			replays[resource.id] = Replay(history: agent.createHistoryReplay(
				HistoryTarget(TaskResourceKind.claude_subagent, resource.id)));

		auto session = new ClaudeCodeSession("true", owner);
		scope (exit) killAndAwaitExit(session);
		size_t observations;
		session.onResourceDiscovered = (ref ResourceDiscovery discovery) {
			if (!discovery.toolUseId.length)
				return false;
			auto replay = discovery.resource.id in replays;
			assert(replay !is null);
			replay.tail.observe(discovery.runId, discovery.runState);
			observations++;
			return true;
		};
		session.onResourceRows = (TaskResource source, string[] rows) {
			auto replay = source.id in replays;
			assert(replay !is null && replay.tail.holds);
			foreach (row; rows)
				replay.events ~= replay.history.translateHistoryLine(row, 0);
		};
		session.onOutput = (TranslatedEvent event) {
			if (agent.isTurnResult(event.translated))
				foreach (ref replay; replays)
					if (replay.tail.deliver())
					{
						replay.events ~= replay.history.flushHistoryReplay();
						replay.flushed++;
					}
		};
		foreach (line; capture.jsonlRows)
			session.translateLiveLine(line);
		foreach (resource; resources)
		{
			auto disk = agent.createHistoryReplay(HistoryTarget(TaskResourceKind.claude_subagent, resource.id));
			TranslatedEvent[] expected;
			foreach (line; resource.disk.jsonlRows)
				expected ~= disk.translateHistoryLine(line, 0);
			expected ~= disk.finishHistoryReplay();
			auto actual = &replays[resource.id];
			assert(actual.flushed == resource.flushes, resource.id);
			assert(!actual.tail.holds);
			assert(expected.length == actual.events.length, resource.id);
			foreach (i, ref event; actual.events)
			{
				assert(parseJSON(event.translated) == parseJSON(expected[i].translated), resource.id);
				assert(event.ts == expected[i].ts, resource.id);
			}
		}

		auto id = resources[0].id;
		session.translateLiveLine(`{"type":"system","subtype":"task_started","task_type":"local_agent",`
			~ `"task_id":` ~ toJson(id) ~ `,"description":"Revived","run_id":"next"}`);
		auto before = observations;
		session.translateLiveLine(`{"type":"system","subtype":"task_notification","status":"completed",`
			~ `"task_id":` ~ toJson(id) ~ `,"run_id":"previous"}`);
		assert(observations == before, "Stale notifications must never reach the run tail");
		assert(!replays[id].tail.deliver());
	}

	check(import("claude-virtual/steered-frames.jsonl"), "93faf324-bb26-4089-b33b-d01f78ee0e00",
		[CaptureResource("a568ac5be151401a4", import("claude-virtual/steered.jsonl"), 1)]);
	check(import("claude-virtual/revived-live-routing.jsonl"), "bf744ec4-a162-47c2-9674-9af17b75f05e",
		[CaptureResource("aed2b82bd39699839", import("claude-virtual/revived.jsonl"), 2)]);
	check(import("claude-virtual/nested-live-routing.jsonl"), "baa8b8e5-bc3f-4477-8518-7250fc10c10f", [
		CaptureResource("afaa7ab59854c8f71", import("claude-virtual/bash.jsonl"), 1),
		CaptureResource("aa16c6e389830d865", import("claude-virtual/nested-parent.jsonl"), 1),
		CaptureResource("af7d5bd0d343db74f", import("claude-virtual/nested-child.jsonl"), 1),
	]);
}
