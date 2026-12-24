/// CyDo MCP tool definitions and implementations.
module cydo.mcp.tools;

import cydo.protocol : CydoItemEnrichedEvent, AskQuestion, AskUserQuestionAnswers, Description;

import cydo.foundation.json : JSONFragment;
import cydo.mcp : McpName, McpResult, ToolCallCancellation;
import cydo.mcp.payloads : TaskResult;

private enum string mailboxDescription =
	"All waiting Task, Ask, Answer and Request calls return together with inbox entries in `events`. "
	~ "Match batches by Task and replies by qid. Events go to the matching waiting call or the oldest waiter. "
	~ "`result` has status `in_progress` if its work continues. `interruption` explains Background or parallel delivery. "
	~ "Handle each event, keep tids and qids, and never resend pending work. Question failures are tool errors. "
	~ "Idle tasks get one system message. Ending your turn with work outstanding leaves the task waiting for it. "
	~ "Call these tools alone in a message. If an immediate reply says to end your turn, do so.";

private enum string owedQuestionDescription =
	"If you owe the target an answer to a question it sent you, this call is refused. "
	~ "Answer that question first and put any clarification you need in the Answer.";

// These public MCP tools can return a carrier from WorkflowToolsBackend.awaitEvent.
package(cydo) enum CarrierTool : string
{
	task = "Task",
	ask = "Ask",
	answer = "Answer",
	request = "Request",
}

package(cydo) bool isCarrierTool(string name)
{
	import std.traits : EnumMembers;
	static foreach (tool; EnumMembers!CarrierTool)
		if (name == tool) return true;
	return false;
}

enum string taskToolDescription =
	"Start sub-tasks. Session instructions describe task types. Each child "
	~ "appears in the task tree and its `tid` opens it. Use Ask with that `tid` to follow up.\n\n"
	~ "Children that share your worktree start once you wait in a CyDo call or end your turn. "
	~ "You resume when they wait or finish. Each batch returns one result per "
	~ "child in request order, with its `tid` and output path when available. Task is refused if your running "
	~ "background work would overlap another writer in the same worktree.\n\n"
	~ mailboxDescription ~ "\n\n"
	~ "After restart, in-flight children resume, unfinished batches stay grouped, and unanswered questions "
	~ "and recovered results return to the inbox.";

enum string askToolDescription =
	"Ask another task in your workspace. Omit `tid` to ask your parent. "
	~ "Use Ask when you need information to continue. Your final message and output are delivered to your parent "
	~ "automatically when your task ends. " ~ owedQuestionDescription ~ "\n\n"
	~ mailboxDescription ~ "\n\n"
	~ "Example: you wait in Task for tasks 12 and 13 and in a parallel Ask (qid=40) to task 9. "
	~ "Task 13 asks you two questions and task 9 replies. Both calls return together. Task has "
	~ "`result: {tasks: [12, 13], status: \"in_progress\"}` and questions 41 and 42 in `events`. Ask has the reply to "
	~ "qid=40. Do not create tasks 12 and 13 again. Answer 41 returns `delivered` because you still owe 42. "
	~ "Answer 42 waits for tasks 12 and 13 and returns with the next event.";

enum string answerToolDescription =
	"Answer a question from a related task using the `qid` you received. "
	~ "A cancelled question returns an error. If answering requires work, finish it before calling Answer.\n\n"
	~ "If you still wait for a Task batch or a reply to your own question and owe no other question you have "
	~ "received, Answer waits like Ask. Otherwise it returns `status: \"delivered\"` at once. "
	~ "A waiting Answer reports `result` with status `complete` alongside its events. "
	~ "Tasks sharing your worktree cannot run until you wait or end your turn. Answer any other questions "
	~ "you owe or end your turn promptly. "
	~ "While background work you started is running and other tasks share your worktree, Answer is refused "
	~ "like Task and Ask.\n\n"
	~ mailboxDescription;

/// Static Handoff description shared by MCP-backed agents and Copilot's SDK tools.
enum string handoffToolDescription =
	"Hand off this task to a successor in a fresh session.\n\n"
	~ "Use this when the next phase should start in a fresh session. Detailed handoff "
	~ "guidance lives in the session instructions.\n\n"
	~ "After this session exits, a valid Handoff marks this task completed, then creates a "
	~ "child successor in a fresh session from the supplied prompt; the successor does not "
	~ "inherit this conversation.\n\n"
	~ "**This is a terminal action.** After calling mcp__cydo__Handoff, your session will end. "
	~ "Do not call any other tools after Handoff.";

enum string waitUntilToolDescription =
	"Sleep until a condition you can check with a shell command becomes true. Use it for waits " ~
	"of minutes to days. CyDo runs the command with sh -c in this task's sandbox, once right " ~
	"away and then every interval seconds. Exit 0 means the condition is met, 1 means not yet, " ~
	"and other exit codes, signals or timeouts mean the check failed.\n\n" ~
	"If the first check exits 0, the call returns its output and you continue. If it fails, fix " ~
	"the command and call again. If it exits 1, yield your turn immediately: do not call any " ~
	"other tools or generate further output. Your session ends and CyDo keeps checking. Later " ~
	"failed checks are shown to the user and retried.\n\n" ~
	"When the condition is met or timeout passes, your session resumes with the last check's " ~
	"output. An incoming message cancels the wait and tells you so. " ~
	"Call WaitUntil again if you still need to wait. Checks are time-limited and output is " ~
	"truncated, so print only what changed. Files you write persist between checks.\n\n" ~
	"Set blocking when the command itself waits until the condition is true. It then has no " ~
	"per-check time limit. CyDo may kill and restart it at any time, so it must check the current " ~
	"state before it starts waiting. It is restarted after interval seconds if it exits 1 or fails.\n\n" ~
	"To wait for another task to end without messaging it, use blocking with " ~
	"`cydo wait-task <tid>`. It prints `completed` or `failed`. A task that hands off ends there. " ~
	"Interactive tasks stay open until the user ends them, so use Ask to hear from those.";

enum string unsandboxedCommandToolDescription =
	"Run a shell command on the host with the user's shell, outside the task sandbox, "
	~ "with CyDo's environment. Use it only for work the sandbox prevents. "
	~ "The user may have to approve each call. A denied, unanswered, or cancelled request "
	~ "returns an error. A command that exceeds the timeout returns its output so far.";

enum string requestToolDescription =
	"Send a request to a singleton. Results follow the same inbox delivery rules as Ask. "
	~ owedQuestionDescription ~ "\n\nAvailable singletons:\n\n";

enum string createWorktreeToolDescription =
	"Create or reuse this task's Git worktree on branch `cydo/<tid>` and return its path. "
	~ "Your current working directory stays the same. Use `cd` to work in the worktree. "
	~ "Sub-tasks that inherit your worktree run in it, and sub-tasks with fork edges branch from it. "
	~ "You can call this once per task. "
	~ "Only top-level tasks have this tool; sub-tasks cannot call it.";

enum string createTaskToolDescription =
	"Create a new top-level CyDo task for the user. It is not your sub-task: "
	~ "you do not wait for it or receive its result, and it records you as its creator.\n\n"
	~ "Use this only when the user, or the project's instructions, tell you to create tasks. For example:\n"
	~ "- Triaging a list of bugs and creating a task for each\n"
	~ "- Opening a task for an unrelated bug you noticed while working on another task\n"
	~ "- Fanning out standalone follow-up improvements once a base feature has landed\n\n"
	~ "By default the task is a draft. It appears in the user's task list with `prompt` as its unsent first message, "
	~ "for the user to review, edit and send. Set `start` only when explicitly instructed to start the task. "
	~ "It then begins right away with `prompt` as its first message. "
	~ "You can start tasks only in your own workspace; elsewhere, create a draft.\n\n"
	~ "The new task does not see this conversation, so make `prompt` self-contained. "
	~ "The result contains the new task's `tid`.";

/// Specification for a single sub-task.
struct TaskSpec
{
	@Description("A short (3-5 word) description of the task")
	string description;
	@Description("The task type to create")
	string task_type;
	@Description("The child task prompt; see the session's Create Sub-Tasks guidance for context requirements")
	string prompt;
}

/// Tool interface — each method is an MCP tool.
/// Compile-time introspection generates metadata and dispatch.
interface CydoTools
{
	@Description("Execute a shell command and return its output.")
	@McpName("Bash")
	McpResult bash(
		@Description("The shell command to execute")
		string command
	);

	@Description(waitUntilToolDescription)
	@McpName("WaitUntil")
	McpResult waitUntil(
		@Description("What you are waiting for, shown to the user") string description,
		@Description("Shell command: exit 0 when met, 1 when not yet, other codes on error") string command,
		@Description("Seconds between checks. Omit for the server default; values below the server minimum are raised") int interval = 0,
		@Description("Give up and resume after this many seconds. Omit to wait indefinitely") int timeout = 0,
		@Description("The command waits by itself until the condition is met") bool blocking = false);

	@Description(unsandboxedCommandToolDescription)
	@McpName("UnsandboxedCommand")
	McpResult unsandboxedCommand(
		@Description("The command to run with the user's shell")
		string command,
		@Description("Briefly, what the command does and why it needs to run outside the sandbox; shown to the user")
		string description,
		@Description("Absolute host directory to run in")
		string cwd,
		@Description("Seconds before the command's process group is killed")
		int timeout
	);

	/+
	@Description("Read the contents of a file from the filesystem. Returns the file content as text.")
	@McpName("Read")
	McpResult read(
		@Description("The absolute path to the file to read")
		string file_path
	);
	+/

	@Description(taskToolDescription ~ "\n\nAvailable task types:\n\n{{creatable_task_types}}")
	@McpName(CarrierTool.task)
	McpResult createTasks(
		@Description("Task specifications to create")
		TaskSpec[] tasks
	);

	@Description(
		"Switch this task to a different mode within the same session.\n\n"
		~ "The current conversation context is preserved, you will receive new instructions, "
		~ "and the available tool set may change. Detailed mode guidance lives in the session "
		~ "instructions.\n\n"
		~ "**This is a terminal action.** After calling mcp__cydo__SwitchMode, yield your turn "
		~ "immediately — do not call any other tools or generate further output. "
		~ "The mode has not switched yet; you will receive new instructions when "
		~ "your session resumes.\n\n"
		~ "Available modes:\n\n{{switchmodes}}"
	)
	@McpName("SwitchMode")
	McpResult switchMode(
		@Description("The mode to switch to (e.g., 'done', 'implement', 'decompose')")
		string continuation
	);

	@Description(handoffToolDescription ~ "\n\nAvailable handoffs:\n\n{{handoffs}}")
	@McpName("Handoff")
	McpResult handoff(
		@Description("The handoff name to follow (e.g., 'small_fix', 'needs_plan', 'done')")
		string continuation,
		@Description("The prompt for the successor task — include all findings and context needed")
		string prompt
	);

	@Description(
	    "Ask the user one or more questions during execution. Use when you need to:\n"
	    ~ "- Gather user preferences or requirements\n"
	    ~ "- Clarify ambiguous instructions\n"
	    ~ "- Get decisions on implementation choices\n"
	    ~ "- Offer choices about what direction to take\n\n"
	    ~ "Users can always choose \"Other\" to provide custom text input.\n"
	    ~ "Use multiSelect: true to allow multiple answers per question.\n"
	    ~ "If you recommend a specific option, make it the first option with \"(Recommended)\" in the label.\n"
	    ~ "Sub-tasks cannot use it; they ask their parent with Ask."
	)
	@McpName("AskUserQuestion")
	McpResult askUserQuestion(
	    @Description("Array of questions to ask the user")
	    AskQuestion[] questions
	);

	@Description(askToolDescription)
	@McpName(CarrierTool.ask)
	McpResult ask(
	    @Description("The question to ask")
	    string message,
	    @Description("Target task ID. Omit to ask your parent task. "
	        ~ "Pass tid when asking a specific task by ID.")
	    int tid = -1
	);

	@Description(answerToolDescription)
	@McpName(CarrierTool.answer)
	McpResult answer(
	    @Description("The ID of the question received in a tool result or system message")
	    int qid,
	    @Description("Your answer")
	    string message
	);

	@Description(requestToolDescription ~ "{{singletons}}")
	@McpName(CarrierTool.request)
	McpResult request(
	    @Description("Name of the singleton to ask") string to,
	    @Description("The request to send") string message
	);

	@Description(createTaskToolDescription ~ "\n\nAvailable entry points:\n\n{{creatable_entry_points}}")
	@McpName("CreateTask")
	McpResult createUserTask(
		@Description("The task's request, self-contained: the draft text, or the first message if started")
		string prompt,
		@Description("Short title for the task list. Omit to derive it from the prompt")
		string title = "",
		@Description("Entry point to create the task at, from the list above. Omit to use the one marked (default)")
		string entry_point = "",
		@Description("Absolute path of the project to create the task in. Defaults to your current project")
		string project = "",
		@Description("Start the task immediately instead of leaving it as a draft. Only when explicitly instructed")
		bool start = false
	);
	@Description(createWorktreeToolDescription)
	@McpName("CreateWorktree")
	McpResult createWorktree();
}

import ae.utils.promise : Promise;

/// Child task launch result preserved in request order.
struct LaunchedTask
{
	int childTid;
}

alias TaskLaunch = LaunchedTask delegate();

/// Result of validating a single Task spec.
/// On success, prepare returns the synchronous child launch after worktree preparation.
struct ValidatedTask
{
	McpResult error;
	Promise!TaskLaunch delegate() prepare;
	bool delegate() wouldCreateSharer;
	McpResult delegate() checkPlacement;
}

/// Backend interface — methods that CydoToolsImpl needs from the application.
/// App implements this; the indirection breaks the compile-time dependency on cydo.server.app.
/// CyDo-side metadata about this call, shown on its card. Leave item_id unset.
interface ToolCallEnricher
{
	void enrich(CydoItemEnrichedEvent enrichment);
}

interface ToolsBackend
{
	ValidatedTask handleCreateTask(string callerTid, ToolCallEnricher call, int specIndex,
		string description, string taskType, string prompt);
	bool wouldBeWriter(string callerTid, string taskType);
	McpResult backgroundTaskRefusal(string callerTid, ToolCallEnricher call, bool wouldCreateSharer);
	McpResult handleSwitchMode(string callerTid, string continuation);
	Promise!McpResult handleCreateWorktree(string callerTid);
	McpResult handleHandoff(string callerTid, string continuation, string prompt);
	Promise!McpResult handleAskUserQuestion(string callerTid, AskQuestion[] questions);
	Promise!McpResult handleBash(string callerTid, string command);
	Promise!McpResult handleWaitUntil(string callerTid, string description, string command,
		int interval, int timeout, bool blocking, ToolCallCancellation cancellation);
	Promise!McpResult handleUnsandboxedCommand(string callerTid, string command,
		string description, string cwd, int timeout, ToolCallCancellation cancellation);
	bool callerTreeKilled(string callerTid);
	/// Validate the caller and its eligibility. An error leaves no tree turn held.
	Promise!McpResult acquireTreeTurn(string callerTid);
	void releaseTreeTurn(string callerTid);
	McpResult subtaskBatchEligibility(string callerTid);
	Promise!McpResult registerBatchAndAwait(string callerTid, ToolCallEnricher call,
		LaunchedTask[] launchedTasks, ToolCallCancellation cancellation);
	Promise!McpResult handleAsk(string callerTid, ToolCallEnricher call, string message, int targetTid,
		ToolCallCancellation cancellation);
	Promise!McpResult handleAnswer(string callerTid, ToolCallEnricher call, int qid, string message,
		ToolCallCancellation cancellation);
	Promise!McpResult handleRequest(string callerTid, ToolCallEnricher call, string target, string message,
		ToolCallCancellation cancellation);
	Promise!McpResult handleCreateUserTask(string callerTid, string prompt, string title,
		string entryPoint, string project, bool start, ToolCallCancellation cancellation);
}

/// Tool implementation — constructed per MCP call with the calling App and task ID.
/// Async tools (e.g. Task) use fiber-based await to block until completion.
class CydoToolsImpl : CydoTools
{
	private ToolsBackend app;
	private string callerTid;
	private ToolCallEnricher call;
	private ToolCallCancellation cancellation;

	this(ToolsBackend app, string callerTid, ToolCallEnricher call, ToolCallCancellation cancellation)
	{
		assert(cancellation !is null, "Tool implementation needs its call cancellation token");
		this.app = app;
		this.callerTid = callerTid;
		this.call = call;
		this.cancellation = cancellation;
	}

	McpResult bash(string command)
	{
		import ae.utils.promise.await : await;
		return app.handleBash(callerTid, command).await();
	}

	McpResult waitUntil(string description, string command, int interval, int timeout, bool blocking)
	{
		import ae.utils.promise.await : await;
		return app.handleWaitUntil(callerTid, description, command, interval, timeout, blocking,
			cancellation).await();
	}

	McpResult unsandboxedCommand(string command, string description, string cwd, int timeout)
	{
		import ae.utils.promise.await : await;
		return app.handleUnsandboxedCommand(callerTid, command, description, cwd, timeout, cancellation).await();
	}

	/+
	McpResult read(string file_path)
	{
		import std.file : exists, isFile, readText;

		if (!exists(file_path))
			return McpResult("File not found: " ~ file_path, true);

		if (!isFile(file_path))
			return McpResult("Not a file: " ~ file_path, true);

		try
		{
			auto content = readText(file_path);
			return McpResult(content, false);
		}
		catch (Exception e)
			return McpResult("Error reading file: " ~ e.msg, true);
	}
	+/

	McpResult createTasks(TaskSpec[] tasks)
	{
		import cydo.foundation.json : JSONFragment, toJson;
		import ae.utils.promise : Promise;
		import ae.utils.promise.await : await;
		import std.array : join;
		import std.conv : to;

		if (tasks.length == 0)
			return McpResult("No tasks provided", true);

		// Phase 1: validate all specs without executing any.
		auto validated = new ValidatedTask[tasks.length];
		foreach (i, ref spec; tasks)
			validated[i] = app.handleCreateTask(callerTid, call, cast(int)i, spec.description, spec.task_type, spec.prompt);

		// If any spec failed validation, report all errors and abort.
		string[] errors;
		ValidatedTask firstError;
		foreach (i, ref vt; validated)
			if (vt.prepare is null)
			{
				if (errors.length == 0) firstError = vt;
				errors ~= tasks.length == 1
					? vt.error.text
					: "Task " ~ to!string(i + 1) ~ " (" ~ tasks[i].task_type ~ "): " ~ vt.error.text;
			}
		if (errors.length > 0)
		{
			// For a single failure, preserve the structured content from validation.
			if (errors.length == 1)
				return firstError.error;
			// Multiple failures: aggregate into a single TaskResult.
			auto msg = errors.join("\n");
			return McpResult.structured(toJson(TaskResult(
				summary: msg,
				error: msg,
				status: "error",
			)), true);
		}

		// Prepare every child before starting any child or registering the batch.
		Promise!McpResult batch;
		{
			auto turn = app.acquireTreeTurn(callerTid).await();
			if (turn.isError)
				return turn;
			scope (exit) app.releaseTreeTurn(callerTid);
			auto eligibility = app.subtaskBatchEligibility(callerTid);
			if (eligibility.isError)
				return eligibility;
			foreach (ref spec; validated)
			{
				auto placement = spec.checkPlacement();
				if (placement.isError)
					return placement;
			}
			// Reject batches with multiple writers to avoid worktree conflicts.
			int writerCount;
			foreach (ref spec; tasks)
				if (app.wouldBeWriter(callerTid, spec.task_type))
					writerCount++;
			if (writerCount > 1)
				return McpResult(
					"Cannot run multiple non-read-only tasks in parallel: they would share the same worktree. Run them sequentially, or use task types which work in their own worktrees.",
					true);
			import std.algorithm : any;
			bool wouldCreateSharer = validated.any!(spec => spec.wouldCreateSharer());
			auto backgroundRefusal = app.backgroundTaskRefusal(callerTid, call, wouldCreateSharer);
			if (backgroundRefusal.isError)
				return backgroundRefusal;
			TaskLaunch[] launches;
			foreach (ref vt; validated)
			{
				if (app.callerTreeKilled(callerTid))
					break;
				launches ~= vt.prepare().await();
			}

			auto launched = new LaunchedTask[launches.length];
			foreach (i, launch; launches)
				launched[i] = launch();
			batch = app.registerBatchAndAwait(callerTid, call, launched, cancellation);
		}
		return batch.await();
	}

	McpResult createWorktree()
	{
		import ae.utils.promise.await : await;
		return app.handleCreateWorktree(callerTid).await();
	}

	McpResult switchMode(string continuation)
	{
		return app.handleSwitchMode(callerTid, continuation);
	}

	McpResult handoff(string continuation, string prompt)
	{
		import ae.utils.promise.await : await;

		auto turn = app.acquireTreeTurn(callerTid).await();
		if (turn.isError)
			return turn;
		scope (exit) app.releaseTreeTurn(callerTid);
		if (cancellation.cancelled)
			return McpResult("Handoff was cancelled", true);
		return app.handleHandoff(callerTid, continuation, prompt);
	}

	McpResult askUserQuestion(AskQuestion[] questions)
	{
		import ae.utils.promise.await : await;
		return app.handleAskUserQuestion(callerTid, questions).await();
	}

	McpResult ask(string message, int tid = -1)
	{
		import ae.utils.promise.await : await;
		return app.handleAsk(callerTid, call, message, tid, cancellation).await();
	}

	McpResult answer(int qid, string message)
	{
		import ae.utils.promise.await : await;
		return app.handleAnswer(callerTid, call, qid, message, cancellation).await();
	}

	McpResult request(string to, string message)
	{
		import ae.utils.promise.await : await;
		return app.handleRequest(callerTid, call, to, message, cancellation).await();
	}

	McpResult createUserTask(string prompt, string title, string entry_point,
		string project, bool start)
	{
		import ae.utils.promise.await : await;
		return app.handleCreateUserTask(callerTid, prompt, title, entry_point, project, start, cancellation).await();
	}
}

@("subtask eligibility errors take precedence over the writer preflight")
unittest
{
	import cydo.foundation.json : jsonParse, toJson;
	import cydo.mcp.payloads : TaskResult;
	import std.algorithm.searching : canFind;

	final class FakeToolsBackend : ToolsBackend
	{
		ValidatedTask handleCreateTask(string callerTid, ToolCallEnricher call, int specIndex,
			string description, string taskType, string prompt)
		{
			auto message = "outside configured workspace: " ~ taskType;
			return ValidatedTask(McpResult.structured(toJson(TaskResult(
				summary: message,
				error: message,
				status: "error",
			)), true));
		}

		McpResult backgroundTaskRefusal(string callerTid, ToolCallEnricher call, bool wouldCreateSharer) { return McpResult.init; }

		bool wouldBeWriter(string callerTid, string taskType)
		{
			return true;
		}

		Promise!McpResult handleCreateWorktree(string callerTid)
		{
			assert(0, "unexpected call");
		}

		McpResult handleSwitchMode(string callerTid, string continuation)
		{
			assert(0, "unexpected call");
		}

		McpResult handleHandoff(string callerTid, string continuation, string prompt)
		{
			assert(0, "unexpected call");
		}

		Promise!McpResult handleAskUserQuestion(string callerTid, AskQuestion[] questions)
		{
			assert(0, "unexpected call");
		}

		Promise!McpResult handleBash(string callerTid, string command)
		{
			assert(0, "unexpected call");
		}

		Promise!McpResult handleWaitUntil(string callerTid, string description, string command,
			int interval, int timeout, bool blocking, ToolCallCancellation cancellation)
		{
			assert(false);
		}

		Promise!McpResult handleUnsandboxedCommand(string callerTid, string command,
			string description, string cwd, int timeout, ToolCallCancellation cancellation)
		{
			assert(0, "unexpected call");
		}

		bool callerTreeKilled(string callerTid) { assert(0, "unexpected call"); }
		Promise!McpResult acquireTreeTurn(string callerTid) { assert(0, "unexpected call"); }
		void releaseTreeTurn(string callerTid) { assert(0, "unexpected call"); }
		McpResult subtaskBatchEligibility(string callerTid) { assert(0, "unexpected call"); }

		Promise!McpResult registerBatchAndAwait(string callerTid, ToolCallEnricher call,
			LaunchedTask[] launchedTasks, ToolCallCancellation cancellation)
		{
			assert(0, "unexpected call");
		}

		Promise!McpResult handleAsk(string callerTid, ToolCallEnricher call, string message, int targetTid,
			ToolCallCancellation cancellation)
		{
			assert(0, "unexpected call");
		}

		Promise!McpResult handleAnswer(string callerTid, ToolCallEnricher call, int qid, string message,
			ToolCallCancellation cancellation)
		{
			assert(0, "unexpected call");
		}

		Promise!McpResult handleRequest(string callerTid, ToolCallEnricher call, string target, string message,
			ToolCallCancellation cancellation)
		{
			assert(0, "unexpected call");
		}

		Promise!McpResult handleCreateUserTask(string callerTid, string prompt, string title,
			string entryPoint, string project, bool start, ToolCallCancellation cancellation)
		{
			assert(0, "unexpected call");
		}
	}

	auto impl = new CydoToolsImpl(new FakeToolsBackend, "17", null, new ToolCallCancellation);
	auto result = impl.createTasks([
		TaskSpec("first", "alpha", "prompt a"),
		TaskSpec("second", "beta", "prompt b"),
	]);

	assert(result.isError);
	assert(result.structuredContent.json == result.text);
	assert(!result.text.canFind(`"output_file"`));
	assert(!result.text.canFind(`"worktree"`));
	assert(!result.text.canFind(`"note"`));
	assert(!result.text.canFind(`"tid"`));
	assert(!result.text.canFind(`"qid"`));
	assert(!result.text.canFind(`"commits"`));

	auto payload = jsonParse!TaskResult(result.text);
	auto expected = "Task 1 (alpha): " ~ toJson(TaskResult(
		summary: "outside configured workspace: alpha",
		error: "outside configured workspace: alpha",
		status: "error",
	)) ~ "\nTask 2 (beta): " ~ toJson(TaskResult(
		summary: "outside configured workspace: beta",
		error: "outside configured workspace: beta",
		status: "error",
	));
	assert(payload.summary == expected);
	assert(payload.error == expected);
	assert(payload.status == "error");
	assert(payload.output_file is null);
	assert(payload.worktree is null);
	assert(payload.note is null);
	assert(payload.tid == 0);
	assert(payload.commits is null);
}
