module cydo.workflow.tools.agent_dialogs_test;

version (unittest):

import ae.net.asockets : socketManager;
import cydo.agent.session : AgentDialog, AgentDialogOutcome, ExtensionDialogSession;
import core.time : Duration;
import cydo.domain.policy.permissions : PermissionEscalation, PermissionPrompt, PermissionSettings;
import cydo.domain.tasks.model : PendingPermission, TaskData;
import cydo.foundation.json : JSONFragment, jsonParse, toJson;
import cydo.protocol : TaskStatus, AgentDialogKind, AgentDialogMessage, AgentDialogResponseRequest,
	AgentDialogResult;
import cydo.workflow.tasks.derived_text : DerivedTextJobsHost, makeTestDerivedTextJobs;
import cydo.workflow.tools.backend : makeTestWorkflowToolsBackend,
	WorkflowToolsBackend, WorkflowToolsHost;

private final class DialogSession : ExtensionDialogSession
{
	void delegate(AgentDialog) request;
	void delegate(string) settle;
	string[] answered, expired;
	AgentDialogOutcome[] outcomes;

	@property void onDialogRequested(void delegate(AgentDialog) handler) { request = handler; }
	@property void onDialogSettled(void delegate(string) handler) { settle = handler; }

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

	this()
	{
		task = TaskData(tid, "local", "/tmp/project");
		WorkflowToolsHost host;
		host.isSingletonTask = (const TaskData*) => false;
		host.getTask = (int id) => id == tid ? &task : null;
		auto jobs = makeTestDerivedTextJobs(DerivedTextJobsHost(
			getTask: host.getTask, devMode: () => true, suggestionsEnabled: () => false));
		host.derivedTextJobs = () => jobs;
		host.sendAgentDialog = (AgentDialogMessage frame) { frames ~= frame; };
		host.persistNeedsAttention = (int id, bool value) {
			assert(id == tid);
			attention ~= value;
		};
		host.touchTask = (int id) {};
		host.persistLastActive = (int id, long value) {};
		host.broadcastTaskUpdate = (int id) {};
		host.permissionSettings = (const TaskData*) => PermissionSettings("ask", false, Duration.zero);
		host.sendPermissionPrompt = (int id, const PendingPermission prompt) {};
		host.clearPermissionPrompt = (int id) {};
		backend = makeTestWorkflowToolsBackend(host);
		session = new DialogSession;
		backend.attachExtensionDialogs(tid, session);
	}

	void respond(string id, AgentDialogResult result, string value = null, int taskId = tid)
	{
		backend.handleAgentDialogResponse(toJson(AgentDialogResponseRequest(
			tid: taskId, dialog_id: id, outcome: result, value: value)));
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
	assert(test.task.needsAttention && test.task.hasPendingQuestion && test.attention == [true]);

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

	auto registry = new AgentDialogs;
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
		PermissionPrompt("permission", "Bash", JSONFragment(`{"command":"echo hello"}`),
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
