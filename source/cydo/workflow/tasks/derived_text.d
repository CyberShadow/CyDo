module cydo.workflow.tasks.derived_text;

import cydo.protocol : TaskStatus;

import cydo.agent.resolver : TaskAgentUnavailable;
version (unittest) import cydo.foundation.testing : TestDir;

import std.algorithm.comparison : levenshteinDistance, max;
import std.algorithm.searching : countUntil;
import std.array : array;
import std.datetime : Clock;
import std.exception : enforce;
import std.file : exists, mkdir, mkdirRecurse, readText, rename, write;
import std.format : format;
import std.logger : errorf, tracef, warningf;
import std.path : buildPath;
import std.random : uniform;
import std.regex : ctRegex, matchAll;
import std.string : strip;
import std.typecons : Nullable;
import std.utf : byDchar;

import ae.sys.data : Data;
import cydo.foundation.json : jsonParse, toJson;

import cydo.agent.contract : Agent, NativeTitleAgent;
import cydo.domain.tasks.model : TaskData, TaskTable;
import cydo.domain.task_types.definition : substituteVars;
import cydo.foundation.text.title : normalizeNativeTitle, truncateTitle;
import cydo.workflow.tasks.suggestions : buildSuggestionPrompt, parseSuggestionOutput,
	suggestionModelClass, suggestionTemplatePath;

struct DerivedTextJobsHost
{
	TaskData* delegate(int tid) getTask;
	/// Whether suggestion generation is enabled at all (config `suggestions`).
	/// Gating here stops the backend one-shots themselves, not just the display.
	bool delegate() suggestionsEnabled;
	bool delegate(int tid) nativeTitlesEnabled;
	bool delegate(int tid) isUserFacingTask;
	int[] delegate() snapshotTaskIds;
	Agent delegate(int tid) taskAgent;
	bool delegate(int tid) hasSubscribers;
	void delegate(int tid, void delegate() ready) whenHistoryLoaded;
	string delegate(int tid, string relativePath) loadPromptTemplate;
	void delegate(int tid, string title) persistTitle;
	void delegate(int tid, string title) broadcastTitleUpdate;
	void delegate(int tid, string traceId) broadcastSuggestionTrace;
	void delegate(int tid, string text) emitTitleGenerationFailure;
	void delegate(int tid, string subject, string reason) reportUnavailableAgent;
	bool delegate() devMode;
	string delegate() suggestionDebugRoot;
}

class DerivedTextJobs
{
private:
	DerivedTextJobsHost host_;
	bool closed_;

public:
	this(DerivedTextJobsHost host)
	{
		static foreach (name; __traits(allMembers, DerivedTextJobsHost))
			enforce(__traits(getMember, host, name) !is null,
				"Missing derived text jobs callback: " ~ name);
		host_ = host;
	}

	void close()
	{
		closed_ = true;
		foreach (tid; host_.snapshotTaskIds())
		{
			auto td = host_.getTask(tid);
			td.titleGenHandle = null;
			td.nativeTitlePending = false;
			discardInFlightSuggestions(tid);
		}
	}

	void cancelTitleGeneration(int tid)
	{
		auto td = host_.getTask(tid);
		assert(td !is null);
		td.titleGenHandle = null;
		td.nativeTitlePending = false;
		td.titleGenDone = true;
	}

	/// Title an accepted text submission of an untitled task: publish the
	/// provisional title, then await the session's native title or generate one.
	void titleAcceptedSubmission(int tid, string userMessage)
	{
		auto td = host_.getTask(tid);
		assert(td !is null);
		if (td.title.length != 0 || userMessage.length == 0)
			return;
		td.title = truncateTitle(userMessage, 80);
		host_.persistTitle(tid, td.title);
		host_.broadcastTitleUpdate(tid, td.title);
		generateTitle(tid, userMessage);
	}

	void adoptNativeTitle(int tid, string nativeTitle)
	{
		auto td = host_.getTask(tid);
		assert(td !is null);
		if (!td.nativeTitlePending)
			return;
		auto title = normalizeNativeTitle(nativeTitle);
		if (title is null)
			return;
		td.nativeTitlePending = false;
		td.titleGenDone = true;
		td.title = title;
		host_.persistTitle(tid, title);
		host_.broadcastTitleUpdate(tid, title);
	}

	void discardInFlightSuggestions(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		td.pendingSuggestionRun = null;
		td.postUndoSuggestionOwed = false;
		td.suggestGeneration++;
	}

	void invalidateSuggestions(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		td.suggestionTraceId = null;
		discardInFlightSuggestions(tid);
	}

	void generateTitle(int tid, string userMessage)
	{
		if (closed_)
			return;
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		if (td.titleGenDone || td.titleGenHandle !is null || td.nativeTitlePending)
			return;

		auto msg = userMessage.length > 500 ? userMessage[0 .. 500] : userMessage;
		enum titleTemplatePath = "prompts/generate-title.md";
		auto source = host_.loadPromptTemplate(tid, titleTemplatePath);
		enforce(source !is null, "Prompt file not found: " ~ titleTemplatePath);
		auto prompt = substituteVars(source, ["user_message": msg]);
		// An intentionally empty template disables title generation.
		if (prompt.strip.length == 0)
			return;

		Agent agent;
		try
			agent = host_.taskAgent(tid);
		catch (TaskAgentUnavailable e)
		{
			host_.reportUnavailableAgent(tid, "Title generation skipped", e.msg);
			return;
		}
		if (cast(NativeTitleAgent) agent !is null && host_.nativeTitlesEnabled(tid))
		{
			td.nativeTitlePending = true;
			return;
		}
		auto titleHandle = agent.completeOneShot(prompt, "small", td.copyLaunch(), td.workspace);
		td.titleGenHandle = titleHandle;
		titleHandle.then((string title) {
			auto task = host_.getTask(tid);
			if (task is null || task.titleGenHandle !is titleHandle)
				return;
			task.titleGenHandle = null;
			task.titleGenDone = true;
			if (title.length > 0 && title.length < 200)
			{
				task.title = title;
				host_.persistTitle(tid, title);
				host_.broadcastTitleUpdate(tid, title);
			}
		}).except((Exception e) {
			auto task = host_.getTask(tid);
			if (task is null || task.titleGenHandle !is titleHandle)
				return;
			task.titleGenHandle = null;
			host_.emitTitleGenerationFailure(tid,
				"failed to generate title: " ~ e.msg);
		}).ignoreResult();
	}

	void generateSuggestions(int tid)
	{
		requestSuggestions(tid, false);
	}

	void requestPostUndoSuggestions(int tid)
	{
		requestSuggestions(tid, true);
	}

	void onHistorySubscribed(int tid)
	{
		auto td = host_.getTask(tid);
		if (td.postUndoSuggestionOwed)
			requestPostUndoSuggestions(tid);
	}

	private void requestSuggestions(int tid, bool postUndo)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		td.postUndoSuggestionOwed = false;
		if (!suggestionEligible(td) || !hasSuggestionSubscribers(td, postUndo))
			return;

		// The newest request supersedes queued work even while its history is loading.
		td.pendingSuggestionRun = null;
		auto requested = ++td.suggestGeneration;
		host_.whenHistoryLoaded(tid, () => generateSuggestionsFromHistory(tid, requested, postUndo));
	}

	private bool suggestionEligible(TaskData* td)
	{
		return !closed_ && host_.devMode() && host_.suggestionsEnabled()
			&& host_.isUserFacingTask(td.tid) && !td.wasKilledByUser;
	}

	private bool hasSuggestionSubscribers(TaskData* td, bool postUndo = false)
	{
		if (host_.hasSubscribers(td.tid))
			return true;
		if (postUndo)
		{
			td.postUndoSuggestionOwed = true;
			tracef("generateSuggestions[%d]: waiting for post-undo history subscription", td.tid);
		}
		else
			tracef("generateSuggestions[%d]: no subscribers, skipping", td.tid);
		return false;
	}

	string recordSuggestionOutcome(int tid, string traceId, Nullable!string chipText, string action, string sentText)
	{
		if (!host_.devMode())
			return "Suggestion outcome requires dev_mode";
		if (auto error = validateSuggestionTraceId(tid, traceId))
			return error;

		switch (action)
		{
			case "click", "fill", "drag":
				if (chipText.isNull || !chipText.get.strip.length)
					return "Chip suggestion outcome requires chip text";
				break;
			case "typed":
				if (!chipText.isNull)
					return "Typed suggestion outcome cannot include chip text";
				break;
			default:
				return "Invalid suggestion outcome action";
		}

		auto dir = buildPath(host_.suggestionDebugRoot(), traceId);
		auto inlinePath = buildPath(dir, "inline.json");
		if (!exists(inlinePath))
			return "Unknown suggestion trace";
		auto marker = buildPath(dir, "outcome.json");
		if (exists(marker))
			return "Suggestion outcome already recorded";

		static struct Outcome
		{
			string timestamp;
			string action;
			int chip_index = -1;
			Nullable!string chip_text;
			string sent_text;
			Nullable!size_t edit_distance;
			Nullable!double edit_ratio;
			Nullable!size_t nearest_inline_index;
			Nullable!size_t nearest_inline_distance;
			Nullable!size_t nearest_haiku_index;
			Nullable!size_t nearest_haiku_distance;
		}

		auto outcome = Outcome(timestamp: suggestionDebugTimestamp(), action: action, sent_text: sentText);
		auto inlineChips = jsonParse!(string[])(readText(inlinePath));
		auto sent = sentText.byDchar.array;
		if (action != "typed")
		{
			auto chip = chipText.get.byDchar.array;
			auto distance = levenshteinDistance(chip, sent);
			auto length = max(chip.length, sent.length);
			outcome.chip_text = chipText;
			outcome.chip_index = cast(int) inlineChips.countUntil(chipText.get);
			outcome.edit_distance = distance;
			outcome.edit_ratio = length ? cast(double) distance / length : 0.0;
		}

		void nearest(string[] chips, ref Nullable!size_t index, ref Nullable!size_t distance)
		{
			foreach (i, chip; chips)
			{
				auto edits = levenshteinDistance(chip.byDchar.array, sent);
				if (distance.isNull || edits < distance.get)
				{
					index = i;
					distance = edits;
				}
			}
		}
		nearest(inlineChips, outcome.nearest_inline_index, outcome.nearest_inline_distance);
		auto haikuPath = buildPath(dir, "suggestions.json");
		if (exists(haikuPath))
			nearest(jsonParse!(string[])(readText(haikuPath)),
				outcome.nearest_haiku_index, outcome.nearest_haiku_distance);
		write(marker, toJson(outcome));
		return null;
	}

	private static string validateSuggestionTraceId(int tid, string traceId)
	{
		static immutable tracePattern = ctRegex!`^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}-(\d+)-[0-9a-f]{8}$`;
		auto match = traceId.matchAll(tracePattern).front;
		if (match.empty || match.hit != traceId)
			return "Invalid suggestion trace ID";
		if (match[1] != format("%d", tid))
			return "Suggestion trace belongs to a different task";
		return null;
	}

	private void generateSuggestionsFromHistory(int tid, uint capturedGen, bool postUndo)
	{
		auto td = host_.getTask(tid);
		if (td is null || td.suggestGeneration != capturedGen
			|| !suggestionEligible(td) || !hasSuggestionSubscribers(td, postUndo))
			return;
		string[] envelopes;
		foreach (ref const(Data) d; td.history)
			envelopes ~= cast(string) d.toGC();
		auto built = buildSuggestionPrompt(envelopes, host_.loadPromptTemplate(tid, suggestionTemplatePath),
			parentTid: td.parentTid);
		if (built.history is null)
			return;
		auto prompt = built.prompt;
		// An intentionally empty template disables suggestion generation.
		if (prompt.strip.length == 0)
		{
			warningf("generateSuggestions[%d]: prompt template is empty", tid);
			return;
		}

		string debugDir;
		string traceId;
		try
		{
			auto timestamp = suggestionDebugTimestamp();
			traceId = format("%s-%d-%08x", timestamp, tid, uniform!uint());
			auto root = host_.suggestionDebugRoot();
			mkdirRecurse(root);
			debugDir = buildPath(root, traceId);
			mkdir(debugDir);

			string jsonlContent;
			foreach (envelope; envelopes)
				jsonlContent ~= envelope ~ "\n";
			write(buildPath(debugDir, "context.jsonl"), jsonlContent);

			static struct DebugMeta
			{
				int format = 2;
				int tid;
				string agentName;
				string taskType;
				string timestamp;
				string traceId;
				size_t historyLength;
				ulong historyGeneration;
				string projectPath;
			}

			write(buildPath(debugDir, "meta.json"), toJson(DebugMeta(tid: tid,
				agentName: td.agentName, taskType: td.taskType, timestamp: timestamp,
				traceId: traceId, historyLength: td.history.length,
				historyGeneration: td.history.generation, projectPath: td.projectPath)));
			write(buildPath(debugDir, "input.txt"), prompt);
			write(buildPath(debugDir, "inline.json"), toJson(built.inlineSuggestions));
		}
		catch (Exception e)
		{
			errorf("generateSuggestions[%d]: failed to set up trace: %s", tid, e);
			debugDir = null;
		}
		if (debugDir.length)
		{
			td.suggestionTraceId = traceId;
			host_.broadcastSuggestionTrace(tid, traceId);
		}

		if (td.suggestGenHandle !is null)
			td.pendingSuggestionRun = (TaskData* task) { runSuggestion(task, prompt, debugDir); };
		else
			runSuggestion(td, prompt, debugDir);
	}

	private void runSuggestion(TaskData* td, string prompt, string debugDir)
	{
		if (!suggestionEligible(td) || !hasSuggestionSubscribers(td))
			return;
		auto tid = td.tid;
		tracef("generateSuggestions[%d]: spawning one-shot", tid);
		void writeTrace(string filename, string content)
		{
			if (!debugDir.length)
				return;
			auto path = buildPath(debugDir, filename);
			try
			{
				auto temporaryPath = path ~ ".tmp";
				write(temporaryPath, content);
				rename(temporaryPath, path);
			}
			catch (Exception e)
			{
				errorf("generateSuggestions[%d]: failed to write %s: %s", tid, path, e);
			}
		}
		Agent agent;
		try
			agent = host_.taskAgent(tid);
		catch (TaskAgentUnavailable e)
		{
			warningf("generateSuggestions[%d]: agent unavailable: %s", tid, e.msg);
			writeTrace("error.txt", e.msg);
			return;
		}
		auto suggestHandle = agent.completeOneShot(prompt, suggestionModelClass, td.copyLaunch(), td.workspace);
		td.suggestGenHandle = suggestHandle;
		void settle()
		{
			auto task = host_.getTask(tid);
			if (task is null || task.suggestGenHandle !is suggestHandle)
				return;
			task.suggestGenHandle = null;
			auto pending = task.pendingSuggestionRun;
			task.pendingSuggestionRun = null;
			if (pending !is null)
				pending(task);
		}
		suggestHandle.then((string result) {
			scope (exit) settle();

			writeTrace("output.txt", result);

			string[] suggestionList;
			try
				suggestionList = parseSuggestionOutput(result);
			catch (Exception e)
			{
				warningf("generateSuggestions: failed to parse result: %s\n---\n%s\n---",
					e.msg, result);
				return;
			}

			writeTrace("suggestions.json", toJson(suggestionList));
		}, (Exception e) {
			scope (exit) settle();
			warningf("generateSuggestions[%d]: one-shot failed: %s", tid, e.msg);
			writeTrace("error.txt", e.msg);
		}).ignoreResult();
	}
}

private string suggestionDebugTimestamp()
{
	auto now = Clock.currTime;
	return format("%04d-%02d-%02dT%02d:%02d:%02d",
		now.year, cast(int) now.month, now.day, now.hour, now.minute, now.second);
}

version (unittest) package(cydo) DerivedTextJobs makeTestDerivedTextJobs(DerivedTextJobsHost host)
{
	import std.traits : Parameters, ReturnType;

	static foreach (name; __traits(allMembers, DerivedTextJobsHost))
	{
		if (__traits(getMember, host, name) is null)
		{
			alias Callback = typeof(__traits(getMember, host, name));
			__traits(getMember, host, name) = delegate ReturnType!Callback(Parameters!Callback) {
				assert(0, "Unexpected derived text jobs callback: " ~ name);
			};
		}
	}
	return new DerivedTextJobs(host);
}

@("Derived text jobs reject a missing host callback at construction")
unittest
{
	import std.exception : assertThrown;
	assertThrown!Exception(new DerivedTextJobs(DerivedTextJobsHost.init));
}

// A suggestion request is the job from the moment it is made: discarding
// in-flight suggestions while its history is being read discards it.
unittest
{
	import std.string : representation;
	import cydo.domain.tasks.model : Watermark;

	auto task = TaskData(1, "local", "/tmp");
	task.history.reset(Watermark.none());
	task.history.appendLive(Data((`{"tid":1,"ts":0,"event":{"type":"item/started",`
		~ `"item_type":"user_message","text":"hello"}}`).representation), null);
	void delegate()[] ready;
	size_t promptReads;
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => &task,
		suggestionsEnabled: () => true,
		devMode: () => true,
		isUserFacingTask: (int tid) => true,
		hasSubscribers: (int tid) => true,
		whenHistoryLoaded: (int tid, void delegate() dg) { ready ~= dg; },
		loadPromptTemplate: (int tid, string relativePath) {
			promptReads++;
			return " ";
		},
	));

	jobs.generateSuggestions(1);
	ready[0]();
	assert(promptReads == 1);

	jobs.generateSuggestions(1);
	jobs.discardInFlightSuggestions(1);
	ready[1]();
	assert(promptReads == 1);
}

unittest
{
	import ae.net.asockets : socketManager;
	import ae.utils.promise : Promise;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : ProcessLaunch;

	static class DelayedTitleAgent : ClaudeCodeAgent
	{
		Promise!string[] completions;

		override Promise!string completeOneShot(string prompt, string modelClass,
			ProcessLaunch launch, string workspace)
		{
			auto completion = new Promise!string;
			completions ~= completion;
			return completion;
		}
	}

	auto task = TaskData(1, "local", "/tmp");
	auto agent = new DelayedTitleAgent;
	string[] persisted;
	string[] broadcast;
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => &task,
		taskAgent: (int tid) => agent,
		loadPromptTemplate: (int tid, string relativePath) => "{{ user_message }}",
		persistTitle: (int tid, string title) { persisted ~= title; },
		broadcastTitleUpdate: (int tid, string title) { broadcast ~= title; },
	));

	jobs.generateTitle(1, "First prompt");
	assert(agent.completions.length == 1);
	jobs.cancelTitleGeneration(1);
	task.title = "User title";
	agent.completions[0].fulfill("Stale generated title");
	socketManager.loop();

	assert(task.title == "User title");
	assert(persisted.length == 0 && broadcast.length == 0);
	jobs.generateTitle(1, "Another prompt");
	assert(agent.completions.length == 1, "A user title suppresses generation");

	// A cleared draft title is eligible for generation on submission.
	task.title = "";
	task.titleGenDone = false;
	jobs.generateTitle(1, "Draft prompt");
	assert(agent.completions.length == 2);
	jobs.discardInFlightSuggestions(1);
	jobs.invalidateSuggestions(1);
	agent.completions[1].fulfill("Generated draft title");
	socketManager.loop();

	assert(task.title == "Generated draft title");
	assert(persisted == [task.title] && broadcast == [task.title]);
}

@("Suggestion shadows run only for user-facing tasks in dev mode and announce the trace at creation")
unittest
{
	import ae.utils.promise : Promise;
	import std.algorithm : canFind;
	import std.file : readText;
	import std.json : JSONType, parseJSON;
	import std.string : representation;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.domain.tasks.model : Watermark;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : ProcessLaunch;

	static class SuggestionAgent : ClaudeCodeAgent
	{
		Promise!string completion;

		override Promise!string completeOneShot(string prompt, string modelClass,
			ProcessLaunch launch, string workspace)
		{
			assert(completion is null);
			completion = new Promise!string;
			return completion;
		}
	}

	foreach (role; ["public", "singleton", "child"])
	foreach (devMode; [false, true])
	{
		enum tid = 1;
		auto fixture = TestDir("dt");
		auto root = buildPath(fixture.path, "suggestion-debug");
		auto task = TaskData(tid, "local", fixture.path);
		task.taskType = role;
		task.parentTid = role == "child" ? 2 : 0;
		task.history.reset(Watermark.none());
		string[] history = [
			`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"user_message","text":"hello"}}`,
			`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"text","item_id":"reply"}}`,
			`{"tid":1,"ts":0,"event":{"type":"item/completed","item_id":"reply","text":"Try <suggestion>run the tests</suggestion> or <suggestion>review it</suggestion>."}}`,
		];
		foreach (line; history)
			task.history.appendLive(Data(line.representation), null);

		auto agent = new SuggestionAgent;
		string[] broadcasts;
		auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int id) => &task,
			suggestionsEnabled: () => true,
			isUserFacingTask: (int id) => id == tid && task.taskType != "singleton" && task.parentTid == 0,
			hasSubscribers: (int id) => true,
			whenHistoryLoaded: (int id, void delegate() ready) { ready(); },
			loadPromptTemplate: (int id, string path) => "{{conversation}}\n{{last_message}}",
			taskAgent: (int id) => agent,
			broadcastSuggestionTrace: (int id, string traceId) {
				assert(id == tid && traceId.length > 0);
				auto dir = buildPath(root, traceId);
				assert(exists(buildPath(dir, "input.txt")));
				assert(exists(buildPath(dir, "inline.json")));
				assert(!exists(buildPath(dir, "suggestions.json")));
				broadcasts ~= traceId;
			},
			devMode: () => devMode,
			suggestionDebugRoot: () => root,
		));

		jobs.generateSuggestions(tid);
		if (!devMode || role != "public")
		{
			assert(agent.completion is null);
			assert(broadcasts.length == 0 && task.suggestionTraceId.length == 0);
			assert(!exists(root));
			continue;
		}

		assert(agent.completion !is null);
		assert(broadcasts.length == 1 && task.suggestionTraceId == broadcasts[0]);
		auto dir = buildPath(root, broadcasts[0]);
		auto meta = parseJSON(readText(buildPath(dir, "meta.json")));
		assert(meta["format"].integer == 2);
		assert(meta["traceId"].str == broadcasts[0]);
		assert(meta["historyLength"].integer == history.length);
		foreach (line; history)
			assert(readText(buildPath(dir, "context.jsonl")).canFind(line));
		assert(jsonParse!(string[])(readText(buildPath(dir, "inline.json"))) == ["run the tests", "review it"]);
		auto input = readText(buildPath(dir, "input.txt"));
		assert(input.canFind("Try run the tests or review it."));
		assert(!input.canFind("<suggestion>") && !input.canFind("</suggestion>"));

		assert(jobs.recordSuggestionOutcome(tid, broadcasts[0], Nullable!string("run the tests"), "click", "run the tests") is null);
		auto outcomePath = buildPath(dir, "outcome.json");
		auto earlyOutcome = readText(outcomePath);
		auto outcome = parseJSON(earlyOutcome);
		assert(outcome["nearest_haiku_index"].type == JSONType.null_);
		assert(outcome["nearest_haiku_distance"].type == JSONType.null_);
		jobs.invalidateSuggestions(tid);
		assert(task.suggestionTraceId.length == 0);

		enum output = `["Haiku reply"]`;
		agent.completion.fulfill(output);
		drainNextTicks();
		assert(readText(buildPath(dir, "output.txt")) == output);
		assert(jsonParse!(string[])(readText(buildPath(dir, "suggestions.json"))) == ["Haiku reply"]);
		assert(broadcasts.length == 1 && task.suggestionTraceId.length == 0);
		assert(readText(outcomePath) == earlyOutcome);
	}
}

@("Suggestion outcomes measure code-point edits and resolve nearest-chip ties")
unittest
{
	import std.conv : to;
	import std.file : readText;
	import std.json : JSONType, parseJSON;

	auto fixture = TestDir("dt");
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		devMode: () => true,
		suggestionDebugRoot: () => fixture.path,
	));

	auto record(int number, string chips, Nullable!string chip, string action, string sent, string haiku = null)
	{
		auto id = format("2026-11-28T12:00:00-7-%08x", number);
		auto dir = buildPath(fixture.path, id);
		mkdir(dir);
		write(buildPath(dir, "inline.json"), chips);
		if (haiku !is null)
			write(buildPath(dir, "suggestions.json"), haiku);
		auto error = jobs.recordSuggestionOutcome(7, id, chip, action, sent);
		assert(error is null, error);
		return parseJSON(readText(buildPath(dir, "outcome.json")));
	}

	auto drag = record(1, `["🐈","🐕"]`, Nullable!string("🐕"), "drag", "🐈x", `["🐕","🐈x"]`);
	assert(drag["timestamp"].str.length > 0);
	assert(drag["action"].str == "drag");
	assert(drag["chip_index"].integer == 1);
	assert(drag["chip_text"].str == "🐕");
	assert(drag["sent_text"].str == "🐈x");
	assert(drag["edit_distance"].integer == 2);
	assert(drag["edit_ratio"].toString.to!double == 1);
	assert(drag["nearest_inline_index"].integer == 0);
	assert(drag["nearest_inline_distance"].integer == 1);

	assert(drag["nearest_haiku_index"].integer == 1);
	assert(drag["nearest_haiku_distance"].integer == 0);

	auto typed = record(2, `["a","b"]`, Nullable!string.init, "typed", "c");
	assert(typed["chip_index"].integer == -1);
	assert(typed["nearest_haiku_index"].type == JSONType.null_);
	assert(typed["nearest_haiku_distance"].type == JSONType.null_);
	assert(typed["chip_text"].type == JSONType.null_);
	assert(typed["edit_distance"].type == JSONType.null_);
	assert(typed["edit_ratio"].type == JSONType.null_);
	assert(typed["nearest_inline_index"].integer == 0);
	assert(typed["nearest_inline_distance"].integer == 1);

	auto emptyList = record(3, "[]", Nullable!string.init, "typed", "c");
	assert(emptyList["nearest_inline_index"].type == JSONType.null_);
	assert(emptyList["nearest_inline_distance"].type == JSONType.null_);

	auto olderChip = record(4, `["Next step"]`, Nullable!string("Old reply"), "click", "Old reply");
	assert(olderChip["chip_index"].integer == -1);
	assert(olderChip["chip_text"].str == "Old reply");
	assert(olderChip["edit_distance"].integer == 0);

	auto shortened = record(5, `["🐈x"]`, Nullable!string("🐈x"), "fill", "🐈");
	assert(shortened["edit_distance"].integer == 1);
	assert(shortened["edit_ratio"].toString.to!double == 0.5);
}

@("Suggestion outcomes reject invalid actions, incomplete traces, and duplicate outcomes")
unittest
{
	auto fixture = TestDir("dt");
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		devMode: () => true,
		suggestionDebugRoot: () => fixture.path,
	));
	enum id = "2026-11-28T12:00:00-7-1234abcd";
	auto dir = buildPath(fixture.path, id);
	mkdir(dir);
	write(buildPath(dir, "output.txt"), `["Next step"]`);
	auto marker = buildPath(dir, "outcome.json");
	assert(jobs.recordSuggestionOutcome(7, id, Nullable!string.init, "typed", "Reply") !is null);
	assert(!exists(marker));

	write(buildPath(dir, "inline.json"), `["Next step"]`);
	foreach (action; ["", "CLICK", "unknown"])
		assert(jobs.recordSuggestionOutcome(7, id, Nullable!string("Next step"), action, "Reply") !is null, action);
	assert(jobs.recordSuggestionOutcome(7, id, Nullable!string("Next step"), "typed", "Reply") !is null);
	assert(!exists(marker));
	assert(jobs.recordSuggestionOutcome(7, id, Nullable!string("Next step"), "fill", "Reply") is null);
	assert(exists(marker));
	assert(jobs.recordSuggestionOutcome(7, id, Nullable!string.init, "typed", "Replacement") !is null);
}

@("Suggestion outcomes validate chip text without consuming a trace")
unittest
{
	auto fixture = TestDir("dt");
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		devMode: () => true,
		suggestionDebugRoot: () => fixture.path,
	));

	foreach (index, action; ["click", "fill", "drag"])
	{
		auto id = format("2026-11-28T12:00:00-7-%08x", index);
		auto dir = buildPath(fixture.path, id);
		foreach (chip; [Nullable!string.init, Nullable!string("  ")])
			assert(jobs.recordSuggestionOutcome(7, id, chip, action, "Reply") ==
				"Chip suggestion outcome requires chip text");

		mkdir(dir);
		write(buildPath(dir, "inline.json"), `["Next step"]`);
		auto marker = buildPath(dir, "outcome.json");
		foreach (chip; [Nullable!string.init, Nullable!string("  ")])
		{
			assert(jobs.recordSuggestionOutcome(7, id, chip, action, "Reply") ==
				"Chip suggestion outcome requires chip text");
			assert(!exists(marker));
		}
		assert(jobs.recordSuggestionOutcome(7, id, Nullable!string(""), "typed", "Reply") ==
			"Typed suggestion outcome cannot include chip text");
		assert(!exists(marker));
		assert(jobs.recordSuggestionOutcome(7, id, Nullable!string("Next step"), action, "Reply") is null);
		assert(exists(marker));
	}
}

version (unittest) private final class SuggestionQueueFixture
{
	import ae.utils.promise : Promise;
	import cydo.runtime.launch.types : ProcessLaunch;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	static class ControlledSuggestionAgent : ClaudeCodeAgent
	{
		Promise!string[] requests;
		string[] prompts;

		override Promise!string completeOneShot(string prompt, string modelClass, ProcessLaunch launch, string workspace)
		{
			auto result = new Promise!string;
			requests ~= result;
			prompts ~= prompt;
			return result;
		}
	}

	TestDir directory;
	TaskData task;
	ControlledSuggestionAgent agent;
	string[] broadcasts;
	DerivedTextJobs jobs;
	bool subscribed = true;
	bool deferHistory;
	void delegate() historyReady;
	bool devMode = true;
	bool unavailable;
	int historyWaits;
	string[] diagnostics;
	enum unavailableReason = "Unknown configured agent: removed";

	this()
	{
		import cydo.agent.resolver : TaskAgentState;
		import cydo.domain.tasks.model : Watermark;

		directory = TestDir("dt");
		task = TaskData(1, "local", "/tmp");
		task.history.reset(Watermark.none());
		agent = new ControlledSuggestionAgent;
		jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int tid) => &task,
			suggestionsEnabled: () => true,
			taskAgent: delegate Agent(int tid) {
				if (unavailable)
					throw new TaskAgentUnavailable(TaskAgentState.unconfigured, unavailableReason);
				return agent;
			},
			reportUnavailableAgent: (int tid, string subject, string reason) {
				diagnostics ~= subject ~ ": " ~ reason;
			},
			hasSubscribers: (int tid) => subscribed,
			whenHistoryLoaded: (int tid, void delegate() ready) {
				historyWaits++;
				if (deferHistory)
					historyReady = ready;
				else
					ready();
			},
			loadPromptTemplate: (int tid, string relativePath) => "{{conversation}}\n{{last_message}}",
			isUserFacingTask: (int tid) => true,
			broadcastSuggestionTrace: (int tid, string traceId) { broadcasts ~= traceId; },
			devMode: () => devMode,
			suggestionDebugRoot: () => directory.path,
		));
	}

	void completeTurn(string question, string option)
	{
		appendTurn(question, option);
		jobs.generateSuggestions(1);
	}

	void appendTurn(string question, string option)
	{
		import std.string : representation;

		task.history.appendLive(Data((`{"tid":1,"timestamp":0,"event":{"type":"item/started",`
			~ `"item_type":"user_message","text":` ~ toJson(question) ~ "}}").representation), null);
		task.history.appendLive(Data((`{"tid":1,"timestamp":0,"event":{"type":"turn/result","result":`
			~ toJson("<suggestion>" ~ option ~ "</suggestion>") ~ "}}").representation), null);
	}

	string traceFile(size_t index, string name)
	{
		return buildPath(directory.path, broadcasts[index], name);
	}
}

@("A post-undo shadow request waits for the replaying subscriber")
unittest
{
	import std.json : parseJSON;

	foreach (subscribed; [false, true])
	{
		auto fixture = new SuggestionQueueFixture;
		scope (exit) fixture.destroy();
		fixture.appendTurn("Question before undo", "Retained option");
		fixture.subscribed = subscribed;
		auto jobs = fixture.jobs;

		jobs.requestPostUndoSuggestions(1);
		if (!subscribed)
		{
			assert(fixture.historyWaits == 0 && fixture.broadcasts.length == 0);
			fixture.subscribed = true;
			jobs.onHistorySubscribed(1);
		}
		assert(fixture.historyWaits == 1 && fixture.broadcasts.length == 1);
		auto meta = parseJSON(readText(fixture.traceFile(0, "meta.json")));
		assert(meta["format"].integer == 2);

		jobs.onHistorySubscribed(1);
		assert(fixture.historyWaits == 1 && fixture.broadcasts.length == 1);
	}
}

@("History subscriptions start shadows only for an eligible, unsuperseded undo request")
unittest
{
	enum Scenario { noUndo, invalidated, superseded, devModeOff }
	foreach (scenario; [Scenario.noUndo, Scenario.invalidated, Scenario.superseded, Scenario.devModeOff])
	{
		auto fixture = new SuggestionQueueFixture;
		scope (exit) fixture.destroy();
		fixture.appendTurn("Question", "Retained option");
		fixture.subscribed = false;
		fixture.devMode = scenario != Scenario.devModeOff;
		auto jobs = fixture.jobs;

		if (scenario != Scenario.noUndo)
			jobs.requestPostUndoSuggestions(1);
		if (scenario == Scenario.invalidated)
			jobs.invalidateSuggestions(1);
		if (scenario == Scenario.superseded)
			jobs.generateSuggestions(1);

		fixture.devMode = true;
		fixture.subscribed = true;
		jobs.onHistorySubscribed(1);
		assert(fixture.historyWaits == 0 && fixture.broadcasts.length == 0, toJson(scenario));
	}
}

@("Immediate and queued shadows record an unavailable agent silently")
unittest
{
	import std.algorithm : canFind;
	import cydo.foundation.testing : drainNextTicks;

	foreach (queued; [false, true])
	{
		auto fixture = new SuggestionQueueFixture;
		scope (exit) fixture.destroy();
		if (queued)
			fixture.completeTurn("First question", "First option");
		fixture.unavailable = true;
		fixture.completeTurn("Second question", "Second option");
		size_t index = queued ? 1 : 0;
		assert(fixture.broadcasts.length == index + 1);
		auto errorPath = fixture.traceFile(index, "error.txt");
		if (queued)
		{
			assert(fixture.agent.requests.length == 1 && !exists(errorPath));
			fixture.agent.requests[0].fulfill(`["First shadow option"]`);
			drainNextTicks();
		}
		assert(fixture.diagnostics.length == 0);
		assert(readText(errorPath).canFind(fixture.unavailableReason));
		assert(fixture.broadcasts.length == index + 1);
		assert(fixture.agent.requests.length == index);
	}
}

@("A completed turn publishes its trace while the previous shadow is in flight")
unittest
{
	import std.algorithm : canFind;
	import cydo.foundation.testing : drainNextTicks;

	auto fixture = new SuggestionQueueFixture;
	scope (exit) fixture.destroy();
	fixture.completeTurn("First question", "First option");
	assert(fixture.agent.requests.length == 1);

	fixture.completeTurn("Second question", "Second option");
	assert(fixture.broadcasts.length == 2 && fixture.broadcasts[0] != fixture.broadcasts[1]);
	auto traceId = fixture.broadcasts[1];
	assert(fixture.task.suggestionTraceId == traceId);
	assert(readText(fixture.traceFile(1, "context.jsonl")).canFind("Second question"));
	assert(readText(fixture.traceFile(1, "input.txt")).canFind("Second option"));
	assert(jsonParse!(string[])(readText(fixture.traceFile(1, "inline.json"))) == ["Second option"]);
	assert(exists(fixture.traceFile(1, "meta.json")));
	assert(fixture.agent.requests.length == 1);

	assert(fixture.jobs.recordSuggestionOutcome(1, traceId, Nullable!string("Second option"), "click", "Second option") is null);
	assert(exists(fixture.traceFile(1, "outcome.json")));
	fixture.jobs.invalidateSuggestions(1);
	assert(fixture.task.suggestionTraceId.length == 0);

	fixture.agent.requests[0].fulfill(`["First shadow option"]`);
	drainNextTicks();
	assert(exists(fixture.traceFile(0, "suggestions.json")));
	assert(fixture.agent.requests.length == 1);
	assert(fixture.broadcasts.length == 2);
	foreach (name; ["output.txt", "suggestions.json", "error.txt"])
		assert(!exists(fixture.traceFile(1, name)), name);
}

@("Suggestion requests publish every trace and coalesce shadow runs to the latest turn")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto fixture = new SuggestionQueueFixture;
	scope (exit) fixture.destroy();
	fixture.completeTurn("First question", "First option");
	assert(fixture.agent.requests.length == 1);
	fixture.task.status = TaskStatus.alive;
	fixture.jobs.invalidateSuggestions(1);
	assert(fixture.task.suggestionTraceId.length == 0);
	fixture.completeTurn("Second question", "Second option");
	fixture.completeTurn("Third question", "Third option");
	assert(fixture.agent.requests.length == 1);
	assert(fixture.broadcasts.length == 3);
	auto traces = fixture.broadcasts.dup;
	assert(traces[0] != traces[1] && traces[0] != traces[2] && traces[1] != traces[2]);
	assert(fixture.task.suggestionTraceId == traces[2]);
	auto latestInput = readText(fixture.traceFile(2, "input.txt"));
	assert(jsonParse!(string[])(readText(fixture.traceFile(2, "inline.json"))) == ["Third option"]);

	fixture.agent.requests[0].fulfill(`["stale"]`);
	drainNextTicks();
	assert(fixture.agent.requests.length == 2);
	assert(fixture.agent.prompts[1] == latestInput);
	assert(fixture.broadcasts == traces);

	fixture.agent.requests[1].fulfill(`["fresh"]`);
	drainNextTicks();
	assert(fixture.agent.requests.length == 2);
	assert(fixture.broadcasts == traces && fixture.task.suggestionTraceId == traces[2]);
	assert(!exists(fixture.traceFile(1, "output.txt")));
	assert(jsonParse!(string[])(readText(fixture.traceFile(2, "suggestions.json"))) == ["fresh"]);
}

@("Delayed suggestion jobs discard malformed history without starting a request")
unittest
{
	import std.array : replicate;
	import std.string : representation;
	import cydo.domain.tasks.model : Watermark;
	import cydo.foundation.testing : drainNextTicks;

	auto task = TaskData(1, "local", "/tmp");
	task.history.reset(Watermark.none());
	task.history.appendLive(Data((`{"tid":1,"timestamp":0,"event":{"type":"item/started",`
		~ `"item_type":"user_message","text":"` ~ "\x80".replicate(300) ~ `"}}`).representation), null);
	void delegate() historyReady;
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => &task,
		suggestionsEnabled: () => true,
		isUserFacingTask: (int tid) => true,
		hasSubscribers: (int tid) => true,
		whenHistoryLoaded: (int tid, void delegate() ready) { historyReady = ready; },
		loadPromptTemplate: delegate string(int, string) { assert(false, "suggestion prompt read"); },
		taskAgent: delegate Agent(int) { assert(false, "suggestion agent requested"); },
		broadcastSuggestionTrace: (int, string) { assert(false, "suggestions broadcast"); },
		devMode: () => true,
	));

	jobs.generateSuggestions(1);
	assert(historyReady !is null);
	historyReady();
	drainNextTicks();
	assert(task.suggestGenHandle is null);
}

@("Closing derived text jobs discards pending work and rejects new requests")
unittest
{
	import ae.utils.promise : Promise;
	import std.string : representation;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.domain.tasks.model : Watermark;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : ProcessLaunch;

	static class ShutdownTestAgent : ClaudeCodeAgent
	{
		Promise!string[string] jobs;

		override Promise!string completeOneShot(string prompt, string modelClass, ProcessLaunch launch, string workspace)
		{
			assert(prompt !in jobs);
			auto result = new Promise!string;
			jobs[prompt] = result;
			return result;
		}
	}

	auto fixture = TestDir("dt");
	string traceId;
	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/tmp");
	tasks[2] = TaskData(2, "local", "/tmp");
	foreach (ref task; tasks)
	{
		task.history.reset(Watermark.none());
		task.history.appendLive(Data((`{"timestamp":0,"event":{"type":"item/started",`
			~ `"item_type":"user_message","text":"hello"}}`).representation), null);
	}
	auto agent = new ShutdownTestAgent;
	void delegate()[] historyReady;
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => tid in tasks,
		taskAgent: (int tid) => agent,
		suggestionsEnabled: () => true,
		isUserFacingTask: (int tid) => true,
		snapshotTaskIds: () => tasks.keys,
		hasSubscribers: (int tid) => true,
		whenHistoryLoaded: (int tid, void delegate() ready) { historyReady ~= ready; },
		loadPromptTemplate: (int tid, string path) => path,
		persistTitle: (int, string) { assert(false, "late title persisted"); },
		broadcastTitleUpdate: (int, string) { assert(false, "late title broadcast"); },
		broadcastSuggestionTrace: (int tid, string id) {
			assert(tid == 1 && traceId.length == 0);
			traceId = id;
		},
		devMode: () => true,
		suggestionDebugRoot: () => fixture.path,
	));

	jobs.generateTitle(1, "First title");
	jobs.generateSuggestions(1);
	jobs.generateSuggestions(2);
	assert(historyReady.length == 2);
	historyReady[0]();
	assert(agent.jobs.length == 2);

	jobs.close();
	historyReady[1]();
	jobs.generateTitle(2, "New title");
	jobs.generateSuggestions(2);
	assert(historyReady.length == 2 && agent.jobs.length == 2);

	agent.jobs["prompts/generate-title.md"].fulfill("Late title");
	agent.jobs["prompts/generate-suggestions.md"].fulfill(`["late suggestion"]`);
	drainNextTicks();
	assert(tasks[1].title.length == 0 && traceId.length > 0);
	assert(readText(buildPath(fixture.path, traceId, "suggestions.json")) == `["late suggestion"]`);
}

version (unittest) private void testUnavailableTitle()
{
	import std.string : representation;
	import cydo.agent.resolver : TaskAgentState;
	import cydo.domain.tasks.model : Watermark;

	auto fixture = TestDir("dt");
	auto task = TaskData(1, "local", "/tmp");
	task.history.reset(Watermark.none());
	task.history.appendLive(Data((`{"tid":1,"ts":0,"event":{"type":"item/started",`
		~ `"item_type":"user_message","text":"hello"}}`).representation), null);
	enum reason = "Unknown configured agent: removed";
	string[] diagnostics;
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => &task,
		suggestionsEnabled: () => true,
		isUserFacingTask: (int tid) => true,
		hasSubscribers: (int tid) => true,
		whenHistoryLoaded: (int tid, void delegate() ready) { ready(); },
		loadPromptTemplate: (int tid, string path) => "Generate text",
		devMode: () => true,
		suggestionDebugRoot: () => fixture.path,
		broadcastSuggestionTrace: (int tid, string id) {},
		taskAgent: delegate Agent(int tid) {
			throw new TaskAgentUnavailable(TaskAgentState.unconfigured, reason);
		},
		reportUnavailableAgent: (int tid, string subject, string message) {
			assert(tid == task.tid);
			diagnostics ~= subject ~ ": " ~ message;
		},
	));

	jobs.generateTitle(task.tid, "hello");
	assert(task.titleGenHandle is null && task.suggestGenHandle is null);
	assert(diagnostics == ["Title generation skipped: " ~ reason]);
}

@("Title generation reports an unavailable agent and skips the one-shot")
unittest { testUnavailableTitle(); }

@("A shadow request does not launch if the last subscriber leaves during a history read")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	foreach (disconnect; [false, true])
	{
		auto fixture = new SuggestionQueueFixture;
		scope (exit) fixture.destroy();
		fixture.deferHistory = true;
		fixture.appendTurn("A retained question", "An inline option");

		fixture.jobs.generateSuggestions(1);
		assert(fixture.historyWaits == 1 && fixture.historyReady !is null);
		assert(fixture.agent.requests.length == 0 && fixture.broadcasts.length == 0);

		fixture.subscribed = !disconnect;
		fixture.historyReady();
		auto launches = fixture.agent.requests.length;
		auto traces = fixture.broadcasts.length;
		foreach (request; fixture.agent.requests)
			request.fulfill(`["Shadow option"]`);
		drainNextTicks();

		auto expected = disconnect ? 0 : 1;
		assert(traces == expected && launches == expected,
			format("disconnect=%s, expected %s traces and launches, got %s traces and %s launches",
				disconnect, expected, traces, launches));
	}
}

@("A post-undo shadow stays owed if its subscriber leaves during a history read")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto fixture = new SuggestionQueueFixture;
	scope (exit) fixture.destroy();
	fixture.deferHistory = true;
	fixture.appendTurn("A retained question", "An inline option");

	fixture.jobs.requestPostUndoSuggestions(1);
	assert(fixture.historyWaits == 1 && fixture.historyReady !is null);
	fixture.subscribed = false;
	fixture.historyReady();
	assert(fixture.task.postUndoSuggestionOwed);
	assert(fixture.broadcasts.length == 0 && fixture.agent.requests.length == 0);

	fixture.subscribed = true;
	fixture.deferHistory = false;
	fixture.jobs.onHistorySubscribed(1);
	assert(!fixture.task.postUndoSuggestionOwed);
	assert(fixture.broadcasts.length == 1 && fixture.agent.requests.length == 1);
	fixture.agent.requests[0].fulfill(`["Shadow option"]`);
	drainNextTicks();
}

@("Native title adoption replaces the one-shot and obeys opt-out, template, cancel, validation, and shutdown gates")
unittest
{
	import std.array : join;
	import std.range : repeat;
	import ae.utils.promise : Promise;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : ProcessLaunch;

	static class NativeTitleTestAgent : ClaudeCodeAgent, NativeTitleAgent
	{
		size_t oneShotCalls;

		override Promise!string completeOneShot(string prompt, string modelClass,
			ProcessLaunch launch, string workspace)
		{
			oneShotCalls++;
			return new Promise!string;
		}
	}

	// 1. Default reuse.
	{
		auto task = TaskData(1, "local", "/tmp");
		auto agent = new NativeTitleTestAgent;
		string[] persisted;
		string[] broadcast;
		auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int tid) => &task,
			taskAgent: (int tid) => agent,
			nativeTitlesEnabled: (int tid) => true,
			loadPromptTemplate: (int tid, string relativePath) => "{{ user_message }}",
			persistTitle: (int tid, string title) { persisted ~= title; },
			broadcastTitleUpdate: (int tid, string title) { broadcast ~= title; },
		));

		jobs.titleAcceptedSubmission(1, "First prompt");
		assert(task.title == "First prompt");
		assert(task.nativeTitlePending && !task.titleGenDone && task.titleGenHandle is null);
		assert(agent.oneShotCalls == 0);
		assert(persisted == ["First prompt"] && broadcast == ["First prompt"]);

		jobs.adoptNativeTitle(1, " Native\nTitle ");
		assert(task.title == "Native Title");
		assert(!task.nativeTitlePending && task.titleGenDone);
		assert(persisted == ["First prompt", "Native Title"]);
		assert(broadcast == ["First prompt", "Native Title"]);

		jobs.adoptNativeTitle(1, "Second Title");
		assert(task.title == "Native Title");
		assert(persisted.length == 2 && broadcast.length == 2);
	}

	// 2. Opt-out.
	{
		auto task = TaskData(1, "local", "/tmp");
		auto agent = new NativeTitleTestAgent;
		string[] persisted;
		string[] broadcast;
		auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int tid) => &task,
			taskAgent: (int tid) => agent,
			nativeTitlesEnabled: (int tid) => false,
			loadPromptTemplate: (int tid, string relativePath) => "{{ user_message }}",
			persistTitle: (int tid, string title) { persisted ~= title; },
			broadcastTitleUpdate: (int tid, string title) { broadcast ~= title; },
		));

		jobs.titleAcceptedSubmission(1, "Opt out prompt");
		assert(agent.oneShotCalls == 1);
		assert(!task.nativeTitlePending && task.titleGenHandle !is null);
		jobs.adoptNativeTitle(1, "Ignored Native Title");
		assert(task.title == "Opt out prompt");
		assert(persisted == ["Opt out prompt"] && broadcast == ["Opt out prompt"]);
	}

	// 3. Empty template disables both strategies without consulting nativeTitlesEnabled.
	{
		auto task = TaskData(1, "local", "/tmp");
		auto agent = new NativeTitleTestAgent;
		string[] persisted;
		string[] broadcast;
		auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int tid) => &task,
			taskAgent: (int tid) => agent,
			loadPromptTemplate: (int tid, string relativePath) => " ",
			persistTitle: (int tid, string title) { persisted ~= title; },
			broadcastTitleUpdate: (int tid, string title) { broadcast ~= title; },
		));

		jobs.titleAcceptedSubmission(1, "Empty template prompt");
		assert(task.title == "Empty template prompt");
		assert(agent.oneShotCalls == 0);
		assert(!task.nativeTitlePending && task.titleGenHandle is null);
		jobs.adoptNativeTitle(1, "Ignored Native Title");
		assert(task.title == "Empty template prompt");
		assert(persisted == ["Empty template prompt"] && broadcast == ["Empty template prompt"]);
	}

	// 4. Manual edit while pending closes the window.
	{
		auto task = TaskData(1, "local", "/tmp");
		auto agent = new NativeTitleTestAgent;
		string[] persisted;
		string[] broadcast;
		auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int tid) => &task,
			taskAgent: (int tid) => agent,
			nativeTitlesEnabled: (int tid) => true,
			loadPromptTemplate: (int tid, string relativePath) => "{{ user_message }}",
			persistTitle: (int tid, string title) { persisted ~= title; },
			broadcastTitleUpdate: (int tid, string title) { broadcast ~= title; },
		));

		jobs.titleAcceptedSubmission(1, "Pending prompt");
		assert(task.nativeTitlePending);
		jobs.cancelTitleGeneration(1);
		task.title = "Manual title";
		assert(!task.nativeTitlePending && task.titleGenDone);
		jobs.adoptNativeTitle(1, "Late Native Title");
		assert(task.title == "Manual title");
		assert(persisted == ["Pending prompt"] && broadcast == ["Pending prompt"]);
	}

	// 5. Invalid values keep the window open until a valid title arrives.
	{
		auto task = TaskData(1, "local", "/tmp");
		auto agent = new NativeTitleTestAgent;
		string[] persisted;
		string[] broadcast;
		auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int tid) => &task,
			taskAgent: (int tid) => agent,
			nativeTitlesEnabled: (int tid) => true,
			loadPromptTemplate: (int tid, string relativePath) => "{{ user_message }}",
			persistTitle: (int tid, string title) { persisted ~= title; },
			broadcastTitleUpdate: (int tid, string title) { broadcast ~= title; },
		));

		jobs.titleAcceptedSubmission(1, "Validation prompt");
		jobs.adoptNativeTitle(1, "");
		jobs.adoptNativeTitle(1, "x\x1by");
		jobs.adoptNativeTitle(1, "a".repeat(200).join);
		assert(task.nativeTitlePending && !task.titleGenDone);
		assert(task.title == "Validation prompt");
		assert(persisted.length == 1 && broadcast.length == 1);

		jobs.adoptNativeTitle(1, "Valid Title");
		assert(!task.nativeTitlePending && task.titleGenDone);
		assert(task.title == "Valid Title");
		assert(persisted == ["Validation prompt", "Valid Title"]);
		assert(broadcast == ["Validation prompt", "Valid Title"]);
	}

	// 6. Shutdown clears the window.
	{
		auto task = TaskData(1, "local", "/tmp");
		auto agent = new NativeTitleTestAgent;
		string[] persisted;
		string[] broadcast;
		auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int tid) => &task,
			taskAgent: (int tid) => agent,
			nativeTitlesEnabled: (int tid) => true,
			snapshotTaskIds: () => [1],
			loadPromptTemplate: (int tid, string relativePath) => "{{ user_message }}",
			persistTitle: (int tid, string title) { persisted ~= title; },
			broadcastTitleUpdate: (int tid, string title) { broadcast ~= title; },
		));

		jobs.titleAcceptedSubmission(1, "Shutdown prompt");
		assert(task.nativeTitlePending);
		jobs.close();
		assert(!task.nativeTitlePending);
		jobs.adoptNativeTitle(1, "After Shutdown");
		assert(task.title == "Shutdown prompt");
		assert(persisted.length == 1 && broadcast.length == 1);
	}

	// 7. Gates: preset nonempty title or empty userMessage do nothing.
	{
		auto preset = TaskData(1, "local", "/tmp");
		preset.title = "Preset";
		auto emptyMsg = TaskData(2, "local", "/tmp");
		auto agent = new NativeTitleTestAgent;
		auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int tid) => tid == 1 ? &preset : &emptyMsg,
			taskAgent: (int tid) => agent,
		));

		jobs.titleAcceptedSubmission(1, "Ignored prompt");
		assert(preset.title == "Preset" && !preset.nativeTitlePending && preset.titleGenHandle is null);
		jobs.titleAcceptedSubmission(2, "");
		assert(emptyMsg.title.length == 0 && !emptyMsg.nativeTitlePending && emptyMsg.titleGenHandle is null);
		assert(agent.oneShotCalls == 0);
	}
}
