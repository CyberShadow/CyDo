module cydo.workflow.tasks.derived_text;

import std.datetime : Clock;
import std.file : exists, mkdir, mkdirRecurse, write;
import std.format : format;
import std.logger : tracef, warningf;
import std.path : buildPath;
import std.random : uniform;
import std.regex : ctRegex, matchFirst;

import ae.utils.json : jsonParse, toJson;

import cydo.agent.contract : Agent;
import cydo.domain.tasks.model : GeneratedSuggestions, TaskData;
import cydo.workflow.history.abbrev : buildAbbreviatedHistoryFromStrings;

struct DerivedTextJobsHost
{
	TaskData* delegate(int tid) getTask;
	/// Whether suggestion generation is enabled at all (config `suggestions`).
	/// Gating here stops the backend one-shots themselves, not just the display.
	bool delegate() suggestionsEnabled;
	int[] delegate() snapshotTaskIds;
	Agent delegate(int tid) agentForTask;
	bool delegate(int tid) hasSubscribers;
	void delegate(int tid, void delegate() ready) whenHistoryLoaded;
	string delegate(int tid, string relativePath, string[string] vars) readPromptFile;
	void delegate(int tid, string title) persistTitle;
	void delegate(int tid, string title) broadcastTitleUpdate;
	void delegate(int tid, GeneratedSuggestions suggestions) broadcastSuggestionsUpdate;
	void delegate(int tid, string text) emitTitleGenerationFailure;
	bool delegate() devMode;
	string delegate() suggestionDebugRoot;
}

class DerivedTextJobs
{
private:
	DerivedTextJobsHost host_;

public:
	this(DerivedTextJobsHost host)
	{
		host_ = host;
	}

	void cancelAll()
	{
		foreach (tid; host_.snapshotTaskIds())
			cancelTaskBackgroundWork(tid);
	}

	void cancelTaskBackgroundWork(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		if (td.titleGenKill !is null)
		{
			td.titleGenKill();
			td.titleGenKill = null;
		}
		cancelSessionBackgroundWork(tid);
	}

	void cancelTitleGeneration(int tid)
	{
		auto td = host_.getTask(tid);
		assert(td !is null);
		auto kill = td.titleGenKill;
		td.titleGenHandle = null;
		td.titleGenKill = null;
		td.titleGenDone = true;
		if (kill !is null)
			kill();
	}

	void cancelSessionBackgroundWork(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		if (td.suggestGenKill !is null)
		{
			td.suggestGenKill();
			td.suggestGenKill = null;
		}
	}

	void clearSuggestions(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		td.lastSuggestions = GeneratedSuggestions.init;
	}

	void discardInFlightSuggestions(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		td.suggestGenHandle = null;
		td.suggestGeneration++;
	}

	void invalidateSuggestions(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		td.lastSuggestions = GeneratedSuggestions.init;
		td.suggestGeneration++;
		if (td.suggestGenKill !is null)
			td.suggestGenKill();
		td.suggestGenHandle = null;
		td.suggestGenKill = null;
	}

	void onHistorySubscribed(int tid)
	{
		auto td = host_.getTask(tid);
		assert(td !is null, format!"History subscribe callback for missing task %d"(tid));
		if (td.suggestGenHandle is null && td.lastSuggestions.items.length == 0 && td.status == "alive")
			generateSuggestions(tid);
	}

	void generateTitle(int tid, string userMessage)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		if (td.titleGenDone || td.titleGenHandle !is null)
			return;

		auto msg = userMessage.length > 500 ? userMessage[0 .. 500] : userMessage;
		auto prompt = host_.readPromptFile(tid, "prompts/generate-title.md",
			["user_message": msg]);
		// An intentionally empty template disables title generation.
		if (prompt.length == 0)
			return;

		auto titleHandle = host_.agentForTask(tid).completeOneShot(prompt, "small", td.launch);
		td.titleGenHandle = titleHandle.promise;
		td.titleGenKill = titleHandle.cancel;
		auto promise = titleHandle.promise;
		promise.then((string title) {
			auto task = host_.getTask(tid);
			if (task is null || task.titleGenHandle !is promise)
				return;
			task.titleGenHandle = null;
			task.titleGenKill = null;
			task.titleGenDone = true;
			if (title.length > 0 && title.length < 200)
			{
				task.title = title;
				host_.persistTitle(tid, title);
				host_.broadcastTitleUpdate(tid, title);
			}
		}).except((Exception e) {
			auto task = host_.getTask(tid);
			if (task is null || task.titleGenHandle !is promise)
				return;
			task.titleGenHandle = null;
			task.titleGenKill = null;
			host_.emitTitleGenerationFailure(tid,
				"failed to generate title: " ~ e.msg);
		}).ignoreResult();
	}

	void generateSuggestions(int tid)
	{
		if (!host_.suggestionsEnabled())
			return;
		auto td = host_.getTask(tid);
		if (td is null)
			return;

		if (td.parentTid != 0)
			return;
		if (td.wasKilledByUser)
			return;
		if (td.suggestGenHandle !is null)
			return;
		if (!host_.hasSubscribers(tid))
		{
			tracef("generateSuggestions[%d]: no subscribers, skipping", tid);
			return;
		}

		// The request is the job from here on: whatever discards in-flight
		// suggestions while history is being read discards it too.
		td.suggestGeneration++;
		auto requested = td.suggestGeneration;
		host_.whenHistoryLoaded(tid, () => generateSuggestionsFromHistory(tid, requested));
	}

	string recordSuggestionFeedback(int tid, string traceId, string note)
	{
		if (!host_.devMode())
			return "Suggestion feedback requires dev_mode";

		static immutable tracePattern = ctRegex!`^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}-(\d+)-[0-9a-f]{8}$`;
		auto match = traceId.matchFirst(tracePattern);
		if (match.empty || match.hit != traceId)
			return "Invalid suggestion trace ID";
		if (match[1] != format("%d", tid))
			return "Suggestion trace belongs to a different task";

		auto dir = buildPath(host_.suggestionDebugRoot(), traceId);
		if (!exists(buildPath(dir, "output.txt")))
			return "Unknown suggestion trace";
		auto marker = buildPath(dir, "feedback.json");
		if (exists(marker))
			return "Suggestion trace already flagged";

		static struct Feedback
		{
			string timestamp;
			string note;
		}
		write(marker, toJson(Feedback(suggestionDebugTimestamp(), note)));
		return null;
	}

	private void generateSuggestionsFromHistory(int tid, uint capturedGen)
	{
		auto td = host_.getTask(tid);
		if (td is null || td.suggestGeneration != capturedGen)
			return;
		string[] envelopes;
		foreach (ref d; td.history)
			envelopes ~= cast(string) d.toGC();
		auto history = buildAbbreviatedHistoryFromStrings(envelopes);
		if (history.length == 0)
		{
			tracef("generateSuggestions[%d]: empty history, skipping", tid);
			return;
		}

		auto prompt = host_.readPromptFile(tid, "prompts/generate-suggestions.md",
			["conversation": history]);
		// An intentionally empty template disables suggestion generation.
		if (prompt.length == 0)
		{
			warningf("generateSuggestions[%d]: prompt template is empty", tid);
			return;
		}
		tracef("generateSuggestions[%d]: spawning one-shot (history.length=%d)", tid, history.length);

		string debugDir;
		string traceId;
		if (host_.devMode())
		{
			auto timestamp = suggestionDebugTimestamp();
			traceId = format("%s-%d-%08x", timestamp, tid, uniform!uint());
			auto root = host_.suggestionDebugRoot();
			mkdirRecurse(root);
			debugDir = buildPath(root, traceId);
			mkdir(debugDir);

			string jsonlContent;
			foreach (ref d; td.history)
				jsonlContent ~= cast(string) d.toGC() ~ "\n";
			write(debugDir ~ "/context.jsonl", jsonlContent);

			static struct DebugMeta
			{
				int tid;
				string agentName;
				string taskType;
				string timestamp;
				string traceId;
				size_t historyLength;
				ulong historyGeneration;
			}

			write(debugDir ~ "/meta.json",
				toJson(DebugMeta(tid, td.agentName, td.taskType, timestamp,
					traceId, td.history.length, td.history.generation)));
		}

		auto suggestHandle = host_.agentForTask(tid).completeOneShot(prompt, "small", td.launch);
		td.suggestGenHandle = suggestHandle.promise;
		td.suggestGenKill = suggestHandle.cancel;
		td.suggestGenHandle.then((string result) {
			auto task = host_.getTask(tid);
			if (task is null)
				return;
			if (task.suggestGeneration != capturedGen)
				return;
			task.suggestGenHandle = null;
			task.suggestGenKill = null;

			if (debugDir.length)
			{
				write(debugDir ~ "/input.txt", prompt);
				write(debugDir ~ "/output.txt", result);
			}

			string[] suggestionList;
			try
				suggestionList = jsonParse!(string[])(result);
			catch (Exception e)
			{
				warningf("generateSuggestions: failed to parse result: %s\n---\n%s\n---",
					e.msg, result);
				host_.broadcastSuggestionsUpdate(tid, GeneratedSuggestions.init);
				return;
			}

			task.lastSuggestions = GeneratedSuggestions(suggestionList, traceId);
			host_.broadcastSuggestionsUpdate(tid, task.lastSuggestions);
		}).except((Exception e) {
			warningf("generateSuggestions[%d]: one-shot failed: %s", tid, e.msg);
			auto task = host_.getTask(tid);
			if (task is null)
				return;
			task.suggestGenHandle = null;
			task.suggestGenKill = null;
			if (debugDir.length)
			{
				write(debugDir ~ "/input.txt", prompt);
				write(debugDir ~ "/error.txt", e.msg);
			}
		}).ignoreResult();
	}
}

private string suggestionDebugTimestamp()
{
	auto now = Clock.currTime;
	return format("%04d-%02d-%02dT%02d:%02d:%02d",
		now.year, cast(int) now.month, now.day, now.hour, now.minute, now.second);
}

// A suggestion request is the job from the moment it is made: discarding
// in-flight suggestions while its history is being read discards it.
unittest
{
	import ae.sys.data : Data;
	import std.string : representation;
	import cydo.domain.tasks.model : Watermark;

	auto task = TaskData(1, "local", "/tmp");
	task.history.reset(Watermark.none());
	task.history.appendLive(Data((`{"tid":1,"timestamp":0,"event":{"type":"item/started",`
		~ `"item_type":"user_message","text":"hello"}}`).representation), null);
	void delegate()[] ready;
	size_t promptReads;
	auto jobs = new DerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => &task,
		suggestionsEnabled: () => true,
		hasSubscribers: (int tid) => true,
		whenHistoryLoaded: (int tid, void delegate() dg) { ready ~= dg; },
		readPromptFile: (int tid, string relativePath, string[string] vars) {
			promptReads++;
			return "";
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
	import cydo.agent.contract : OneShotHandle;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : ProcessLaunch;

	static class DelayedTitleAgent : ClaudeCodeAgent
	{
		Promise!string[] completions;
		size_t cancellations;

		override OneShotHandle completeOneShot(string prompt, string modelClass,
			ProcessLaunch launch)
		{
			auto completion = new Promise!string;
			completions ~= completion;
			return OneShotHandle(completion, () { cancellations++; });
		}
	}

	auto task = TaskData(1, "local", "/tmp");
	auto agent = new DelayedTitleAgent;
	string[] persisted;
	string[] broadcast;
	auto jobs = new DerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => &task,
		agentForTask: (int tid) => agent,
		readPromptFile: (int tid, string relativePath, string[string] vars) => vars["user_message"],
		persistTitle: (int tid, string title) { persisted ~= title; },
		broadcastTitleUpdate: (int tid, string title) { broadcast ~= title; },
	));

	jobs.generateTitle(1, "First prompt");
	assert(agent.completions.length == 1);
	jobs.cancelTitleGeneration(1);
	task.title = "User title";
	assert(agent.cancellations == 1);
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
	agent.completions[1].fulfill("Generated draft title");
	socketManager.loop();

	assert(task.title == "Generated draft title");
	assert(persisted == [task.title] && broadcast == [task.title]);
}

unittest
{
	import ae.net.asockets : socketManager;
	import ae.sys.data : Data;
	import ae.utils.promise : Promise;
	import std.file : dirEntries, exists, readText, rmdirRecurse, SpanMode, tempDir;
	import std.json : parseJSON;
	import std.path : baseName;
	import std.regex : matchFirst, regex;
	import std.string : representation;
	import std.uuid : randomUUID;
	import cydo.agent.contract : OneShotHandle;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.domain.tasks.model : Watermark;
	import cydo.runtime.launch.types : ProcessLaunch;

	static class SuggestionAgent : ClaudeCodeAgent
	{
		Promise!string completion;

		override OneShotHandle completeOneShot(string prompt, string modelClass,
			ProcessLaunch launch)
		{
			completion = new Promise!string;
			return OneShotHandle(completion, () {});
		}
	}

	enum tid = 1;
	foreach (devMode; [true, false])
	{
		auto scratch = buildPath(tempDir(), "cydo-suggestion-traces-" ~ randomUUID().toString());
		mkdir(scratch);
		scope(exit) rmdirRecurse(scratch);
		auto root = buildPath(scratch, "suggestion-debug");
		auto task = TaskData(tid, "local", scratch);
		task.history.reset(Watermark.none());
		task.history.appendLive(Data((`{"tid":1,"timestamp":0,"event":{"type":"item/started",`
			~ `"item_type":"user_message","text":"hello"}}`).representation), null);

		auto agent = new SuggestionAgent;
		GeneratedSuggestions[] broadcasts;
		auto jobs = new DerivedTextJobs(DerivedTextJobsHost(
			getTask: (int id) => id == tid ? &task : null,
			suggestionsEnabled: () => true,
			hasSubscribers: (int id) => true,
			whenHistoryLoaded: (int id, void delegate() ready) { ready(); },
			readPromptFile: (int id, string path, string[string] vars) => vars["conversation"],
			agentForTask: (int id) => agent,
			broadcastSuggestionsUpdate: (int id, GeneratedSuggestions suggestions) {
				assert(id == tid);
				broadcasts ~= suggestions;
			},
			devMode: () => devMode,
			suggestionDebugRoot: () => root,
		));

		foreach (item; devMode ? ["First suggestion", "Second suggestion"] : ["Suggestion"])
		{
			jobs.generateSuggestions(tid);
			agent.completion.fulfill(toJson([item]));
			socketManager.loop();
			assert(task.lastSuggestions == broadcasts[$ - 1]);
			assert(task.lastSuggestions.items == [item]);
		}

		if (!devMode)
		{
			assert(broadcasts.length == 1 && broadcasts[0].traceId.length == 0);
			assert(task.lastSuggestions.traceId.length == 0);
			assert(!exists(root));
			continue;
		}

		assert(broadcasts.length == 2 && broadcasts[0].traceId != broadcasts[1].traceId);
		string[] traces;
		foreach (entry; dirEntries(root, SpanMode.shallow))
		{
			assert(entry.isDir);
			traces ~= entry.name.baseName;
		}
		assert(traces.length == 2);
		foreach (suggestions; broadcasts)
		{
			import std.algorithm : canFind;
			auto traceId = suggestions.traceId;
			assert(traces.canFind(traceId));
			assert(!traceId.matchFirst(regex(`^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}-1-[0-9a-f]{8}$`)).empty);
			auto dir = buildPath(root, traceId);
			assert(exists(buildPath(dir, "context.jsonl")));
			assert(exists(buildPath(dir, "input.txt")));
			assert(jsonParse!(string[])(readText(buildPath(dir, "output.txt"))) == suggestions.items);
			auto meta = parseJSON(readText(buildPath(dir, "meta.json")));
			assert(meta["traceId"].str == traceId);
			assert(meta["historyLength"].integer == 1);
			assert(meta["historyGeneration"].integer == task.history.generation);
		}
	}
}

unittest
{
	import std.file : readText, rmdirRecurse, tempDir;
	import std.json : parseJSON;
	import std.uuid : randomUUID;

	auto root = buildPath(tempDir(), "cydo-suggestion-feedback-" ~ randomUUID().toString());
	mkdir(root);
	scope(exit) rmdirRecurse(root);
	auto jobs = new DerivedTextJobs(DerivedTextJobsHost(
		devMode: () => true,
		suggestionDebugRoot: () => root,
	));

	foreach (index, note; ["bad", ""])
	{
		auto traceId = format("2026-11-28T12:00:00-7-%08x", index);
		auto dir = buildPath(root, traceId);
		mkdir(dir);
		write(buildPath(dir, "output.txt"), `["Next step"]`);
		assert(jobs.recordSuggestionFeedback(7, traceId, note) is null);
		auto feedback = parseJSON(readText(buildPath(dir, "feedback.json")));
		assert(feedback["note"].str == note);
		assert(feedback["timestamp"].str.length > 0);
	}
}

unittest
{
	import std.file : dirEntries, readText, rmdirRecurse, SpanMode, tempDir;
	import std.uuid : randomUUID;

	auto scratch = buildPath(tempDir(), "cydo-suggestion-rejections-" ~ randomUUID().toString());
	auto root = buildPath(scratch, "suggestion-debug");
	mkdirRecurse(root);
	scope(exit) rmdirRecurse(scratch);
	bool devMode = true;
	auto jobs = new DerivedTextJobs(DerivedTextJobsHost(
		devMode: () => devMode,
		suggestionDebugRoot: () => root,
	));

	enum validId = "2026-11-28T12:00:00-7-1234abcd";
	enum otherTid = "2026-11-28T12:00:00-8-1234abcd";
	enum incompleteId = "2026-11-28T12:00:00-7-00000000";
	foreach (id; [validId, otherTid, "../x", "nested/" ~ validId,
		"2026-11-28T12:00:00-7-1234abcg"])
	{
		auto dir = buildPath(root, id);
		mkdirRecurse(dir);
		write(buildPath(dir, "output.txt"), `["Next step"]`);
	}
	write(buildPath(root, "output.txt"), `["Next step"]`);
	auto incomplete = buildPath(root, incompleteId);
	mkdir(incomplete);
	write(buildPath(incomplete, "meta.json"), "{}");

	devMode = false;
	assert(jobs.recordSuggestionFeedback(7, validId, "bad") !is null);
	devMode = true;
	foreach (id; ["../x", "", "nested/" ~ validId, "2026-11-28T12:00:00-7-1234abcg",
		"2026-11-28T12:00:00-7-ffffffff", otherTid, incompleteId])
		assert(jobs.recordSuggestionFeedback(7, id, "bad") !is null, id);
	foreach (entry; dirEntries(scratch, "feedback.json", SpanMode.depth))
		assert(false, entry.name);

	assert(jobs.recordSuggestionFeedback(7, validId, "original") is null);
	auto marker = buildPath(root, validId, "feedback.json");
	auto original = readText(marker);
	assert(jobs.recordSuggestionFeedback(7, validId, "replacement") !is null);
	assert(readText(marker) == original);
}
