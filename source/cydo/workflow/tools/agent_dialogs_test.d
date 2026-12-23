module cydo.workflow.tools.agent_dialogs_test;

version (unittest):

import ae.net.asockets : socketManager;
import ae.sys.data : Data;
import core.thread : Thread;
import cydo.agent.resolver : TaskAgentState, TaskAgentUnavailable;
import cydo.agent.session : AgentDialog, agentDialogNowMs, AgentDialogOutcome, AgentDialogSession;
import core.time : Duration, msecs, seconds;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt, PermissionSettings;
import cydo.domain.storage.persistence : LoadedHistory;
import cydo.domain.tasks.model : PendingPermission, TaskData, Watermark;
import cydo.foundation.json : OwnedJSONFragment, JSONFragment, jsonParse, toJson;
import cydo.protocol : AgentDialogCancelTimeoutRequest, AgentFormField, AgentFormFieldType,
	TaskStatus, AgentDialogKind, AgentDialogMessage, AgentDialogResponseRequest,
	AgentDialogResult, AskOption, AskQuestion, WsMessage, WsRequestType;
import cydo.domain.task_types.definition : TaskTypeDef, UserEntryPointDef;
import cydo.workflow.tools.backend : makeTestWorkflowToolsBackend,
	WorkflowToolsBackend, WorkflowToolsHost;
import std.typecons : Nullable;

private final class DialogSession : AgentDialogSession
{
	void delegate(AgentDialog) request;
	void delegate(string) settle;
	void delegate(string, string) reject;
	string[] answered, expired;
	AgentDialogOutcome[] outcomes;

	@property void onDialogRequested(void delegate(AgentDialog) handler) { request = handler; }
	@property void onDialogSettled(void delegate(string) handler) { settle = handler; }
	@property void onDialogRejected(void delegate(string, string) handler) { reject = handler; }

	void respondDialog(string id, AgentDialogOutcome outcome)
	{
		answered ~= id;
		outcomes ~= outcome;
		settle(id);
	}

	void cancelDialogsForEnd() { assert(0, "Test does not request End"); }

	void expireDialog(string id)
	{
		expired ~= id;
		settle(id);
	}
}

private final class DialogTest
{
	enum tid = 42;
	TaskData task;
	WorkflowToolsBackend backend;
	DialogSession session;
	AgentDialogMessage[] frames;
	bool[] attention;
	Duration promptTimeout;
	bool agentUnavailable;
	string[] diagnostics;
	string questionId;

	this()
	{
		task = TaskData(tid, "local", "/tmp/project");
		WorkflowToolsHost host;
		host.isSingletonTask = (const TaskData*) => false;
		host.getTask = (int id) => id == tid ? &task : null;
		host.sendAgentDialog = (AgentDialogMessage frame) { frames ~= frame; };
		host.persistNeedsAttention = (int id, bool value) {
			assert(id == tid);
			attention ~= value;
		};
		host.touchTask = (int id) {};
		host.persistLastActive = (int id, long value) {};
		host.permissionSettings = (const TaskData*) {
			if (agentUnavailable)
				throw new TaskAgentUnavailable(TaskAgentState.init, "no such agent");
			return PermissionSettings("ask", false, promptTimeout);
		};
		host.appendTaskDiagnostic = (int id, string subject, string body) {
			diagnostics ~= subject ~ ": " ~ body;
		};
		host.sendPermissionPrompt = (int id, const PendingPermission prompt) {};
		host.clearPermissionPrompt = (int id) {};
		host.taskTypesForProject = (string path) => [TaskTypeDef(name: "interactive")];
		host.entryPointsForProject = (string path) => [UserEntryPointDef(name: "interactive", task_type: "interactive")];
		host.sendAskUserQuestionPrompt = (id, questions, toolUseId, draft) { questionId = toolUseId; };
		host.clearAskUserQuestionPrompt = (int id) {};
		task.taskType = "interactive";
		backend = makeTestWorkflowToolsBackend(host);
		session = new DialogSession;
		backend.attachAgentDialogs(tid, session);
	}

	void respond(string id, AgentDialogResult result, string value = null, int taskId = tid)
	{
		backend.handleAgentDialogRequest(WsRequestType.agent_dialog_response,
			toJson(AgentDialogResponseRequest(tid: taskId, dialog_id: id, outcome: result, value: value)));
	}

	void submit(string id, string content, AgentDialogResult result = AgentDialogResult.submitted)
	{
		backend.handleAgentDialogRequest(WsRequestType.agent_dialog_response,
			toJson(AgentDialogResponseRequest(tid: tid, dialog_id: id, outcome: result,
				content: JSONFragment(content))));
	}

	void stopCountdown(string id)
	{
		backend.handleAgentDialogRequest(WsRequestType.agent_dialog_cancel_timeout,
			toJson(AgentDialogCancelTimeoutRequest(tid: tid, dialog_id: id)));
	}

	void askPermission()
	{
		backend.decideToolPermission(tid,
			PermissionPrompt("permission", "Bash", OwnedJSONFragment(`{"command":"echo hello"}`),
				allowForSession: false, denyReason: true),
			PermissionEscalation.policyAsk).ignoreResult();
	}

	void askQuestion()
	{
		backend.handleAskUserQuestion("42",
			[AskQuestion("Timing", "When?", [AskOption("Now"), AskOption("Later")])]).ignoreResult();
	}

	void dismissQuestion()
	{
		WsMessage response;
		response.type = WsRequestType.ask_user_response;
		response.tid = tid;
		response.tool_use_id = questionId;
		response.content = JSONFragment(toJson(`{"error":"Dismissed"}`));
		assert(backend.handleAskUserResponse(response) is null);
	}

	AgentDialogMessage[] replay()
	{
		auto pending = backend.pendingClientPrompts(tid).agentDialog;
		if (pending.isNull)
			return [];
		auto payload = pending.get;
		return [AgentDialogMessage("agent_dialog", tid, payload.tupleof)];
	}
}

@("Extension dialog subscription replays only the FIFO head")
unittest
{
	auto test = new DialogTest;
	test.session.request(AgentDialog("pick", AgentDialogKind.select, "Pick", null, ["a", "b"]));
	test.session.request(AgentDialog("name", AgentDialogKind.input, "Name", placeholder: "Type a name"));

	auto pick = AgentDialogMessage(tid: test.tid, dialog_id: "pick", kind: AgentDialogKind.select,
		title: "Pick", options: ["a", "b"]);
	auto name = AgentDialogMessage(tid: test.tid, dialog_id: "name", kind: AgentDialogKind.input,
		title: "Name", placeholder: "Type a name");
	assert(test.frames == [pick] && test.replay() == [pick]);
	assert(test.task.needsAttention && test.task.hasPendingQuestion && test.attention == [true, true]);

	test.respond("pick", AgentDialogResult.value, "b");
	assert(test.frames == [pick, name] && test.replay() == [name]);
	assert(test.task.needsAttention && test.task.hasPendingQuestion);

	test.respond("name", AgentDialogResult.value, "");
	assert(test.session.answered == ["pick", "name"]);
	assert(test.session.outcomes[0] == AgentDialogOutcome(AgentDialogResult.value, "b"));
	assert(test.session.outcomes[1].value !is null && test.session.outcomes[1].value == "");
	assert(test.frames.length == 3 && test.frames[$ - 1].dialog_id == "");
	assert(test.replay().length == 0);
	assert(!test.task.needsAttention && !test.task.hasPendingQuestion && !test.attention[$ - 1]);
}

@("Extension dialog responses must target the task's current head and match its kind")
unittest
{
	auto test = new DialogTest;
	test.session.request(AgentDialog("pick", AgentDialogKind.select, "Pick", null, ["a", "b"]));
	test.session.request(AgentDialog("confirm", AgentDialogKind.confirm, "Confirm"));

	test.respond("pick", AgentDialogResult.value, "Other");
	test.respond("pick", AgentDialogResult.value);
	test.respond("pick", AgentDialogResult.confirmed);
	test.respond("pick", AgentDialogResult.cancelled, "unexpected");
	test.respond("stale", AgentDialogResult.cancelled);
	test.respond("confirm", AgentDialogResult.declined);
	test.respond("pick", AgentDialogResult.value, "b", test.tid + 1);
	assert(test.session.answered.length == 0 && test.frames.length == 1);
	assert(test.replay() == test.frames && test.task.needsAttention);

	test.respond("pick", AgentDialogResult.cancelled);
	test.respond("pick", AgentDialogResult.cancelled);
	test.respond("confirm", AgentDialogResult.declined, "unexpected");
	assert(test.session.answered == ["pick"] && test.frames.length == 2);
	test.respond("confirm", AgentDialogResult.declined);
	assert(test.session.answered == ["pick", "confirm"]);
	assert(test.session.outcomes == [AgentDialogOutcome(AgentDialogResult.cancelled),
		AgentDialogOutcome(AgentDialogResult.declined)]);
}

@("A dialog ID borrowed from another active task cannot settle either head")
unittest
{
	import cydo.workflow.tools.agent_dialogs : AgentDialogs;

	auto registry = new AgentDialogs((tid, id) => Nullable!int.init);
	auto left = new DialogSession;
	auto right = new DialogSession;
	left.onDialogSettled = (id) { assert(registry.remove(1, id)); };
	right.onDialogSettled = (id) { assert(registry.remove(2, id)); };
	registry.add(1, left, AgentDialog("left", AgentDialogKind.confirm, "Confirm"));
	registry.add(2, right, AgentDialog("right", AgentDialogKind.confirm, "Confirm"));

	registry.respond(AgentDialogResponseRequest(tid: 2, dialog_id: "left", outcome: AgentDialogResult.declined));
	assert(left.answered.length == 0 && right.answered.length == 0);
	assert(registry.head(1).dialog_id == "left" && registry.head(2).dialog_id == "right");

	registry.respond(AgentDialogResponseRequest(tid: 1, dialog_id: "left", outcome: AgentDialogResult.declined));
	registry.respond(AgentDialogResponseRequest(tid: 1, dialog_id: "left", outcome: AgentDialogResult.confirmed));
	assert(left.answered == ["left"] && right.answered.length == 0);
	assert(registry.head(1).dialog_id == "" && registry.head(2).dialog_id == "right");
}

@("An elapsed extension dialog deadline withdraws the prompt")
unittest
{
	auto test = new DialogTest;
	// A past absolute deadline exercises the timer without a wall-clock sleep.
	test.session.request(AgentDialog("timed", AgentDialogKind.select, "Pick",
		options: ["a", "b"], deadlineMs: 1));
	assert(test.frames.length == 1 && test.frames[0].deadline_ms == 1);
	assert(test.replay() == test.frames && test.task.needsAttention);
	socketManager.loop();
	assert(test.session.expired == ["timed"] && test.session.answered.length == 0);
	assert(test.frames.length == 2 && test.frames[1].dialog_id == "");
	assert(test.replay().length == 0 && !test.task.needsAttention && !test.task.hasPendingQuestion);
	assert(test.attention == [true, false]);
}

@("Settling an extension dialog preserves attention for a pending permission prompt")
unittest
{
	auto test = new DialogTest;
	test.session.request(AgentDialog("confirm", AgentDialogKind.confirm, "Confirm"));
	test.backend.decideToolPermission(test.tid,
		PermissionPrompt("permission", "Bash", OwnedJSONFragment(`{"command":"echo hello"}`),
			allowForSession: false, denyReason: true),
		PermissionEscalation.policyAsk).ignoreResult();
	test.respond("confirm", AgentDialogResult.confirmed);
	assert(test.frames.length == 2 && test.frames[$ - 1].dialog_id == "");
	assert(test.task.needsAttention && test.task.hasPendingQuestion && test.attention[$ - 1]);
	assert(test.task.notificationBody == "Permission requested");
	test.backend.withdrawToolPermissionPrompt(test.tid, "permission");
	assert(!test.task.needsAttention && !test.task.hasPendingQuestion && !test.attention[$ - 1]);
}

@("An answer submitted at an elapsed dialog deadline withdraws without reaching Pi")
unittest
{
	auto test = new DialogTest;
	test.session.request(AgentDialog("timed", AgentDialogKind.select, "Pick",
		options: ["a", "b"], deadlineMs: 1));
	test.respond("timed", AgentDialogResult.value, "b");
	assert(test.session.expired == ["timed"] && test.session.answered.length == 0);
	assert(test.frames.length == 2 && test.frames[$ - 1].dialog_id == "");
	assert(!test.task.hasPendingQuestion);
}

@("Turn completion and submission preserve the notification for a pending dialog")
unittest
{
	auto test = new DialogTest;
	test.task.status = TaskStatus.alive;
	test.task.resultText = "Done.";
	test.session.request(AgentDialog("confirm", AgentDialogKind.confirm, "Confirm"));
	test.backend.onTaskTurnCompletedAlive(test.tid);
	assert(!test.task.clearTaskNotification());
	assert(test.task.needsAttention && test.task.hasPendingQuestion);
	assert(test.task.notificationBody == "Waiting for your answer");
	assert(test.task.clearTaskNotification(true));
	assert(!test.task.needsAttention && test.task.hasPendingQuestion);
	assert(test.task.notificationBody == "Waiting for your answer");
}

private AgentDialog formDialog(string id)
{
	return AgentDialog(id, AgentDialogKind.form, server: "fx", canDecline: true,
		fields: [AgentFormField("name", AgentFormFieldType.text, "Name")]);
}

private AgentDialog urlDialog(string id)
{
	return AgentDialog(id, AgentDialogKind.url, server: "fx", canDecline: true,
		url: "https://example.com");
}

@("A form's frame carries the server, fields and decline choice")
unittest
{
	auto test = new DialogTest;
	test.session.request(formDialog("form"));
	assert(test.frames == test.replay() && test.frames.length == 1);
	auto frame = test.frames[0];
	assert(frame.kind == AgentDialogKind.form && frame.server == "fx" && frame.can_decline);
	assert(frame.fields == formDialog("form").fields && frame.deadline_ms == 0);
}

@("A form's frame and snapshot carry the current sequence of its source event")
unittest
{
	static Data sourceEvent()
	{
		return Data(cast(void[]) `{"event":{"type":"agent/dialog_source","dialog_id":"form","open":true}}`.dup);
	}

	auto test = new DialogTest;
	test.promptTimeout = 60.seconds;
	test.task.history.reset(Watermark.none());
	test.task.history.appendLive(sourceEvent(), "request");
	test.session.request(formDialog("form"));
	assert(test.frames[0].source_seq.get == 0 && test.replay()[0].source_seq.get == 0);

	// A load puts the buffered live events behind the persisted ones.
	test.task.history.reset(Watermark.atBytes(1));
	test.task.history.appendLive(sourceEvent(), "request");
	test.task.history.load((_) {
		LoadedHistory loaded;
		loaded.history ~= Data("persisted");
		loaded.rawSource ~= "persisted raw";
		loaded.sourceLine ~= 1;
		return loaded;
	});
	assert(test.replay()[0].source_seq.get == 1);
	test.stopCountdown("form");
	assert(test.frames[1].source_seq.get == 1);
}

@("A dialog without a source event has no source sequence")
unittest
{
	auto test = new DialogTest;
	test.task.history.reset(Watermark.none());
	test.session.request(AgentDialog("confirm", AgentDialogKind.confirm, "Confirm"));
	assert(test.frames[0].source_seq.isNull && test.replay()[0].source_seq.isNull);
}

@("A form's countdown starts when it becomes the head of the queue")
unittest
{
	auto test = new DialogTest;
	test.promptTimeout = 60.seconds;
	auto before = agentDialogNowMs();
	test.session.request(formDialog("first"));
	test.session.request(urlDialog("second"));
	assert(test.frames.length == 1);
	assert(test.frames[0].deadline_ms >= before + 60_000
		&& test.frames[0].deadline_ms <= agentDialogNowMs() + 60_000);

	// The queued dialog's countdown has not started yet.
	Thread.sleep(20.msecs);
	auto shown = agentDialogNowMs();
	test.respond("first", AgentDialogResult.declined);
	assert(test.frames.length == 2 && test.frames[1].dialog_id == "second");
	assert(test.frames[1].deadline_ms >= shown + 60_000);
	test.stopCountdown("second");
}

@("A form hidden behind a permission prompt counts down only once shown")
unittest
{
	auto test = new DialogTest;
	test.askPermission();
	test.promptTimeout = 60.seconds;
	test.session.request(formDialog("form"));
	assert(test.frames.length == 1 && test.frames[0].deadline_ms == 0);
	assert(test.replay()[0].deadline_ms == 0);

	auto shown = agentDialogNowMs();
	test.backend.withdrawToolPermissionPrompt(test.tid, "permission");
	assert(test.frames.length == 2 && test.frames[1].dialog_id == "form");
	assert(test.frames[1].deadline_ms >= shown + 60_000);
	test.stopCountdown("form");
}

@("A permission prompt arriving after the countdown started keeps its deadline")
unittest
{
	auto test = new DialogTest;
	test.promptTimeout = 60.seconds;
	test.session.request(formDialog("form"));
	const deadline = test.frames[0].deadline_ms;
	assert(deadline != 0);

	Thread.sleep(20.msecs);
	test.askPermission();
	assert(test.replay()[0].deadline_ms == deadline);
	test.backend.withdrawToolPermissionPrompt(test.tid, "permission");
	assert(test.replay()[0].deadline_ms == deadline);
	test.stopCountdown("form");
}

@("A form's countdown waits for a pending question to be answered")
unittest
{
	auto test = new DialogTest;
	test.askQuestion();
	test.promptTimeout = 60.seconds;
	test.session.request(formDialog("form"));
	assert(test.replay()[0].deadline_ms == 0);

	const shown = agentDialogNowMs();
	test.dismissQuestion();
	assert(test.replay()[0].deadline_ms >= shown + 60_000);
	test.stopCountdown("form");
}

@("An unanswered form expires after prompt_timeout")
unittest
{
	auto test = new DialogTest;
	test.promptTimeout = 1.msecs;
	test.session.request(formDialog("form"));
	socketManager.loop();
	assert(test.session.expired == ["form"] && test.session.answered.length == 0);
	assert(test.frames.length == 2 && test.frames[1].dialog_id == "");
	assert(!test.task.hasPendingQuestion);
}

@("Stopping a form's countdown removes its deadline for good")
unittest
{
	auto test = new DialogTest;
	test.promptTimeout = 1.msecs;
	test.session.request(formDialog("form"));
	test.stopCountdown("stale");
	assert(test.frames.length == 1 && test.frames[0].deadline_ms != 0);
	test.stopCountdown("form");
	assert(test.frames.length == 2 && test.frames[1].deadline_ms == 0);
	// The client tells this frame from a refusal by the fields it changes.
	auto stopped = test.frames[0];
	stopped.deadline_ms = 0;
	assert(test.frames[1] == stopped);
	socketManager.loop();
	assert(test.session.expired.length == 0 && test.replay() == [test.frames[1]]);
	test.stopCountdown("form");
	assert(test.frames.length == 2);
}

@("A browser cannot stop the deadline an agent set on its own dialog")
unittest
{
	auto test = new DialogTest;
	test.session.request(AgentDialog("timed", AgentDialogKind.confirm, "Confirm",
		deadlineMs: agentDialogNowMs() + 50));
	test.stopCountdown("timed");
	assert(test.frames.length == 1);
	socketManager.loop();
	assert(test.session.expired == ["timed"]);
}

@("A form is cancelled with a diagnostic when its timeout cannot be resolved")
unittest
{
	auto test = new DialogTest;
	test.agentUnavailable = true;
	// The stub session settles the dialog it was never asked to queue.
	test.session.onDialogSettled = (string id) {};
	test.session.request(formDialog("form"));
	assert(test.session.answered == ["form"]);
	assert(test.session.outcomes == [AgentDialogOutcome(AgentDialogResult.cancelled)]);
	assert(test.diagnostics == ["MCP request cancelled: no such agent"]);
	assert(test.frames.length == 0 && test.replay().length == 0);
}

@("Dismissing attention covers queued dialogs, and a later one notifies again")
unittest
{
	auto test = new DialogTest;
	test.session.request(formDialog("first"));
	test.session.request(formDialog("second"));
	test.backend.dismissClientPromptAttention(test.tid, &test.task);
	assert(!test.task.needsAttention && test.task.hasPendingQuestion);
	test.respond("first", AgentDialogResult.cancelled);
	assert(!test.task.needsAttention && test.task.hasPendingQuestion);
	test.session.request(formDialog("third"));
	assert(test.task.needsAttention);
}

@("A refused answer re-sends the head with the agent's message")
unittest
{
	auto test = new DialogTest;
	test.session.request(formDialog("first"));
	test.session.request(formDialog("second"));
	test.session.reject("stale", "no");
	test.session.reject("second", "not yet shown");
	assert(test.frames.length == 1);
	test.session.reject("first", "name is taken");
	assert(test.frames.length == 2 && test.frames[1].dialog_id == "first");
	auto refused = test.frames[0];
	refused.error = "name is taken";
	assert(test.frames[1] == refused);
	assert(test.replay() == [test.frames[1]]);
}

@("A submitted form passes its content to the agent")
unittest
{
	auto test = new DialogTest;
	test.session.request(formDialog("form"));
	enum content = `{"s":"x","n":1.5,"b":false,"l":["a"]}`;
	test.submit("form", content);
	assert(test.session.answered == ["form"]);
	assert(test.session.outcomes[0].result == AgentDialogResult.submitted);
	assert(test.session.outcomes[0].content.json == content);
}

@("Answers that do not fit a form or url dialog are ignored")
unittest
{
	auto test = new DialogTest;
	test.session.request(formDialog("form"));
	foreach (content; [`null`, `[]`, `"x"`, `{"a":null}`, `{"a":{}}`, `{"a":[1]}`, `{"a":[["b"]]}`])
		test.submit("form", content);
	test.respond("form", AgentDialogResult.submitted);
	test.respond("form", AgentDialogResult.confirmed);
	test.respond("form", AgentDialogResult.value, "x");
	test.submit("form", `{}`, AgentDialogResult.declined);
	test.submit("form", `{}`, AgentDialogResult.cancelled);
	assert(test.session.answered.length == 0 && test.frames.length == 1);
	test.submit("form", `{}`);
	assert(test.session.answered == ["form"]);

	test.session.request(urlDialog("url"));
	test.submit("url", `{}`);
	test.respond("url", AgentDialogResult.confirmed, "x");
	assert(test.session.answered == ["form"]);
	test.respond("url", AgentDialogResult.confirmed);
	assert(test.session.answered == ["form", "url"]);
}

@("Decline is ignored where the dialog does not offer it")
unittest
{
	auto test = new DialogTest;
	auto dialog = formDialog("form");
	dialog.canDecline = false;
	test.session.request(dialog);
	test.respond("form", AgentDialogResult.declined);
	assert(test.session.answered.length == 0);
}

@("A draft replaces only the head's, and is replayed and removed with its dialog")
unittest
{
	auto test = new DialogTest;
	test.session.request(formDialog("first"));
	test.session.request(formDialog("second"));
	assert(test.frames[0].draft.json is null);

	const first = JSONFragment(`{"name":"a"}`);
	assert(test.backend.replaceAgentDialogDraft(test.tid, "second", first).isNull);
	assert(test.backend.replaceAgentDialogDraft(test.tid, "stale", first).isNull);
	assert(test.backend.replaceAgentDialogDraft(test.tid + 1, "first", first).isNull);
	assert(test.replay()[0].draft.json is null);

	assert(test.backend.replaceAgentDialogDraft(test.tid, "first", first).get.json == `{}`);
	assert(test.replay()[0].draft.json == first.json);
	assert(test.backend.replaceAgentDialogDraft(test.tid, "first", JSONFragment(`{"name":"ab"}`))
		.get.json == first.json);
	assert(test.replay()[0].draft.json == `{"name":"ab"}`);
	// Without a countdown to stop, a write re-sends nothing.
	assert(test.frames.length == 1);

	test.respond("first", AgentDialogResult.cancelled);
	assert(test.frames[$ - 1].dialog_id == "second" && test.frames[$ - 1].draft.json is null);
	assert(test.backend.replaceAgentDialogDraft(test.tid, "first", first).isNull);
	test.respond("second", AgentDialogResult.cancelled);
	assert(test.backend.replaceAgentDialogDraft(test.tid, "second", first).isNull);
}

@("Writing a form's draft stops its countdown and re-sends it")
unittest
{
	auto test = new DialogTest;
	test.promptTimeout = 1.msecs;
	test.session.request(formDialog("form"));
	assert(test.frames[0].deadline_ms != 0);

	assert(test.backend.replaceAgentDialogDraft(test.tid, "stale", JSONFragment(`{}`)).isNull);
	assert(test.frames.length == 1);
	test.backend.replaceAgentDialogDraft(test.tid, "form", JSONFragment(`{"name":"a"}`));
	assert(test.frames.length == 2 && test.frames[1].deadline_ms == 0);
	assert(test.frames[1].draft.json == `{"name":"a"}`);
	socketManager.loop();
	assert(test.session.expired.length == 0 && test.replay() == [test.frames[1]]);
}
