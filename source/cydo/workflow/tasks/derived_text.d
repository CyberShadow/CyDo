module cydo.workflow.tasks.derived_text;

import cydo.agent.resolver : TaskAgentUnavailable;
version (unittest) import cydo.foundation.testing : TestDir;

import std.datetime : Clock;
import std.exception : enforce;
import std.file : exists, mkdir, mkdirRecurse, write;
import std.format : format;
import std.logger : errorf, tracef, warningf;
import std.path : buildPath;
import std.random : uniform;
import std.regex : ctRegex, matchFirst;
import std.string : strip;

import ae.utils.json : jsonParse, toJson;

import cydo.agent.contract : Agent;
import cydo.domain.tasks.model : GeneratedSuggestions, TaskData, TaskStatus;
import cydo.domain.task_types.definition : substituteVars;
import cydo.workflow.tasks.suggestions : buildSuggestionPrompt, parseSuggestionOutput,
	suggestionModelClass, suggestionTemplatePath;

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
	string delegate(int tid, string relativePath) loadPromptTemplate;
	void delegate(int tid, string title) persistTitle;
	void delegate(int tid, string title) broadcastTitleUpdate;
	void delegate(int tid, GeneratedSuggestions suggestions) broadcastSuggestionsUpdate;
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
			host_.getTask(tid).titleGenHandle = null;
			discardInFlightSuggestions(tid);
		}
	}

	void cancelTitleGeneration(int tid)
	{
		auto td = host_.getTask(tid);
		assert(td !is null);
		td.titleGenHandle = null;
		td.titleGenDone = true;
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
		td.suggestPending = false;
		td.suggestGeneration++;
	}

	void invalidateSuggestions(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		td.lastSuggestions = GeneratedSuggestions.init;
		discardInFlightSuggestions(tid);
	}

	void onHistorySubscribed(int tid)
	{
		auto td = host_.getTask(tid);
		assert(td !is null, format!"History subscribe callback for missing task %d"(tid));
		if (td.lastSuggestions.items.length == 0 && td.status == "alive")
			generateSuggestions(tid);
	}

	void generateTitle(int tid, string userMessage)
	{
		if (closed_)
			return;
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		if (td.titleGenDone || td.titleGenHandle !is null)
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
			agent = host_.agentForTask(tid);
		catch (TaskAgentUnavailable e)
		{
			host_.reportUnavailableAgent(tid, "Title generation skipped", e.msg);
			return;
		}
		auto titleHandle = agent.completeOneShot(prompt, "small", td.launch, td.workspace);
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
		if (closed_ || !host_.suggestionsEnabled())
			return;
		auto td = host_.getTask(tid);
		if (td is null)
			return;

		if (td.parentTid != 0)
			return;
		if (td.wasKilledByUser)
			return;
		if (!host_.hasSubscribers(tid))
		{
			tracef("generateSuggestions[%d]: no subscribers, skipping", tid);
			return;
		}

		// The request is the job from here on: whatever discards in-flight
		// suggestions while history is being read discards it too.
		td.suggestGeneration++;
		if (td.suggestGenHandle !is null)
		{
			td.suggestPending = true;
			return;
		}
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
		auto built = buildSuggestionPrompt(envelopes, host_.loadPromptTemplate(tid, suggestionTemplatePath));
		if (built.history is null)
			return;
		auto prompt = built.prompt;
		// An intentionally empty template disables suggestion generation.
		if (prompt.strip.length == 0)
		{
			warningf("generateSuggestions[%d]: prompt template is empty", tid);
			return;
		}
		tracef("generateSuggestions[%d]: spawning one-shot (history.length=%d)", tid, built.history.length);

		string debugDir;
		string traceId;
		if (host_.devMode())
		{
			try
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
			catch (Exception e)
			{
				errorf("generateSuggestions[%d]: failed to set up trace: %s", tid, e);
				debugDir = null;
				traceId = null;
			}
		}

		Agent agent;
		try
			agent = host_.agentForTask(tid);
		catch (TaskAgentUnavailable e)
		{
			host_.reportUnavailableAgent(tid, "Suggestion generation skipped", e.msg);
			return;
		}
		auto suggestHandle = agent.completeOneShot(prompt, suggestionModelClass, td.launch, td.workspace);
		td.suggestGenHandle = suggestHandle;
		void settle(TaskData* task)
		{
			task.suggestGenHandle = null;
			if (task.suggestPending)
			{
				task.suggestPending = false;
				generateSuggestions(tid);
			}
		}
		bool writeTrace(string filename, string content)
		{
			if (!debugDir.length)
				return false;
			auto path = buildPath(debugDir, filename);
			try
			{
				write(path, content);
				return true;
			}
			catch (Exception e)
			{
				errorf("generateSuggestions[%d]: failed to write %s: %s", tid, path, e);
				return false;
			}
		}
		suggestHandle.then((string result) {
			auto task = host_.getTask(tid);
			if (task is null || task.suggestGenHandle !is suggestHandle)
				return;
			scope (exit) settle(task);
			if (task.suggestGeneration != capturedGen)
				return;

			writeTrace("input.txt", prompt);
			auto outputWritten = writeTrace("output.txt", result);

			string[] suggestionList;
			try
				suggestionList = parseSuggestionOutput(result);
			catch (Exception e)
			{
				warningf("generateSuggestions: failed to parse result: %s\n---\n%s\n---",
					e.msg, result);
				host_.broadcastSuggestionsUpdate(tid, GeneratedSuggestions.init);
				return;
			}

			task.lastSuggestions = GeneratedSuggestions(suggestionList, outputWritten ? traceId : null);
			host_.broadcastSuggestionsUpdate(tid, task.lastSuggestions);
		}, (Exception e) {
			auto task = host_.getTask(tid);
			if (task is null || task.suggestGenHandle !is suggestHandle)
				return;
			scope (exit) settle(task);
			if (task.suggestGeneration != capturedGen)
				return;
			warningf("generateSuggestions[%d]: one-shot failed: %s", tid, e.msg);
			writeTrace("input.txt", prompt);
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
	import ae.sys.data : Data;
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
		agentForTask: (int tid) => agent,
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

unittest
{
	import ae.net.asockets : socketManager;
	import ae.sys.data : Data;
	import ae.utils.promise : Promise;
	import std.algorithm : canFind;
	import std.file : dirEntries, exists, readText, rmdirRecurse, SpanMode, tempDir;
	import std.json : parseJSON;
	import std.path : baseName;
	import std.regex : matchFirst, regex;
	import std.string : representation;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.domain.tasks.model : Watermark;
	import cydo.runtime.launch.types : ProcessLaunch;

	static class SuggestionAgent : ClaudeCodeAgent
	{
		Promise!string completion;

		override Promise!string completeOneShot(string prompt, string modelClass,
			ProcessLaunch launch, string workspace)
		{
			completion = new Promise!string;
			return completion;
		}
	}

	enum tid = 1;
	foreach (devMode; [true, false])
	{
		auto fixture = TestDir("dt");
		auto scratch = buildPath(fixture.path, "cydo-suggestion-traces");
		mkdir(scratch);
		scope(exit) rmdirRecurse(scratch);
		auto root = buildPath(scratch, "suggestion-debug");
		auto task = TaskData(tid, "local", scratch);
		task.history.reset(Watermark.none());
		task.history.appendLive(Data((`{"tid":1,"ts":0,"event":{"type":"item/started",`
			~ `"item_type":"user_message","text":"hello"}}`).representation), null);

		auto agent = new SuggestionAgent;
		GeneratedSuggestions[] broadcasts;
		auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: (int id) => id == tid ? &task : null,
			suggestionsEnabled: () => true,
			hasSubscribers: (int id) => true,
			whenHistoryLoaded: (int id, void delegate() ready) { ready(); },
			loadPromptTemplate: (int id, string path) => path,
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

		enum invalidOutput = `{"suggestion":"expected an array"}`;
		jobs.generateSuggestions(tid);
		agent.completion.fulfill(invalidOutput);
		socketManager.loop();
		assert(broadcasts.length == 3 && broadcasts[$ - 1] == GeneratedSuggestions.init);

		string[] failedTraces;
		foreach (entry; dirEntries(root, SpanMode.shallow))
			if (!traces.canFind(entry.name.baseName))
				failedTraces ~= entry.name;
		assert(failedTraces.length == 1);
		assert(readText(buildPath(failedTraces[0], "output.txt")) == invalidOutput);

		traces ~= failedTraces[0].baseName;
		foreach (blockedFile; ["input.txt", "output.txt"])
		{
			jobs.generateSuggestions(tid);
			string blockedTraceId;
			foreach (entry; dirEntries(root, SpanMode.shallow))
				if (!traces.canFind(entry.name.baseName))
				{
					assert(blockedTraceId.length == 0);
					blockedTraceId = entry.name.baseName;
					mkdir(buildPath(entry.name, blockedFile));
				}
			assert(blockedTraceId.length > 0);
			traces ~= blockedTraceId;

			enum validItems = ["Publish even when the trace write fails"];
			auto previousBroadcasts = broadcasts.length;
			agent.completion.fulfill(toJson(validItems));
			socketManager.loop();
			auto expected = GeneratedSuggestions(validItems.dup, blockedFile == "input.txt" ? blockedTraceId : null);
			assert(broadcasts.length == previousBroadcasts + 1, blockedFile);
			assert(broadcasts[$ - 1] == expected, blockedFile);
			assert(task.lastSuggestions == expected, blockedFile);
		}

		// A file at the trace root makes directory creation fail regardless of permissions.
		rmdirRecurse(root);
		write(root, "");
		auto previousBroadcasts = broadcasts.length;
		jobs.generateSuggestions(tid);
		agent.completion.fulfill(`["Suggestion without a trace"]`);
		socketManager.loop();
		assert(broadcasts.length == previousBroadcasts + 1);
		assert(broadcasts[$ - 1] == GeneratedSuggestions(["Suggestion without a trace"]));
		assert(task.lastSuggestions == broadcasts[$ - 1]);
	}
}

unittest
{
	import std.file : readText, rmdirRecurse, tempDir;
	import std.json : parseJSON;
	import std.uuid : randomUUID;

	auto scratch = TestDir("dt");
	auto root = buildPath(scratch.path, "cydo-suggestion-feedback");
	mkdir(root);
	scope(exit) rmdirRecurse(root);
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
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

	auto fixture = TestDir("dt");
	auto scratch = buildPath(fixture.path, "cydo-suggestion-rejections");
	auto root = buildPath(scratch, "suggestion-debug");
	mkdirRecurse(root);
	scope(exit) rmdirRecurse(scratch);
	bool devMode = true;
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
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

@("Suggestion requests coalesce across history reload and publish only the latest result")
unittest
{
	import ae.sys.data : Data;
	import ae.utils.promise : Promise;
	import std.string : representation;
	import cydo.runtime.launch.types : ProcessLaunch;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.domain.tasks.model : Watermark;
	import cydo.foundation.testing : drainNextTicks;

	static class ControlledSuggestionAgent : ClaudeCodeAgent
	{
		Promise!string[] requests;

		override Promise!string completeOneShot(string prompt, string modelClass, ProcessLaunch launch, string workspace)
		{
			auto result = new Promise!string;
			requests ~= result;
			return result;
		}
	}

	auto task = TaskData(1, "local", "/tmp");
	task.history.reset(Watermark.none());
	task.history.appendLive(Data((`{"tid":1,"timestamp":0,"event":{"type":"item/started",`
		~ `"item_type":"user_message","text":"hello"}}`).representation), null);
	auto agent = new ControlledSuggestionAgent;
	GeneratedSuggestions[] broadcasts;
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => &task,
		suggestionsEnabled: () => true,
		agentForTask: (int tid) => agent,
		hasSubscribers: (int tid) => true,
		whenHistoryLoaded: (int tid, void delegate() ready) { ready(); },
		loadPromptTemplate: (int tid, string relativePath) => relativePath,
		broadcastSuggestionsUpdate: (int tid, GeneratedSuggestions suggestions) { broadcasts ~= suggestions; },
		devMode: () => false,
	));

	jobs.generateSuggestions(1);
	assert(agent.requests.length == 1);
	task.status = TaskStatus.alive;
	jobs.invalidateSuggestions(1);
	jobs.onHistorySubscribed(1);
	jobs.onHistorySubscribed(1);
	assert(agent.requests.length == 1);

	agent.requests[0].fulfill(`["stale"]`);
	drainNextTicks();
	assert(agent.requests.length == 2);
	assert(broadcasts.length == 0 && task.lastSuggestions.items.length == 0);

	agent.requests[1].fulfill(`["fresh"]`);
	drainNextTicks();
	assert(agent.requests.length == 2);
	assert(broadcasts == [GeneratedSuggestions(["fresh"])] && task.lastSuggestions.items == ["fresh"]);
}

@("Delayed suggestion jobs discard malformed history without starting a request")
unittest
{
	import ae.sys.data : Data;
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
		hasSubscribers: (int tid) => true,
		whenHistoryLoaded: (int tid, void delegate() ready) { historyReady = ready; },
		loadPromptTemplate: delegate string(int, string) { assert(false, "suggestion prompt read"); },
		agentForTask: delegate Agent(int) { assert(false, "suggestion agent requested"); },
		broadcastSuggestionsUpdate: (int, GeneratedSuggestions) { assert(false, "suggestions broadcast"); },
	));

	jobs.generateSuggestions(1);
	assert(historyReady !is null);
	historyReady();
	drainNextTicks();
	assert(task.suggestGenHandle is null && !task.suggestPending);
}

@("Closing derived text jobs discards pending work and rejects new requests")
unittest
{
	import ae.sys.data : Data;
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

	TaskData[int] tasks = [1: TaskData(1, "local", "/tmp"), 2: TaskData(2, "local", "/tmp")];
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
		agentForTask: (int tid) => agent,
		suggestionsEnabled: () => true,
		snapshotTaskIds: () => tasks.keys,
		hasSubscribers: (int tid) => true,
		whenHistoryLoaded: (int tid, void delegate() ready) { historyReady ~= ready; },
		loadPromptTemplate: (int tid, string path) => path,
		persistTitle: (int, string) { assert(false, "late title persisted"); },
		broadcastTitleUpdate: (int, string) { assert(false, "late title broadcast"); },
		broadcastSuggestionsUpdate: (int, GeneratedSuggestions) { assert(false, "late suggestions broadcast"); },
		devMode: () => false,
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
	assert(tasks[1].title.length == 0 && tasks[1].lastSuggestions.items.length == 0);
}

version (unittest) private void testUnavailableDerivedText(bool title)
{
	import ae.sys.data : Data;
	import std.string : representation;
	import cydo.agent.resolver : TaskAgentState;
	import cydo.domain.tasks.model : Watermark;

	auto task = TaskData(1, "local", "/tmp");
	task.history.reset(Watermark.none());
	task.history.appendLive(Data((`{"tid":1,"ts":0,"event":{"type":"item/started",`
		~ `"item_type":"user_message","text":"hello"}}`).representation), null);
	enum reason = "Unknown configured agent: removed";
	string[] diagnostics;
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => &task,
		suggestionsEnabled: () => true,
		hasSubscribers: (int tid) => true,
		whenHistoryLoaded: (int tid, void delegate() ready) { ready(); },
		loadPromptTemplate: (int tid, string path) => "Generate text",
		devMode: () => false,
		agentForTask: delegate Agent(int tid) {
			throw new TaskAgentUnavailable(TaskAgentState.unconfigured, reason);
		},
		reportUnavailableAgent: (int tid, string subject, string message) {
			assert(tid == task.tid);
			diagnostics ~= subject ~ ": " ~ message;
		},
	));

	if (title)
		jobs.generateTitle(task.tid, "hello");
	else
		jobs.generateSuggestions(task.tid);
	assert(task.titleGenHandle is null && task.suggestGenHandle is null);
	assert(diagnostics == [(title ? "Title" : "Suggestion") ~ " generation skipped: " ~ reason]);
}

@("Title generation reports an unavailable agent and skips the one-shot")
unittest { testUnavailableDerivedText(true); }

@("Suggestion generation reports an unavailable agent and skips the one-shot")
unittest { testUnavailableDerivedText(false); }
