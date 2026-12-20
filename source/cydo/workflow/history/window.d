module cydo.workflow.history.window;

import cydo.domain.tasks.model : HistoryStore;
import cydo.protocol.references : EventFacts, EventFlag, EventKind;

package(cydo):

struct ReplayWindow
{
	size_t start;
	size_t[] context;
	bool userBeforeWindow;
}

// Only root starts and closes affect eligibility. The reducer keeps each
// nested scope independent and never uses root results to close it. Claude
// emits abandonment immediately before its stop, with no intervening start.
private bool closesRootRow(EventFacts event)
{
	return event.kind == EventKind.turnStop || event.kind == EventKind.turnResult;
}

ReplayWindow selectReplayWindow(ref HistoryStore history, size_t maxEvents, size_t startBefore)
{
	const len = history.length;
	assert(startBefore <= len, "history window constraint exceeds history length");
	if (maxEvents == 0 || maxEvents >= len)
		return ReplayWindow.init;

	const cut = len - maxEvents;
	const limit = startBefore == 0 ? len : startBefore;
	const pivot = cut < limit ? cut : limit;

	bool assistantOpen;
	foreach_reverse (seq; 0 .. pivot)
	{
		auto event = history.factsAt(seq);
		if (event.flags & EventFlag.nested)
			continue;
		if (closesRootRow(event))
			break;
		if (event.isAssistantStart)
		{
			assistantOpen = true;
			break;
		}
	}

	ReplayWindow window;
	foreach (seq; pivot .. limit)
	{
		auto event = history.factsAt(seq);
		if (event.flags & EventFlag.nested)
			continue;
		if ((event.kind == EventKind.userStart || event.isAssistantStart)
			&& !assistantOpen)
		{
			window.start = seq;
			break;
		}
		if (closesRootRow(event))
			assistantOpen = false;
	}

	if (window.start == 0)
	{
		// Walking backward, each assistant start disqualifies all later
		// starts in that turn. An earlier close confirms the candidate.
		foreach_reverse (seq; 0 .. pivot)
		{
			auto event = history.factsAt(seq);
			if (event.flags & EventFlag.nested)
				continue;
			if (closesRootRow(event) && window.start != 0)
				break;
			if (event.isAssistantStart
				|| (event.kind == EventKind.userStart && window.start == 0))
				window.start = seq;
		}
	}

	size_t metadata = window.start;
	foreach_reverse (seq; 0 .. window.start)
	{
		auto event = history.factsAt(seq);
		if (window.context.length == 0)
		{
			if (event.kind == EventKind.sessionInit)
			{
				window.context = [seq];
				if (metadata < window.start)
					window.context ~= metadata;
			}
			else if (event.kind == EventKind.sessionMetadata && metadata == window.start)
				metadata = seq;
		}
		window.userBeforeWindow = window.userBeforeWindow || event.isConversationUser;
		if (window.context.length && window.userBeforeWindow)
			break;
	}
	if (window.context.length == 0 && metadata < window.start)
		window.context = [metadata];
	return window;
}

version (unittest)
{
	import std.string : representation;
	import ae.sys.data : Data;
	import ae.utils.array : as;
	import cydo.foundation.json : jsonParse;
	import cydo.domain.tasks.model : Watermark, extractEventFromEnvelope;
	import cydo.workflow.history.operations : HistoryBoundaryEvent;
	import cydo.workflow.history.pipeline : assertHistoryScanCandidatesMatchParse;

	private enum user = `{"type":"item/started","item_type":"user_message"}`;
	private enum assistant = `{"type":"item/started","item_type":"text"}`;
	private enum result = `{"type":"turn/result"}`;
	private enum stop = `{"type":"turn/stop"}`;
	private enum nestedStart = `{"type":"item/started","item_type":"text","parent_tool_use_id":"tool"}`;
	private enum nestedStop = `{"type":"turn/stop","parent_tool_use_id":"tool"}`;
	private enum initEvent = `{"type":"session/init"}`;
	private enum metadata = `{"type":"session/metadata"}`;
	private enum notice = `{"type":"notice"}`;

	private void assertReplayFactsMatchEvents(ref HistoryStore history)
	{
		import std.format : format;

		bool hasSessionInit;
		foreach (seq; 0 .. history.length)
		{
			HistoryBoundaryEvent event;
			history[seq].enter((scope const(ubyte)[] bytes) {
				auto raw = extractEventFromEnvelope(bytes.as!(char[]));
				if (raw.length)
					event = jsonParse!HistoryBoundaryEvent(raw);
			});
			const facts = history.factsAt(seq);
			const start = event.type == "item/started";
			const sessionInit = event.type == "session/init";
			const description = format("seq %s: %s (%s)", seq, event.type, event.item_type);
			assert(((facts.flags & EventFlag.nested) != 0) == (event.parent_tool_use_id.length != 0), description);
			assert((facts.kind == EventKind.userStart) == (start && event.item_type == "user_message"), description);
			assert(facts.isAssistantStart == (start && event.item_type != "user_message"), description);
			assert((facts.kind == EventKind.turnStop) == (event.type == "turn/stop"), description);
			assert((facts.kind == EventKind.turnResult) == (event.type == "turn/result"), description);
			assert((facts.kind == EventKind.sessionInit) == sessionInit, description);
			assert((facts.kind == EventKind.sessionMetadata) == (event.type == "session/metadata"), description);
			assert(facts.isConversationUser == event.isConversationUser, description);
			hasSessionInit |= sessionInit;
		}
		assert(history.hasSessionInit == hasSessionInit);
	}

	private HistoryStore windowTestHistory(string[] events...)
	{
		import std.algorithm : count;

		HistoryStore history;
		history.reset(Watermark.none());
		foreach (event; events)
		{
			auto envelope = `{"tid":1,"ts":42,"event":` ~ event ~ "}";
			history.appendLive(Data(envelope.representation), null);
		}
		assertReplayFactsMatchEvents(history);
		assert(assertHistoryScanCandidatesMatchParse(history).conversationUsers == events.count!(event => event == user));
		return history;
	}
}

unittest
{
	auto empty = windowTestHistory();
	assert(selectReplayWindow(empty, 1, 0) == ReplayWindow.init);
	auto history = windowTestHistory(initEvent, user, assistant);
	assert(selectReplayWindow(history, 0, 0) == ReplayWindow.init);
	assert(selectReplayWindow(history, 3, 2) == ReplayWindow.init);
	assert(selectReplayWindow(history, 4, 0) == ReplayWindow.init);
}

unittest
{
	auto history = windowTestHistory(user, assistant, assistant, stop, user, assistant);
	assert(selectReplayWindow(history, 4, 0).start == 4);
	assert(selectReplayWindow(history, 2, 0).start == 4);
}

unittest
{
	auto history = windowTestHistory(user, assistant, user, stop, assistant);
	assert(selectReplayWindow(history, 3, 0).start == 4);
}

unittest
{
	// The nested stop cannot end the open top-level message. Once that
	// message stops, the next nested start still cannot anchor a replay.
	auto history = windowTestHistory(user, assistant, nestedStop, assistant, stop,
		nestedStart, user, assistant, nestedStart);
	assert(selectReplayWindow(history, 7, 0).start == 6);
	// Counting the trailing nested entry puts the cut at the assistant start.
	assert(selectReplayWindow(history, 2, 0).start == 7);
}

unittest
{
	auto history = windowTestHistory(user, stop, assistant, assistant, user, notice);
	assert(selectReplayWindow(history, 2, 0).start == 2);
	auto noStart = windowTestHistory(initEvent, nestedStart, notice);
	assert(selectReplayWindow(noStart, 2, 0) == ReplayWindow.init);
}

unittest
{
	auto history = windowTestHistory(user, assistant, assistant, stop, user, assistant, stop);
	assert(selectReplayWindow(history, 6, 4).start == 1);
	assert(selectReplayWindow(history, 3, 4).start == 1);
	assert(selectReplayWindow(history, 2, 4).start == 1);
	assert(selectReplayWindow(history, 2, 1).start == 0);
}

unittest
{
	auto history = windowTestHistory(initEvent, metadata, initEvent, metadata, metadata,
		user, metadata);
	assert(selectReplayWindow(history, 2, 0).context == [2, 4]);
	auto olderMetadata = windowTestHistory(initEvent, metadata, initEvent, user);
	assert(selectReplayWindow(olderMetadata, 1, 0).context == [2]);
	auto noInit = windowTestHistory(metadata, user, metadata, user);
	assert(selectReplayWindow(noInit, 1, 0) == ReplayWindow(3, [2], true));
	assert(selectReplayWindow(history, 0, 0).context.length == 0);
}

unittest
{
	auto nonConversationUsers = [
		`"is_meta":true`,
		`"is_synthetic":true`,
		`"is_sidechain":true`,
		`"pending":true`,
		`"parent_tool_use_id":"tool"`,
	];
	foreach (flag; nonConversationUsers)
	{
		auto flagged = user[0 .. $ - 1] ~ "," ~ flag ~ "}";
		auto history = windowTestHistory(flagged, user);
		assert(selectReplayWindow(history, 1, 0) == ReplayWindow(1, null, false), flag);
	}
	auto earlierUser = windowTestHistory(user, initEvent, metadata, user);
	assert(selectReplayWindow(earlierUser, 1, 0) == ReplayWindow(3, [1, 2], true));
}

@("history windows can start after a turn result")
unittest
{
	auto userOnly = windowTestHistory(user, result, user, assistant, result);
	assert(selectReplayWindow(userOnly, 3, 0).start == 2);

	auto openReply = windowTestHistory(user, assistant, result, user, assistant, result);
	assert(selectReplayWindow(openReply, 3, 0).start == 3);
	assert(selectReplayWindow(openReply, 4, 0).start == 3);
	assert(selectReplayWindow(openReply, 1, 4).start == 3);
}

@("abandonment followed by a stop and root system events preserve replay cuts")
unittest
{
	enum abandoned = `{"type":"item/abandoned","item_id":"old"}`;
	enum notice = `{"type":"agent/notice","subject":"notice"}`;
	enum diagnostic = `{"type":"cydo/task_diagnostic","subject":"diagnostic"}`;
	enum stderr = `{"type":"process/stderr","text":"stderr"}`;
	auto history = windowTestHistory(
		user, assistant, abandoned, stop, notice, stderr, user, assistant,
		diagnostic, stop);
	assert(selectReplayWindow(history, 8, 0).start == 6);
	assert(selectReplayWindow(history, 5, 0).start == 6);
	assert(selectReplayWindow(history, 1, 7).start == 6);
}

@("a late Copilot nested AskUserQuestion answer reaches its row and preserves the open root")
unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent;

	auto replay = (new CopilotAgent).createHistoryReplay();
	auto history = windowTestHistory();
	int lineNum;
	void appendLine(string line)
	{
		foreach (event; replay.translateHistoryLine(line, ++lineNum))
		{
			auto envelope = `{"tid":1,"ts":42,"event":` ~ event.translated ~ "}";
			history.appendLive(Data(envelope.representation), event.raw);
		}
	}

	appendLine(`{"type":"user.message","id":"u","data":{"content":"Prompt"}}`);
	appendLine(`{"type":"assistant.turn_start","id":"start","data":{}}`);
	appendLine(`{"type":"tool.execution_start","id":"parent-start","data":{"toolCallId":"parent"}}`);
	const askStart = history.length;
	appendLine(`{"type":"tool.execution_start","id":"child-start","data":{"toolCallId":"child","parentToolCallId":"parent","toolName":"cydo-AskUserQuestion","arguments":{"questions":[{"question":"Continue?","options":[{"label":"Yes"}]}]}}}`);
	appendLine(`{"type":"assistant.turn_end","id":"turn-end","data":{}}`);
	const rootStart = history.length;
	appendLine(`{"type":"tool.execution_start","id":"root-start","data":{"toolCallId":"root"}}`);
	const lateStart = history.length;
	appendLine(`{"type":"tool.execution_complete","id":"child-done","data":{"toolCallId":"child","success":true,"result":{"content":"{\"type\":\"ask_user_question_answers\",\"answers\":[{\"question\":\"Continue?\",\"selectedOptions\":[\"Yes\"]}]}"}}}`);
	assert(history.length == lateStart + 2);
	const auto answer = history.baseAt(lateStart + 1);
	assert(answer.primary == askStart);
	assert(answer.ask.json == `{"answers":[{"question":"Continue?","selectedOptions":["Yes"]}]}`, answer.ask.json);
	appendLine(`{"type":"tool.execution_start","id":"root-other-start","data":{"toolCallId":"root-other"}}`);

	// A one-event budget puts the cut at the user message. A spurious root
	// stop would make that message eligible, dropping the still-open tool.
	assertReplayFactsMatchEvents(history);
	assert(assertHistoryScanCandidatesMatchParse(history).conversationUsers > 0);
	assert(selectReplayWindow(history, 1, 0).start == rootStart);
}

@("a late Copilot root completion preserves the next open root replay row")
unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent;

	auto replay = (new CopilotAgent).createHistoryReplay();
	auto history = windowTestHistory();
	int lineNum;
	void appendLine(string line)
	{
		foreach (event; replay.translateHistoryLine(line, ++lineNum))
		{
			auto envelope = `{"tid":1,"ts":42,"event":` ~ event.translated ~ "}";
			history.appendLive(Data(envelope.representation), event.raw);
		}
	}

	appendLine(`{"type":"user.message","id":"u","data":{"content":"Prompt"}}`);
	appendLine(`{"type":"assistant.turn_start","id":"start","data":{}}`);
	appendLine(`{"type":"tool.execution_start","id":"old-start","data":{"toolCallId":"old"}}`);
	appendLine(`{"type":"assistant.turn_end","id":"turn-end","data":{}}`);
	const rootStart = history.length;
	appendLine(`{"type":"tool.execution_start","id":"next-start","data":{"toolCallId":"next"}}`);
	appendLine(`{"type":"tool.execution_complete","id":"old-done","data":{"toolCallId":"old"}}`);
	appendLine(`{"type":"tool.execution_start","id":"last-start","data":{"toolCallId":"last"}}`);

	assertReplayFactsMatchEvents(history);
	assert(assertHistoryScanCandidatesMatchParse(history).conversationUsers > 0);
	assert(selectReplayWindow(history, 1, 0).start == rootStart);
}

@("Shared window reference streams preserve stamped bases at every selected cut")
unittest
{
	import std.algorithm : sort, uniq;
	import std.array : array;
	import std.format : format;
	import cydo.foundation.json : JSONFragment, JSONPartial;
	import cydo.protocol : Base;

	@JSONPartial static struct Frame
	{
		size_t seq;
		JSONFragment event, base, anchor_base, row_base;
	}

	@JSONPartial static struct Stream
	{
		string name, driver;
		Frame[] frames;
		size_t[] cuts;
	}

	foreach (stream; jsonParse!(Stream[])(import("window-reference-streams.json")))
	{
		HistoryStore history;
		history.reset(Watermark.none());
		history.configureDriver(stream.driver);
		foreach (frame; stream.frames)
		{
			assert(frame.seq == history.length, stream.name);
			auto envelope = format(`{"tid":1,"ts":%s,"event":%s}`, frame.seq, frame.event.json);
			history.appendLive(Data(envelope.representation), null);
			auto actual = history.baseAt(frame.seq);
			assert(Base.wire(actual.primary).json == frame.base.json,
				format("%s, seq %s: primary base was %s, expected %s",
					stream.name, frame.seq, Base.wire(actual.primary).json, frame.base.json));
			assert(Base.wire(actual.anchor).json == frame.anchor_base.json,
				format("%s, seq %s: anchor base was %s, expected %s",
					stream.name, frame.seq, Base.wire(actual.anchor).json, frame.anchor_base.json));
			assert(Base.wire(actual.row).json == frame.row_base.json,
				format("%s, seq %s: row base was %s, expected %s",
					stream.name, frame.seq, Base.wire(actual.row).json, frame.row_base.json));
		}

		assertReplayFactsMatchEvents(history);
		assert(assertHistoryScanCandidatesMatchParse(history).conversationUsers > 0, stream.name);
		size_t[] starts = [0];
		foreach (budget; 1 .. history.length)
			starts ~= selectReplayWindow(history, budget, 0).start;
		assert(starts.sort.uniq.array == stream.cuts,
			format("%s: selected cuts %s, expected %s", stream.name, starts, stream.cuts));
		if (stream.name == "S1: split nested context owner")
			assert(selectReplayWindow(history, 3, 0).start == 3, stream.name);
	}
}
