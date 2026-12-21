module cydo.workflow.tasks.derived_text;


import cydo.agent.resolver : TaskAgentUnavailable;

import std.exception : enforce;
import std.string : strip;


import cydo.agent.contract : Agent, NativeTitleAgent;
import cydo.domain.tasks.model : TaskData, TaskTable;
import cydo.domain.task_types.definition : substituteVars;
import cydo.foundation.text.title : normalizeNativeTitle, truncateTitle;

struct DerivedTextJobsHost
{
	TaskData* delegate(int tid) getTask;
	bool delegate(int tid) nativeTitlesEnabled;
	int[] delegate() snapshotTaskIds;
	Agent delegate(int tid) taskAgent;
	string delegate(int tid, string relativePath) loadPromptTemplate;
	void delegate(int tid, string title) persistTitle;
	void delegate(int tid, string title) broadcastTitleUpdate;
	void delegate(int tid, string text) emitTitleGenerationFailure;
	void delegate(int tid, string subject, string reason) reportUnavailableAgent;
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
		userMessage = userMessage.strip;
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
	agent.completions[1].fulfill("Generated draft title");
	socketManager.loop();

	assert(task.title == "Generated draft title");
	assert(persisted == [task.title] && broadcast == [task.title]);
}

@("Closing derived text jobs discards pending work and rejects new requests")
unittest
{
	import ae.utils.promise : Promise;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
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
	TaskTable tasks;
	tasks[1] = TaskData(1, "local", "/tmp");
	tasks[2] = TaskData(2, "local", "/tmp");
	auto agent = new ShutdownTestAgent;
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => tid in tasks,
		taskAgent: (int tid) => agent,
		snapshotTaskIds: () => tasks.keys,
		loadPromptTemplate: (int tid, string path) => path,
		persistTitle: (int, string) { assert(false, "late title persisted"); },
		broadcastTitleUpdate: (int, string) { assert(false, "late title broadcast"); },
	));

	jobs.generateTitle(1, "First title");
	assert(agent.jobs.length == 1);

	jobs.close();
	jobs.generateTitle(2, "New title");
	assert(agent.jobs.length == 1);

	agent.jobs["prompts/generate-title.md"].fulfill("Late title");
	drainNextTicks();
	assert(tasks[1].title.length == 0);
}

version (unittest) private void testUnavailableTitle()
{
	import cydo.agent.resolver : TaskAgentState;

	auto task = TaskData(1, "local", "/tmp");
	enum reason = "Unknown configured agent: removed";
	string[] diagnostics;
	auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
		getTask: (int tid) => &task,
		loadPromptTemplate: (int tid, string path) => "Generate text",
		taskAgent: delegate Agent(int tid) {
			throw new TaskAgentUnavailable(TaskAgentState.unconfigured, reason);
		},
		reportUnavailableAgent: (int tid, string subject, string message) {
			assert(tid == task.tid);
			diagnostics ~= subject ~ ": " ~ message;
		},
	));

	jobs.generateTitle(task.tid, "hello");
	assert(task.titleGenHandle is null);
	assert(diagnostics == ["Title generation skipped: " ~ reason]);
}

@("Title generation reports an unavailable agent and skips the one-shot")
unittest { testUnavailableTitle(); }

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

		jobs.titleAcceptedSubmission(1, "  First prompt  \n");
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
		jobs.titleAcceptedSubmission(2, " \n ");
		assert(emptyMsg.title.length == 0 && !emptyMsg.nativeTitlePending && emptyMsg.titleGenHandle is null);
		assert(agent.oneShotCalls == 0);
	}
}
