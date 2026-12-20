module cydo.workflow.history.outline_test;

version (unittest):

import std.algorithm : filter;
import std.array : array;
import std.conv : to;
import std.format : format;
import std.json : parseJSON;
import std.string : lineSplitter, representation;
import std.typecons : Nullable;

import ae.sys.data : Data;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse;
import cydo.agent.contract : HistoryReplay;
import cydo.protocol : Base, TranslatedEvent;
import cydo.protocol.references : EventFacts;
import cydo.protocol.user_event : UserEventInput;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.drivers.pi : PiAgent;
import cydo.domain.tasks.model : HistoryStore, Watermark;
import cydo.workflow.history.outline :
	historyOutline, isOutlineWhitespaceOnly, outlineTextPrefix;
import cydo.workflow.history.window : selectReplayWindow;
import cydo.workflow.system_message_normalizer : SystemMessageNormalizer, SystemMessageNormalizerHost;

@("Shared JavaScript outline text vectors")
unittest
{
	static struct Vector
	{
		string name, text, prefix;
		bool whitespace;
	}

	// These vectors contain valid Unicode only. The D decoder rejects lone
	// surrogates, while the JavaScript prefix helper iterates with for-of.
	foreach (vector; jsonParse!(Vector[])(import("outline-text-vectors.json")))
	{
		assert(outlineTextPrefix(vector.text) == vector.prefix, vector.name);
		assert(isOutlineWhitespaceOnly(vector.text) == vector.whitespace, vector.name);
	}
}

private struct OutlineFixture
{
	static struct Frame
	{
		size_t seq;
		JSONFragment envelope;
		@JSONOptional JSONFragment stored;
	}

	static struct Entry
	{
		int origin;
		string kind, text, label;
		bool label_is_preview, markdown, steering, synthetic;
		int question_count;
		@JSONOptional Nullable!int row;
		@JSONOptional string native_origin;
	}

	string name, driver;
	Frame[] envelopes;
	Entry[] entries;
}

private SystemMessageNormalizer outlineNormalizer()
{
	return new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => "SYSTEM",
		projectPathForTask: (int tid) => "",
		parentTid: (int tid) => 5,
		loadTemplateText: (string name, string project) {
			assert(name == "prompts/follow_up_from_parent.md", name);
			return "Context: {{ message }}";
		}));
}

private HistoryStore emptyHistory(string driver)
{
	HistoryStore history;
	history.reset(Watermark.none());
	history.configureDriver(driver);
	return history;
}

private OutlineFixture[] outlineFixtures()
{
	OutlineFixture[] fixtures;
	foreach (line; import("outline-streams.jsonl").lineSplitter)
		fixtures ~= jsonParse!OutlineFixture(line);
	assert(fixtures.length > 0);
	return fixtures;
}

private HistoryStore fixtureHistory(ref OutlineFixture fixture, SystemMessageNormalizer normalizer)
{
	auto history = emptyHistory(fixture.driver);
	foreach (frame; fixture.envelopes)
	{
		// Some reference fixtures begin above zero or omit unrelated events.
		assert(history.length <= frame.seq, fixture.name);
		while (history.length < frame.seq)
		{
			auto seq = history.appendLive(Data(`{"event":{}}`.representation), null);
			assert(history.baseAt(seq) == Base.init && history.factsAt(seq) == EventFacts.init);
		}
		@JSONPartial static struct Envelope { JSONFragment event; }
		auto stored = frame.stored.json is null ? frame.envelope : frame.stored;
		auto event = jsonParse!Envelope(stored.json).event.json;
		if (event !is null)
		{
			auto normalized = normalizer.normalizeKnownSystemMessageMeta(event.idup);
			if (frame.stored.json is null)
				assert(normalized == event, fixture.name);
			else
				assert(parseJSON(normalized) == parseJSON(jsonParse!Envelope(frame.envelope.json).event.json), fixture.name);
		}
		history.appendLive(Data(stored.json.idup.representation), null);
	}
	return history;
}

@("History outline matches the raw full-replay browser capture")
unittest
{
	foreach (fixture; outlineFixtures())
	{
		auto normalizer = outlineNormalizer();
		auto history = fixtureHistory(fixture, normalizer);
		auto replayMeta = (ref const UserEventInput event) => normalizer.replayMetaJson(event);
		auto actual = historyOutline(history, history.length, replayMeta);
		assert(actual.length == fixture.entries.length,
			format("%s: got %s, expected %s", fixture.name, actual, fixture.entries));
		foreach (i, entry; actual)
		{
			auto captured = OutlineFixture.Entry(entry.origin, entry.kind.to!string, entry.text,
				entry.label, entry.label_is_preview, entry.markdown, entry.steering, entry.synthetic,
				entry.question_count, entry.row, entry.native_origin);
			assert(captured == fixture.entries[i],
				format("%s, entry %s: got %s, expected %s",
					fixture.name, i, captured, fixture.entries[i]));
		}
	}
}

@("Every outline cut partitions the surviving full-history entries by origin")
unittest
{
	foreach (fixture; outlineFixtures())
	{
		auto normalizer = outlineNormalizer();
		auto history = fixtureHistory(fixture, normalizer);
		auto replayMeta = (ref const UserEventInput event) => normalizer.replayMetaJson(event);
		auto full = historyOutline(history, history.length, replayMeta);
		foreach (cut; 0 .. history.length)
		{
			auto expected = full.filter!(entry => entry.origin < cut).array;
			assert(historyOutline(history, cut, replayMeta) == expected,
				format("%s, cut %s", fixture.name, cut));
		}
	}
}

@("History outline carries native user origins through the replay cut")
unittest
{
	enum prefix = [
		`{"type":"item/started","item_type":"user_message","uuid":"direct","text":"Direct","native_origin":"peer"}`,
		`{"type":"item/started","item_type":"user_message","uuid":"enqueue-1","pending":true,"text":"Typed consumption"}`,
		`{"type":"item/started","item_type":"user_message","uuid":"enqueue-2","pending":true,"text":"Queued"}`,
		`{"type":"item/started","item_type":"user_message","uuid":"echo-2","native_submission_uuid":"enqueue-2","text":"Late origin"}`,
	];
	enum updates = [
		`{"type":"user_message/consumed","uuid":"enqueue-1","consumed_as":"steering","native_uuid":"command-1","native_origin":"coordinator"}`,
		`{"type":"user_message/origin","uuid":"echo-2","native_uuid":"command-1","native_origin":"subagent"}`,
		`{"type":"user_message/origin","uuid":"enqueue-other","native_uuid":"enqueue-2","native_origin":"subagent"}`,
	];
	enum matching = `{"type":"user_message/origin","uuid":"echo-2","native_uuid":"enqueue-2","native_origin":"task-notification"}`;
	auto history = emptyHistory("claude");
	void append(string event)
	{
		history.appendLive(Data((`{"event":` ~ event ~ "}").representation), null);
	}
	auto normalizer = outlineNormalizer();
	auto replayMeta = (ref const UserEventInput event) => normalizer.replayMetaJson(event);

	foreach (event; prefix ~ updates)
		append(event);

	auto before = historyOutline(history, prefix.length, replayMeta);
	assert(before.length == 3);
	assert(before[0].origin == 0 && before[0].native_origin == "peer");
	assert(before[1].origin == 1 && before[1].native_origin == "coordinator");
	assert(before[2].origin == 3 && before[2].native_origin is null);

	append(matching);
	assert(history.baseAt(history.length - 1).primary == 3);
	auto after = historyOutline(history, prefix.length, replayMeta);
	assert(after.length == 3);
	assert(after[0 .. 2] == before[0 .. 2]);
	assert(after[2].origin == 3 && after[2].native_origin == "task-notification");
}

@("A cold outline cut only opens payloads needed by the prefix")
unittest
{
	import cydo.domain.tasks.model : historyStoreFullTraversals;
	import cydo.protocol : HistoryOutlineKind;

	enum prefix = [
		`{"type":"item/started","item_type":"user_message","uuid":"original","text":"Original prompt"}`,
		`{"type":"item/started","item_type":"user_message","uuid":"side-user","is_sidechain":true,"text":"Sidechain prompt"}`,
		`{"type":"item/started","item_type":"user_message","uuid":"nested-user","parent_tool_use_id":"tool","text":"Nested prompt"}`,
		`{"type":"item/started","item_type":"text","item_id":"late-side-text","text":"Text before sidechain mark"}`,
		`{"type":"turn/delta","is_sidechain":true}`,
		`{"type":"item/started","item_type":"text","item_id":"side-text","text":"Sidechain text"}`,
		`{"type":"turn/stop"}`,
		`{"type":"item/started","item_type":"text","item_id":"abandoned","text":"Abandoned text"}`,
		`{"type":"item/started","item_type":"text","item_id":"main","text":"Early"}`,
	];
	enum suffix = [
		`{"type":"item/started","item_type":"text","item_id":"suffix","text":"Suffix text on the main row"}`,
		`{"type":"item/delta","item_id":"suffix","delta_type":"text_delta","content":" and its delta"}`,
		`{"type":"item/delta","item_id":"main","delta_type":"text_delta","content":" and late"}`,
		`{"type":"item/started","item_type":"user_message","uuid":"echo","native_submission_uuid":"original","text":"Echo"}`,
		`{"type":"item/started","item_type":"user_message","uuid":"suffix-user","text":"Unavailable template"}`,
		`{"type":"item/abandoned","item_id":"abandoned"}`,
	];
	auto history = emptyHistory("claude");
	foreach (event; prefix ~ suffix)
		history.appendLive(Data((`{"event":` ~ event ~ "}").representation), null);

	assert(history.baseAt(4).row == 3);
	assert(history.baseAt(prefix.length + 2).primary == prefix.length - 1);
	assert(history.baseAt(prefix.length + 3).primary == 0);
	assert(history.baseAt(history.length - 1).primary == 7);

	size_t normalizations;
	auto opens = historyStoreFullTraversals;
	auto entries = historyOutline(history, prefix.length, (ref const UserEventInput event) {
		++normalizations;
		if (event.text.json == `"Unavailable template"`)
			throw new Exception("Test template I/O failure");
		return cast(string) null;
	});

	assert(normalizations == 0);
	// Only the main text start and its suffix delta are opened.
	assert(historyStoreFullTraversals - opens == 2);
	assert(entries.length == 1);
	assert(entries[0].kind == HistoryOutlineKind.agent);
	assert(entries[0].origin == prefix.length - 1);
	assert(entries[0].text == "Early and late");
}

@("A visible outline echo inherits receipt metadata through a replaced echo")
unittest
{
	import cydo.domain.tasks.model : historyStoreFullTraversals;
	import cydo.protocol : HistoryOutlineKind;

	enum frames = [
		`{"browser_nonce":"client","unconfirmedUserEvent":{"type":"item/started","item_type":"user_message","pending":true,"meta":[{"label":"Receipt label","bodyVar":"body","vars":{"body":"Receipt body"}}]}}`,
		`{"event":{"type":"item/started","item_type":"user_message","uuid":"client","text":"First echo"}}`,
		`{"event":{"type":"item/started","item_type":"user_message","uuid":"visible","native_submission_uuid":"client","text":"Visible echo"}}`,
		`{"event":{"type":"item/started","item_type":"user_message","uuid":"cancelled","pending":true,"text":"Cancelled prompt"}}`,
		`{"event":{"type":"user_message/consumed","uuid":"cancelled","consumed_as":"cancelled"}}`,
	];
	auto history = emptyHistory("claude");
	foreach (frame; frames)
		history.appendLive(Data(frame.representation), null);

	assert(history.baseAt(1).primary == 0);
	assert(history.baseAt(2).primary == 1);
	assert(history.baseAt(4).primary == 3);

	size_t normalizations;
	auto opens = historyStoreFullTraversals;
	auto entries = historyOutline(history, history.length, (ref const UserEventInput event) {
		++normalizations;
		return cast(string) null;
	});

	assert(entries.length == 1);
	assert(entries[0].kind == HistoryOutlineKind.user && entries[0].origin == 2);
	assert(entries[0].label == "Receipt label" && entries[0].text == "Receipt body");
	assert(!entries[0].label_is_preview);
	assert(normalizations == 0);
	assert(historyStoreFullTraversals - opens == 1);
}

@("Textless outline entries serialize empty text")
unittest
{
	import cydo.foundation.json : toJson;
	import cydo.protocol : HistoryOutlineKind;
	import std.algorithm : canFind;

	enum frames = [
		`{"type":"item/started","item_type":"user_message","uuid":"image","content":[{"type":"image","data":"aA==","media_type":"image/png"}]}`,
		`{"type":"item/started","item_type":"tool_use","item_id":"ask","name":"AskUserQuestion","tool_server":"cydo","tool_source":"mcp","input":{"questions":[{"question":"","options":[]}]}}`,
		`{"type":"item/result","item_id":"ask","content":[{"type":"text","text":"{\"type\":\"ask_user_question_answers\",\"answers\":[{\"question\":\"\",\"selectedOptions\":[\"\"],\"customText\":\" \"}]}"}]}`,
	];
	auto history = emptyHistory("claude");
	foreach (event; frames)
		history.appendLive(Data((`{"event":` ~ event ~ "}").representation), null);

	auto entries = historyOutline(history, history.length,
		(ref const UserEventInput event) => cast(string) null);

	assert(entries.length == 3);
	assert(entries[0].kind == HistoryOutlineKind.user);
	assert(entries[1].kind == HistoryOutlineKind.question);
	assert(entries[2].kind == HistoryOutlineKind.answer);
	// A null D string equals "", but reaches the browser as JSON null.
	foreach (entry; entries)
		assert(toJson(entry).canFind(`"text":""`), toJson(entry));
}

@("Outline preserves the selected receipt text after history disposal")
unittest
{
	import core.memory : GC;
	import std.range : repeat;

	enum body = "Original receipt body";
	string receipt = `{"browser_nonce":"client","unconfirmedUserEvent":`
		~ `{"type":"item/started","item_type":"user_message","pending":true,`
		~ `"meta":[{"label":"Receipt label","bodyVar":"body","vars":{"body":"`
		~ body ~ `"}}]},"padding":"` ~ 'x'.repeat(1024 * 1024).array.idup ~ `"}`;
	enum echo = `{"event":{"type":"item/started","item_type":"user_message",`
		~ `"uuid":"client","text":"Echo body"}}`;
	string text;
	{
		auto history = emptyHistory("claude");
		history.appendLive(Data(receipt.representation), null);
		history.appendLive(Data(echo.representation), null);
		auto entries = historyOutline(history, history.length, (ref const UserEventInput) => cast(string) null);
		assert(entries.length == 1);
		text = entries[0].text;
	}

	assert(text == body);
	assert(GC.addrOf(text.ptr) is text.ptr);
}

@("A replay window can include every outline origin in recorded histories")
unittest
{
	bool check(string name, string driver, HistoryReplay replay, string transcript)
	{
		auto history = emptyHistory(driver);
		void append(TranslatedEvent[] events)
		{
			foreach (event; events)
			{
				auto envelope = `{"tid":1,"ts":42,"event":` ~ event.translated ~ "}";
				history.appendLive(Data(envelope.representation), event.raw);
			}
		}

		int lineNumber;
		foreach (line; transcript.lineSplitter)
			append(replay.translateHistoryLine(line, ++lineNumber));
		if (replay.finishHistoryReplay)
			append(replay.finishHistoryReplay());

		auto normalizer = outlineNormalizer();
		auto entries = historyOutline(history, history.length,
			(ref const UserEventInput event) => normalizer.replayMetaJson(event));
		assert(entries.length, name);
		bool hasWindowedReplay;
		foreach (entry; entries)
		{
			auto origin = cast(size_t) entry.origin;
			assert(origin < history.length, name);
			auto window = selectReplayWindow(history, history.length - origin, origin + 1);
			hasWindowedReplay |= window.start > 0;
			assert(window.start <= origin, format("%s, origin %s, start %s", name, origin, window.start));
		}
		return hasWindowedReplay;
	}

	bool hasWindowedReplay = check("Claude repeated user UUID", "claude", (new ClaudeCodeAgent).createHistoryReplay(),
		import("claude-repeated-user-uuid.ldjson"));
	hasWindowedReplay |= check("Pi retries", "pi", (new PiAgent).createHistoryReplay(), import("pi/retries.jsonl"));
	hasWindowedReplay |= check("Pi aborted tool", "pi", (new PiAgent).createHistoryReplay(), import("pi/aborted-tool.jsonl"));
	assert(hasWindowedReplay);
}

@("Outline memo retries failed entries and is cleared by history resets")
unittest
{
	import cydo.foundation.json : toJson;
	import cydo.domain.storage.persistence : LoadedHistory;
	import cydo.foundation.system.known_messages :
		KnownSystemMessageKind, followUpFromParentSubject, wrapKnownSystemMessage;
	import std.algorithm.mutation : move;
	import std.exception : assertThrown, collectException;

	enum start = `{"event":{"type":"item/started","item_type":"user_message","text":`;
	auto reminder = wrapKnownSystemMessage("SYSTEM",
		KnownSystemMessageKind.postCompactionTaskModeReminder, "Reminder");
	auto followUp = wrapKnownSystemMessage("SYSTEM", KnownSystemMessageKind.followUpFromParent,
		"Context: Follow-up details", followUpFromParentSubject(1));
	auto first = start ~ toJson(reminder) ~ "}}";
	auto second = start ~ toJson(followUp) ~ "}}";

	auto failure = new Exception("Test template I/O failure");
	bool unavailable = true;
	string templateText = "Context: {{ message }}";
	size_t selections;
	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => "SYSTEM",
		projectPathForTask: (int tid) => "",
		parentTid: (int tid) => 5,
		loadTemplateText: (string name, string project) {
			assert(name == "prompts/follow_up_from_parent.md", name);
			if (unavailable) throw failure;
			return templateText;
		}));
	auto replayMeta = (ref const UserEventInput event) {
		selections++;
		return normalizer.replayMetaJson(event);
	};
	auto history = emptyHistory("claude");
	history.reset(Watermark.atBytes(1));
	history.appendLive(Data(second.representation), null);
	void load()
	{
		LoadedHistory batch;
		batch.history ~= Data(first.representation);
		assert(history.load((ulong) => move(batch)));
	}
	load();
	assert(history.length == 2 && selections == 0);

	// The first entry remains valid. The entry that threw is tried again.
	assert(collectException(historyOutline(history, history.length, replayMeta)) is failure);
	assert(selections == 2);
	unavailable = false;
	auto entries = historyOutline(history, history.length, replayMeta);
	assert(selections == 3 && entries.length == 2);
	assert(entries[0].label == "Post-compaction task mode reminder");
	assert(entries[1].label == "Follow-up from parent task 5" && entries[1].text == "Follow-up details");
	assert(historyOutline(history, history.length, replayMeta) == entries && selections == 3);

	auto backfilled = second[0 .. $ - 2] ~ `,"history_boundary":{}}}`;
	history.replaceAt(1, Data(backfilled.representation));
	auto changed = second[0 .. $ - 2] ~ `,"params":{"item":{"text":"different"}}}}`;
	assertThrown(history.replaceAt(1, Data(changed.representation)));
	assert(historyOutline(history, history.length, replayMeta) == entries && selections == 3);

	history.reload(Watermark.atBytes(1));
	load();
	assert(selections == 3);
	auto reloaded = historyOutline(history, history.length, replayMeta);
	assert(selections == 4 && reloaded.length == 1 && reloaded[0].label == entries[0].label);

	history.reset(Watermark.none());
	history.appendLive(Data(second.representation), null);
	assert(selections == 4);
	templateText = "Other: {{ message }}";
	auto reset = historyOutline(history, history.length, replayMeta);
	assert(selections == 5 && reset.length == 1);
	assert(reset[0].label == entries[1].label && reset[0].label_is_preview);
}
