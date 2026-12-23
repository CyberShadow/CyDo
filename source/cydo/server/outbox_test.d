module cydo.server.outbox_test;

version (unittest):

import cydo.agent.session : AgentSubmissionReceipt, InputState, ReturnCause, SessionSubmissionCancelled, TaskWakeFailed;

import ae.net.asockets : DisconnectType, onNextTick, socketManager;
import std.algorithm : filter, find, map;
import std.array : array;
import std.typecons : nullable;
import std.json : JSONType, parseJSON;

import cydo.foundation.client : Client;
import cydo.foundation.json : JSONFragment, jsonParse;

import cydo.agent.contract : Agent;
import cydo.domain.storage.persistence : Durability, Persistence;
import cydo.domain.tasks.model : PendingSubmission, ProcessState, TaskData, TaskProcessQueue;
import cydo.domain.tasks.yield_gate : diskCleanupGate, outputsGate, worktreeBranchGate;
import cydo.foundation.json : toJson;
import cydo.foundation.testing : TestDir, drainNextTicks;
import cydo.protocol : DraftImage, DraftUpdatedMessage, ErrorMessage, KillScope, OutboxEntry, OutboxItemState,
	TranslatedEvent, UserMessageConsumedEvent, WsMessage, WsRequestType;
import cydo.runtime.launch.types : NativeHistoryProfile;
import cydo.server.app_test_support : GatedSubmissionFixture, GatedSubmissionSession, TestCodexPromptAgent,
	TestPublicationProbe, testOutboxReturns,
	testWaitEndedUserMessage;
import cydo.workflow.sessions.task_runner : TaskSessionRunner;
import cydo.workflow.tools.backend : makeTestWorkflowToolsBackend, WorkflowToolsHost;
import cydo.server.draft_images : DraftImageService;
import cydo.server.drafts : DraftSync, DraftSyncHost;
import cydo.server.outbox : Outbox, OutboxHost;

private enum firstId = "a96b559e-c03b-42aa-9097-b092e80e1959";
private enum secondId = "0e8b8b8e-741c-4534-a7c9-219a17c9ccdc";
private enum thirdId = "16d67fec-e618-4424-86da-09b5f234fd59";
private enum photo = DraftImage("5d53ddb1-5d4c-4597-8001-04664710dbcf", "photo.png", "image/png");
private enum otherPhoto = DraftImage("c3725af6-551d-424a-a4b3-e5560c1ea95c", "other.png", "image/png");

private final class Fixture
{
	Persistence store;
	Persistence reader;
	TaskData task;
	Outbox outbox;
	DraftUpdatedMessage[] updates;
	string lastPayload;
	string[] diagnostics;
	string diagnosticRaw;
	TranslatedEvent[] events;

	this(string path)
	{
		store = Persistence(path, Durability.fast);
		reader = Persistence(path, Durability.fast);
		task = TaskData(store.createTask(), "", "");
		outbox = new Outbox(OutboxHost(
			persistence: &store,
			broadcast: &recordUpdate,
			diagnostic: (int tid, string subject, string reason, bool publish, string raw) {
				assert(publish);
				assert(tid == task.tid);
				assert(subject == "Message returned to the composer");
				diagnostics ~= reason;
				diagnosticRaw = raw;
			},
			lookup: (int tid) => &task,
			nextTick: (void delegate()) {},
			publishTask: (int tid) { assert(tid == task.tid); },
			shuttingDown: () => false,
			appendTaskEvent: (int tid, TranslatedEvent event) {
				assert(tid == task.tid);
				events ~= event;
			},
		));

	}

	void addImage(DraftImage image)
	{
		store.addDraftImage(task.tid, image.id, image.name, image.media_type, [1]);
		task.draftImages = task.draftImages ~ image;
	}

	WsMessage request(string id, string text, string composer = "", string[] images = null)
	{
		return WsMessage(type: WsRequestType.seal_draft, tid: task.tid, correlation_id: "seal-request",
			base_rev: nullable(task.draftRev), item_id: id, text: text,
			image_ids: images, composer: composer);
	}

	void checkStoredState()
	{
		auto rows = reader.loadTasks().find!(row => row.tid == task.tid);
		assert(rows.length);
		assert(rows[0].draft == task.draft && rows[0].draftRev == task.draftRev);
		assert(reader.loadOutbox().get(task.tid, null) == task.outbox);
		assert(reader.loadComposerImages(task.tid) == task.draftImages);
	}

	private void recordUpdate(string payload)
	{
		// A separate connection sees the previous state until the write commits.
		checkStoredState();
		lastPayload = payload;
		auto update = jsonParse!DraftUpdatedMessage(payload);
		assert(update.tid == task.tid && update.rev == task.draftRev && update.text == task.draft);
		assert(update.outbox.get == task.outboxEntries());
		assert(update.draft_images.get.images == task.draftImages);
		assert(update.draft_images.get.seq == reader.draftImageSequence());
		updates ~= update;
	}
}

@("Sealing moves only selected images and broadcasts the committed composer and outbox")
unittest
{
	auto scratch = TestDir("outbox-seal");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	fixture.addImage(photo);
	fixture.addImage(otherPhoto);
	auto request = fixture.request(firstId, "  to send\r\n", "still editing", [photo.id]);

	assert(fixture.outbox.seal(fixture.task, request) is null);
	assert(fixture.updates.length == 1);
	auto update = fixture.updates[0];
	assert(update.op.json == `"seal"` && update.correlation_id == "seal-request");
	assert(update.rev == 1 && update.text == "still editing");
	assert(update.outbox.get == [OutboxEntry(firstId, request.text, [photo], OutboxItemState.queued)]);
	assert(update.draft_images.get.images == [otherPhoto]);
}

@("Seal refusals preserve the draft revision, text, images and queued items")
unittest
{
	auto scratch = TestDir("outbox-refuse");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	fixture.addImage(photo);
	fixture.addImage(otherPhoto);
	auto stale = fixture.request(secondId, "second", "overwrite", [otherPhoto.id]);
	assert(fixture.outbox.seal(fixture.task,
		fixture.request(firstId, "first", "editing", [photo.id])) is null);

	assert(fixture.outbox.seal(fixture.task, stale) == "draft_conflict");
	assert(fixture.outbox.seal(fixture.task,
		fixture.request(secondId, "second", "overwrite", [photo.id])) == "draft_conflict");
	assert(fixture.outbox.seal(fixture.task,
		fixture.request(secondId, "", "overwrite")) == "validation");

	auto otherTask = TaskData(fixture.store.createTask(), "", "");
	auto duplicate = WsMessage(tid: otherTask.tid, item_id: firstId, text: "duplicate",
		base_rev: nullable(otherTask.draftRev));
	assert(fixture.outbox.seal(otherTask, duplicate) == "draft_conflict");
	assert(!fixture.reader.loadOutbox().get(otherTask.tid, null).length);

	assert(fixture.updates.length == 1);
	assert(fixture.task.draftRev == 1 && fixture.task.draft == "editing");
	assert(fixture.task.draftImages == [otherPhoto]);
	assert(fixture.task.outboxEntries() == [OutboxEntry(firstId, "first", [photo], OutboxItemState.queued)]);
	fixture.checkStoredState();
}

@("Removing composer images leaves sealed images intact")
unittest
{
	auto scratch = TestDir("outbox-remove-images");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	fixture.addImage(photo);
	fixture.addImage(otherPhoto);
	assert(fixture.outbox.seal(fixture.task,
		fixture.request(firstId, "first", "", [photo.id])) is null);

	auto images = new DraftImageService(&fixture.store, null, null, (string) {});
	images.remove(fixture.task, [photo.id, otherPhoto.id]);
	assert(fixture.reader.loadComposerImages(fixture.task.tid).length == 0);
	assert(fixture.reader.loadDraftImage(fixture.task.tid, photo.id).get.data == [1]);
	assert(fixture.reader.loadDraftImage(fixture.task.tid, otherPhoto.id).isNull);
	fixture.checkStoredState();
}

@("Recall prepends the selected item's text and returns its images exactly once")
unittest
{
	auto scratch = TestDir("outbox-recall");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	fixture.addImage(photo);
	assert(fixture.outbox.seal(fixture.task, fixture.request(firstId, "keep queued")) is null);
	assert(fixture.outbox.seal(fixture.task,
		fixture.request(secondId, "first\r\nline", "editing\r\nmore", [photo.id])) is null);

	auto request = WsMessage(tid: fixture.task.tid, item_id: secondId, correlation_id: "recall-request");
	assert(fixture.outbox.recall(fixture.task, request) is null);
	assert(fixture.updates.length == 3);
	auto update = fixture.updates[$ - 1];
	assert(update.op.json == `"recall"` && update.correlation_id == "recall-request");
	assert(update.rev == 3 && update.prefix == "first\nline");
	assert(update.text == "first\nline\n\nediting\nmore");
	assert(update.outbox.get == [OutboxEntry(firstId, "keep queued", [], OutboxItemState.queued)]);
	assert(update.draft_images.get.images == [photo]);

	assert(fixture.outbox.recall(fixture.task, request) == "already_returned");
	assert(fixture.updates.length == 3 && fixture.task.draftRev == 3);
	fixture.checkStoredState();
}

@("Recall restores whitespace-only text to the composer and publishes the exact prefix")
unittest
{
	foreach (composer; ["", "tail"])
	{
		auto scratch = TestDir("outbox-recall-whitespace");
		auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
		enum prefix = " \n ";
		assert(fixture.outbox.seal(fixture.task, fixture.request(firstId, prefix, composer)) is null);
		assert(fixture.reader.loadOutbox()[fixture.task.tid][0].text == prefix);

		assert(fixture.outbox.recall(fixture.task, WsMessage(item_id: firstId)) is null);
		assert(fixture.updates.length == 2);
		auto update = fixture.updates[1];
		assert(update.op.json == `"recall"` && update.prefix == prefix);
		assert(update.text == prefix ~ composer);
		assert(update.outbox.get.length == 0);
	}
}

@("Returning the outbox prepends FIFO text and restores images in one revision")
unittest
{
	auto scratch = TestDir("outbox-return");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	fixture.addImage(photo);
	fixture.addImage(otherPhoto);
	// The IDs sort in the opposite order to the seals.
	assert(fixture.outbox.seal(fixture.task,
		fixture.request(firstId, " a\r\n ", "", [otherPhoto.id])) is null);
	assert(fixture.outbox.seal(fixture.task, fixture.request(secondId, " b ", "  c")) is null);
	assert(fixture.outbox.seal(fixture.task,
		fixture.request("52d48903-5bad-458b-8d03-657a60d6c6d9", " ", "  c", [photo.id])) is null);

	fixture.outbox.owe(fixture.task, ReturnCause(ReturnCause.Kind.refused, "agent stopped"));
	assert(fixture.updates.length == 4);
	auto update = fixture.updates[$ - 1];
	assert(update.op.json == `"return"` && update.reason == "agent stopped");
	assert(update.rev == 4 && update.prefix == "a\n\nb" && update.text == "a\n\nb\n\nc");
	assert(update.outbox.get.length == 0 && update.draft_images.get.images == [photo, otherPhoto]);
	assert(fixture.diagnostics == ["agent stopped"] && fixture.diagnosticRaw is null);
}

@("Returning the outbox restores a whitespace-only queued item")
unittest
{
	auto scratch = TestDir("outbox-return-whitespace");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	enum blank = " \n ";
	assert(fixture.outbox.seal(fixture.task, fixture.request(firstId, blank, "draft")) is null);
	fixture.outbox.owe(fixture.task, ReturnCause(ReturnCause.Kind.refused, "agent stopped"));
	assert(fixture.task.draft == blank ~ "draft");
	assert(fixture.updates[$ - 1].prefix == blank);
	assert(fixture.task.outbox.length == 0);
}

@("Returning an unadmitted submission cancels its pending row with the completion source")
unittest
{
	auto scratch = TestDir("outbox-unadmitted");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	auto task = &fixture.task;
	auto generation = task.history.generation;
	task.drainedOutboxIds[firstId] = true;
	task.reserveNativeSubmission("refused", true, generation, firstId);
	task.publishNativeSubmissionReceipt("refused", generation);
	task.pendingSubmissions ~= PendingSubmission(" \r\n ", "refused");
	task.reserveNativeSubmission("echoed", true, generation, secondId);
	task.publishNativeSubmissionReceipt("echoed", generation);
	task.pendingSubmissions ~= PendingSubmission("admitted", "echoed");
	task.observeNativeStdout("echoed", generation);

	fixture.outbox.returnUnadmitted(task.tid, "echoed", "echoed completion");
	fixture.outbox.returnUnadmitted(task.tid, "unknown", "unknown completion");
	assert(fixture.events.length == 0 && fixture.updates.length == 0);
	enum raw = `{"type":"command_lifecycle","state":"completed","command_uuid":"refused"}`;
	fixture.outbox.returnUnadmitted(task.tid, "refused", raw);
	assert(fixture.outbox.recall(*task, WsMessage(item_id: firstId)) == "already_returned");
	assert(fixture.events.length == 1 && fixture.events[0].raw == raw);
	assert(fixture.diagnosticRaw == raw);
	auto event = jsonParse!UserMessageConsumedEvent(fixture.events[0].translated);
	assert(event.uuid == "refused" && event.consumed_as == "cancelled" && event.correlation_id == firstId);
	assert(fixture.updates.length == 1 && fixture.updates[0].op.json == `"return"`);
	assert(fixture.updates[0].prefix == " \n " && task.draft == " \n ");
	assert(fixture.diagnostics == ["Claude Code finished the command without adding the message to the conversation"]);
	assert(task.pendingSubmissions[].length == 1 && task.pendingSubmissions[0].nativeUuid == "echoed");
}

@("Accepted descriptions strip padding and skip whitespace-only submissions")
unittest
{
	auto scratch = TestDir("outbox-description");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	auto task = &fixture.task;
	task.firstSubmissionAccepted = true;
	fixture.outbox.recordAcceptedDescription(task, " \n ");
	assert(task.description == "" && fixture.reader.loadTasks()[0].description == "");
	fixture.outbox.recordAcceptedDescription(task, "  prompt  \n");
	assert(task.description == "prompt" && fixture.reader.loadTasks()[0].description == "prompt");
}

@("A launch refusal keeps its return reason unless the failure was reported")
unittest
{
	import cydo.agent.session : ReportedStartFailure;

	foreach (reported; [false, true])
	{
		auto scratch = TestDir("outbox-launch-refusal");
		auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
		assert(fixture.outbox.seal(fixture.task, fixture.request(firstId, "queued", "")) is null);
		auto failure = new Exception(reported ? "Launcher refused" : "Shutting down");
		fixture.outbox.launchFailed(fixture.task.tid, reported ? new ReportedStartFailure(failure) : failure);

		auto update = fixture.updates[$ - 1];
		assert(update.op.json == `"return"` && update.reason == (reported ? null : failure.msg));
		assert(fixture.diagnostics == [reported ? null : failure.msg]);
	}
}

@("Returning image-only items sends an empty JSON string prefix")
unittest
{
	auto scratch = TestDir("outbox-image-only-return");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	fixture.addImage(photo);
	assert(fixture.outbox.seal(fixture.task, fixture.request(firstId, "", "composer", [photo.id])) is null);

	fixture.outbox.owe(fixture.task, ReturnCause(ReturnCause.Kind.refused, "agent stopped"));
	auto prefix = parseJSON(fixture.lastPayload)["prefix"];
	assert(prefix.type == JSONType.string && prefix.str.length == 0);
	assert(fixture.task.draft == "composer" && fixture.task.draftImages == [photo]);
}

@("DraftSync refuses a write based on a revision superseded by a seal")
unittest
{
	auto scratch = TestDir("outbox-stale-draft");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	auto base = fixture.task.draftRev;
	assert(fixture.outbox.seal(fixture.task, fixture.request(firstId, "queued", "keep")) is null);

	string[] errors;
	auto sync = new DraftSync(DraftSyncHost(
		lookupTask: (int tid) => &fixture.task,
		persistDraft: (int tid, string draft) { fixture.store.writeDraft(tid, draft); },
		broadcast: (string) { assert(false, "stale writes must not broadcast"); },
		finishTaskWrite: (Client, WsMessage request, string error) {
			assert(request.correlation_id == "stale");
			errors ~= error;
		},
	));
	sync.setDraft(null, WsMessage(type: WsRequestType.set_draft, tid: fixture.task.tid,
		correlation_id: "stale", base_rev: nullable(base), content: JSONFragment(`"overwrite"`)));
	assert(errors == ["draft_conflict"]);
	assert(fixture.task.draftRev == base + 1 && fixture.task.draft == "keep");
	fixture.checkStoredState();
}

@("Deleting a task removes its sealed items and images and releases the item ID")
unittest
{
	auto scratch = TestDir("outbox-delete");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	fixture.addImage(photo);
	assert(fixture.outbox.seal(fixture.task,
		fixture.request(firstId, "first", "", [photo.id])) is null);
	auto tid = fixture.task.tid;

	assert(!fixture.store.deleteTask(tid).isNull);
	assert(!fixture.reader.loadOutbox().get(tid, null).length);
	assert(fixture.reader.loadDraftImage(tid, photo.id).isNull);

	import core.lifetime : move;
	auto replacement = TaskData(fixture.store.createTask(), "", "");
	move(replacement, fixture.task);
	assert(fixture.outbox.seal(fixture.task, fixture.request(firstId, "reused")) is null);
}

@("Outbox waits for readiness, writes only the head, and returns a rejected write before queued items")
unittest { checkDrainReceipts(false, false); }

@("A delayed End return excludes a seal for the replacement session")
unittest { checkDrainReceipts(true, false); }

@("Overlapping session ends keep their causes and restore the composer in seal order")
unittest { checkDrainReceipts(true, false, true); }

@("Three seals made during startup drain in order as each receipt and readiness turn settle")
unittest { checkDrainReceipts(false, true); }

private void checkDrainReceipts(bool ending, bool succeeds, bool overlap = false)
{
	import ae.net.asockets : DisconnectType;
	import cydo.agent.session : AgentSubmissionReceipt, InputState;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskStatus;
	import cydo.server.app_test_support : GatedSubmissionRunner, GatedSubmissionSession;

	class Session : GatedSubmissionSession
	{
		InputState state = InputState.starting;
		override @property InputState inputState() { return state; }
	}

	auto scratch = TestDir("outbox-drain");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.firstSubmissionAccepted = false;
	task.description = "";
	task.status = TaskStatus.pending;
	auto session = new Session;
	auto runner = new GatedSubmissionRunner(app, session);
	app.taskSessionRunner = runner;

	void seal(string id, string text)
	{
		import cydo.foundation.json : toJson;
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: id, text: text,
			base_rev: nullable(task.draftRev))));
	}

	enum recalledId = "88988661-37ab-4894-8a3c-e0b3591a4196";
	seal(firstId, "first");
	seal(secondId, "second");
	seal(recalledId, "recalled");
	drainNextTicks();
	assert(session.sendCalls == 0 && task.outbox.length == 3);
	assert(task.status == TaskStatus.pending);
	if (!succeeds)
		assert(app.outbox.recall(*task, WsMessage(item_id: recalledId)) is null);
	session.state = InputState.busy;
	app.outbox.lifecycleChanged(tid);
	drainNextTicks();
	assert(session.sendCalls == 0);

	session.state = InputState.ready;
	app.outbox.lifecycleChanged(tid);
	drainNextTicks();
	assert(session.correlations == [firstId]);
	assert(task.sending.get.id == firstId && task.outbox.length == (succeeds ? 2 : 1));
	assert(app.outbox.recall(*task, WsMessage(item_id: firstId)) == "already_sent");
	auto row = app.persistence.loadTasks()[0];
	assert(row.status == "pending" && !row.firstSubmissionAccepted && row.description == "");
	if (succeeds)
	{
		auto order = [firstId, secondId, recalledId];
		foreach (index, id; order)
		{
			assert(session.correlations == order[0 .. index + 1]);
			assert(task.sending.get.id == id);
			session.state = InputState.busy;
			session.accept(index, AgentSubmissionReceipt.localEnqueued);
			drainNextTicks();
			assert(task.sending.isNull && session.sendCalls == index + 1);
			session.state = InputState.ready;
			app.outbox.lifecycleChanged(tid);
			drainNextTicks();
		}
		row = app.persistence.loadTasks()[0];
		assert(row.status == "active" && row.firstSubmissionAccepted && row.description == "first");
		assert(task.outbox.length == 0 && app.persistence.loadOutbox().length == 0);
		assert(task.draft.length == 0 && task.draftRev == 3);
		assert(fixture.submissionMessages.length == 3);
		return;
	}
	typeof(session) replacement;
	enum afterEndId = "19982a2a-0b1c-4a95-9973-9eb3c52f0fab";
	if (ending)
	{
		app.outbox.stopRequested(tid);
		task.ending = true;
		app.outbox.lifecycleChanged(tid);
		assert(task.outbox.length == 1 && task.draft == "recalled");
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: afterEndId, text: "after End",
			composer: task.draft, base_rev: nullable(task.draftRev))));
		drainNextTicks();
		assert(task.outbox.length == 2 && session.sendCalls == 1);
		runner.binding.session = null;
		app.outbox.sessionEnded(tid, session, ReturnCause(ReturnCause.Kind.agentStopped));
		task.ending = false;
		replacement = new typeof(session);
		replacement.state = InputState.ready;
		runner.binding.session = replacement;
		app.outbox.lifecycleChanged(tid);
		if (overlap)
		{
			runner.binding.session = null;
			app.outbox.sessionEnded(tid, replacement, ReturnCause(ReturnCause.Kind.agentStopped));
			assert(testOutboxReturns(fixture.socket.sent).length == 0);
		}
	}
	session.reject(0, "write rejected");
	drainNextTicks();
	if (overlap)
	{
		import cydo.protocol : TaskDiagnosticEvent;

		auto returns = testOutboxReturns(fixture.socket.sent);
		assert(returns.length == 2);
		assert(returns[0].reason == "The agent stopped" && returns[0].prefix == "after End");
		assert(returns[1].reason == "The task was stopped before the message was sent"
			&& returns[1].prefix == "first\n\nsecond");
		assert(task.draft == "first\n\nsecond\n\nafter End\n\nrecalled");
		assert(task.sending.isNull && task.outbox.length == 0 && app.persistence.loadOutbox().length == 0);
		foreach (id; [firstId, secondId, afterEndId])
			assert(app.outbox.recall(*task, WsMessage(item_id: id)) == "already_returned");
		string[] cards;
		foreach (index; 0 .. task.history.length)
		{
			auto event = jsonParse!TestPublicationProbe(cast(string) task.history[index].toGC()).event.json;
			if (jsonParse!TestPublicationProbe(event).type == TaskDiagnosticEvent.init.type)
			{
				auto diagnostic = jsonParse!TaskDiagnosticEvent(event);
				if (diagnostic.subject == "Message returned to the composer")
					cards ~= diagnostic.body;
			}
		}
		assert(cards == [returns[0].reason, returns[1].reason]);
		assert(replacement.sendCalls == 0 && runner.sessionForTask(tid) is null);
		return;
	}
	if (ending)
	{
		assert(replacement.correlations == [afterEndId]);
		assert(task.sending.get.id == afterEndId && app.persistence.loadOutbox().length == 1);
		auto returns = testOutboxReturns(fixture.socket.sent);
		assert(returns.length == 1 && returns[0].reason == "The task was stopped before the message was sent");
	}
	else
		assert(task.sending.isNull && app.persistence.loadOutbox().length == 0);
	assert(task.outbox.length == 0);
	row = app.persistence.loadTasks()[0];
	assert(row.status == "pending" && !row.firstSubmissionAccepted && row.description == "");
	assert(task.draft == "first\n\nsecond\n\nrecalled");
	assert(session.correlations == [firstId]);
}

@("Recall wins after the owner-bound drain wake is queued")
unittest
{
	import ae.net.asockets : DisconnectType, onNextTick, socketManager;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;

	auto scratch = TestDir("outbox-queued-wake-recall");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: task.tid, item_id: firstId, text: "recall head",
		base_rev: nullable(task.draftRev))));
	onNextTick(socketManager, {
		assert(task.outboxLifecycle.wakePending && task.processQueue.alivePending && fixture.session.sendCalls == 0);
		assert(app.outbox.recall(*task, WsMessage(item_id: firstId)) is null);
	});
	drainNextTicks();
	assert(!task.outboxLifecycle.wakePending && !task.processQueue.alivePending);
	assert(fixture.session.sendCalls == 0 && task.draft == "recall head");
}

@("Busy non-steering input holds a draft while steering input writes during the turn")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.foundation.json : toJson;
	import cydo.agent.session : AgentSubmissionReceipt, InputState;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.server.app_test_support : GatedSubmissionRunner, GatedSubmissionSession;

	class TurnSession : GatedSubmissionSession
	{
		TaskData* task;
		bool supportsSteering;
		override @property InputState inputState()
		{
			return task.turns.turnOpen && !supportsSteering ? InputState.busy : InputState.ready;
		}
	}

	foreach (steering; [false, true])
	{
		auto scratch = TestDir("outbox-mid-turn");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto task = fixture.tid in app.tasks;
		auto session = new TurnSession;
		session.task = task;
		session.supportsSteering = steering;
		app.taskSessionRunner = new GatedSubmissionRunner(app, session);
		task.observeTurn();

		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: task.tid, item_id: firstId, text: "mid-turn",
			base_rev: nullable(task.draftRev))));
		drainNextTicks();
		assert(task.turns.turnOpen && session.sendCalls == cast(size_t) steering);
		if (!steering)
		{
			assert(task.outbox.length == 1 && task.sending.isNull);
			task.closeTurnForTest();
			app.outbox.lifecycleChanged(task.tid);
			drainNextTicks();
		}
		assert(session.correlations == [firstId]);
		session.accept(0, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
		assert(task.sending.isNull);
	}
}

private auto outboxTestRunner(GatedSubmissionFixture fixture, Agent agent,
	void delegate(int) spawnYield = null, void delegate() beforeLaunchSelection = null,
	void delegate(int) resetFailedHistory = null)
{
	import cydo.workflow.sessions.task_runner : configureControllableSessionHost, makeTestTaskSessionRunner,
		TaskSessionRunnerHost;

	auto app = fixture.app;
	auto host = TaskSessionRunnerHost(
		getTask: id => id in app.tasks,
		taskTypeCatalog: app.taskTypeCatalog,
		currentConfig: () => &app.runtimeState.testConfig(),
		currentNativeHistoryEnv: () => &app.runtimeState.nativeHistoryEnv,
		setAgentSessionId: &app.persistence.setAgentSessionId,
		persistFailureText: &app.persistence.setFailureText,
		persistResultText: &app.persistence.setResultText,
		transitionTaskFrom: &app.taskLifecycle.transitionTask,
		resetHistoryWatermarkAfterExit: (int) {},
		appendTaskDiagnostic: &app.historyPipeline.appendTaskDiagnostic,
		pump: (int) => false,
		hasLiveBatchOwner: (int) => false,
		hasPendingChildQuestion: (int) => false,
		sendPendingChildAnswerReminder: (int, AgentSession) => false,
		recordChildTerminal: (int) => false,
		spawnOnYieldContinuation: spawnYield,
	);
	configureControllableSessionHost(host, agent);
	if (resetFailedHistory !is null)
		host.resetHistoryWatermarkAfterExit = resetFailedHistory;
	if (beforeLaunchSelection !is null)
	{
		auto select = host.taskAgent;
		host.taskAgent = (const TaskData* task) {
			beforeLaunchSelection();
			return select(task);
		};
	}
	host.catalogChanged = &app.outbox.lifecycleChanged;
	host.taskLaunchFailed = &app.outbox.launchFailed;
	host.taskStopRequested = &app.outbox.stopRequested;
	host.sessionEnded = &app.outbox.sessionEnded;
	return makeTestTaskSessionRunner(host);
}

@("A seal on an accepted task without a saved native ID reopens it fresh instead of returning")
unittest
{
	import ae.net.asockets : DisconnectType;
	import ae.utils.promise : resolve;
	import cydo.agent.session : AgentSubmissionReceipt;
	import cydo.domain.tasks.model : ProcessState, TaskProcessQueue;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ContentBlock, TaskDiagnosticEvent, TaskStatus;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.tools.backend : makeTestWorkflowToolsBackend, WorkflowToolsHost;

	foreach (relation; ["", "subtask"])
	{
		auto scratch = TestDir("outbox-unsaved-reopen");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		const tid = fixture.tid;
		auto task = tid in app.tasks;
		enum description = "earlier prompt";
		enum agentName = "test";
		enum followUp = "follow-up";
		task.relationType = relation;
		task.agentName = agentName;
		task.firstSubmissionAccepted = true;
		task.agentSessionId = "";
		task.status = TaskStatus.failed;
		task.recordFailure("Killed by the user", "Session ended");
		task.description = description;
		task.worktreeTid = tid;
		app.persistence.recordFirstSubmission(tid, description, "", "failed");
		app.persistence.setFailureText(tid, task.failureText);
		app.persistence.setWorktreeTid(tid, tid);
		app.persistence.setAgentName(tid, agentName);

		size_t bindCalls;
		app.outbox.setBindTaskAgentForTest((int bindTid) {
			++bindCalls;
			app.bindTaskAgent(bindTid);
		});
		auto agent = new TestCodexPromptAgent;
		auto runner = outboxTestRunner(fixture, agent);
		app.taskSessionRunner = runner;
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: id => id in app.tasks,
			shuttingDown: () => false,
		));
		size_t launches;
		task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
			assert(state == ProcessState.Alive);
			++launches;
			runner.installControllableSession(tid, fixture.session, agent,
				NativeHistoryProfile(agent.driver, scratch.path), null);
			return resolve(ProcessState.Alive);
		}, ProcessState.Dead));

		auto checkedFrames = fixture.socket.sent.length;
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: followUp,
			base_rev: nullable(task.draftRev))));
		drainNextTicks();
		bool sent;
		void checkNoReturn()
		{
			foreach (frame; fixture.socket.sent[checkedFrames .. $])
			{
				auto head = jsonParse!TestPublicationProbe(frame);
				if (head.type == "draft_updated")
				{
					auto update = jsonParse!DraftUpdatedMessage(frame);
					assert(update.op.json != `"return"`, update.reason);
					sent |= update.op.json == `"sent"`;
				}
				if (head.event.json.length
					&& jsonParse!TestPublicationProbe(head.event.json).type == "cydo/task_diagnostic")
					assert(jsonParse!TaskDiagnosticEvent(head.event.json).subject
						!= "Message returned to the composer");
			}
			checkedFrames = fixture.socket.sent.length;
		}
		checkNoReturn();
		assert(!sent);
		assert(launches == 1);
		assert(task.status == TaskStatus.alive && app.persistence.loadTasks()[0].status == "alive");
		assert(fixture.session.correlations == [firstId]);
		assert(fixture.session.contents == [[ContentBlock("text", followUp)]]);

		fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		checkNoReturn();
		assert(sent);
		assert(launches == 1);
		assert(bindCalls == 0, "An accepted task must reopen without binding its agent again");
		assert(task.outboxEntries().length == 0 && !app.persistence.loadOutbox().length);
		assert(app.outbox.recall(*task, WsMessage(item_id: firstId)) == "already_sent");
		assert(task.firstSubmissionAccepted && task.description == description && task.worktreeTid == tid);
		auto row = app.persistence.loadTasks()[0];
		assert(row.firstSubmissionAccepted && row.description == description && row.worktreeTid == tid);
		assert(task.agentName == agentName && row.agentName == agentName);
	}
}

@("A failed Resume returns a seal deferred during startup without launching again")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.foundation.json : toJson;
	import ae.utils.promise : Promise;
	import cydo.domain.tasks.model : ProcessState, TaskProcessQueue;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskStatus;
	import cydo.server.app_test_support : assertTaskWriteResult;

	auto scratch = TestDir("outbox-resume-failure");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.agentSessionId = "saved-session";
	task.status = TaskStatus.completed;
	app.persistence.recordFirstSubmission(tid, task.description, task.agentSessionId, "completed");
	enum failure = "synchronous Resume launch failure";

	// Let the outbox observe the pending Resume before the runner attempts its launch.
	auto allowLaunch = new Promise!void;
	size_t launches;
	bool launching;
	auto runner = outboxTestRunner(fixture, new TestCodexPromptAgent, null, {
		if (launching)
		{
			launching = false;
			throw new Exception(failure);
		}
	});
	runner.host_.transitionTaskFrom = &app.taskLifecycle.transitionTask;
	app.taskSessionRunner = runner;
	auto transition = runner.makeProcessQueueSF(tid);
	task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
		++launches;
		return allowLaunch.then({
			launching = true;
			return transition(state);
		});
	}));
	task.processQueue.observePendingChanges(() => app.schedulePauseAvailability(tid));

	auto resume = WsMessage(type: WsRequestType.resume, tid: tid, correlation_id: "resume");
	app.handleWsMessage(fixture.socket.client, toJson(resume));
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "deferred prompt",
		base_rev: nullable(task.draftRev))));
	drainNextTicks();
	assert(task.processQueue.alivePending && launches == 1);
	assert(task.outboxEntries() == [OutboxEntry(firstId, "deferred prompt", [], OutboxItemState.queued)]);

	fixture.socket.sent = null;
	allowLaunch.fulfill();
	drainNextTicks();
	bool replied, returned;
	foreach (frame; fixture.socket.sent)
	{
		auto head = jsonParse!TestPublicationProbe(frame);
		if (head.type == "task_write_result")
		{
			assertTaskWriteResult(frame, resume);
			replied = true;
		}
		if (head.type == "draft_updated")
		{
			auto update = jsonParse!DraftUpdatedMessage(frame);
			assert(update.op.json == `"return"` && update.reason is null);
			assert(task.failureText == failure);
			assert(update.text == "deferred prompt" && update.outbox.get.length == 0);
			returned = true;
		}
	}
	assert(replied && returned, "Failed Resume did not return the deferred seal");
	assert(launches == 1 && runner.sessionForTask(tid) is null && !task.processQueue.alivePending);
	assert(app.persistence.loadOutbox().length == 0);
}

private import cydo.server.app_test_support : GatedSubmissionSession;

private GatedSubmissionFixture firstSubmissionFixture(string root, GatedSubmissionSession session)
{
	import configy.attributes : SetInfo;
	import cydo.protocol : TaskOverrides, TaskStatus;
	import cydo.server.app_test_support : GatedSubmissionRunner;

	auto fixture = new GatedSubmissionFixture(":memory:", root);
	fixture.configureInitialSubmission(root);
	auto app = fixture.app;
	app.runtimeState.testConfig.sandbox.allow_privileged_task_overrides = SetInfo!bool(true);
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.firstSubmissionAccepted = false;
	task.description = "";
	task.status = TaskStatus.pending;
	TaskOverrides overrides = task.overrides;
	overrides.prompt_template = "Initial instructions for {{ task_description }}";
	task.overrides = overrides;
	app.taskSessionRunner = new GatedSubmissionRunner(app, session);

	return fixture;
}

@("Resealing the first prompt after receipt rejection frames it again")
unittest { checkResealedFirstSubmission(false); }

@("Resealing the first prompt after a synchronous dispatch exception frames it again")
unittest { checkResealedFirstSubmission(true); }

private void checkResealedFirstSubmission(bool throwsOnFirstDispatch)
{
	import ae.net.asockets : DisconnectType;
	import ae.utils.promise : Promise;
	import cydo.agent.session : AgentSubmissionReceipt, MessageSource;
	import cydo.foundation.json : toJson;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind, wrapKnownSystemMessage;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ContentBlock;

	class Session : GatedSubmissionSession
	{
		ContentBlock[][] attempts;

		override Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content,
			string correlationId, bool isContextBootstrap, string nativeSubmissionUuid, MessageSource source)
		{
			attempts ~= content.dup;
			if (throwsOnFirstDispatch && attempts.length == 1)
				throw new Exception("synchronous test dispatch failure");
			return super.sendMessage(content, correlationId, isContextBootstrap, nativeSubmissionUuid, source);
		}
	}

	auto scratch = TestDir("outbox-reseal-first");
	auto session = new Session;
	auto fixture = firstSubmissionFixture(scratch.path, session);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	void seal(string id, string text)
	{
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: task.tid, item_id: id, text: text,
			base_rev: nullable(task.draftRev))));
	}

	auto framed = wrapKnownSystemMessage(app.config.system_keyword, KnownSystemMessageKind.sessionStart,
		"Initial instructions for first", "Session start: test");
	seal(firstId, "first");
	drainNextTicks();
	assert(session.attempts == [[ContentBlock("text", framed)]]);
	if (!throwsOnFirstDispatch)
	{
		session.reject(0, "test receipt rejected");
		drainNextTicks();
	}

	assertOutboxReturn(fixture, 0, "first",
		throwsOnFirstDispatch ? "synchronous test dispatch failure" : "test receipt rejected",
		[firstId], "first dispatch refusal");
	assert(!task.turns.submissionPending);
	assert(!app.persistence.loadTasks()[0].firstSubmissionAccepted);
	seal(secondId, task.draft);
	drainNextTicks();
	assert(session.attempts == [[ContentBlock("text", framed)], [ContentBlock("text", framed)]]);
	assert(session.correlations[$ - 1] == secondId);
	session.accept(session.gates.length - 1, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
}

@("A draft install stays pending and native ID persistence waits for first acceptance")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.agent.session : AgentSubmissionReceipt;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskStatus;
	import cydo.runtime.config : AgentDriver;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum Scenario { idBeforeAcceptance, idAfterAcceptance, upgradedCompleted }
	foreach (scenario; [Scenario.idBeforeAcceptance, Scenario.idAfterAcceptance, Scenario.upgradedCompleted])
	{
		const idBeforeAcceptance = scenario != Scenario.idAfterAcceptance;
		const upgradedCompleted = scenario == Scenario.upgradedCompleted;
		auto scratch = TestDir("outbox-first-id");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = tid in app.tasks;
		task.agentName = "test";
		task.firstSubmissionAccepted = false;
		task.description = "";
		task.status = TaskStatus.pending;

		auto agent = new TestCodexPromptAgent;
		auto runner = outboxTestRunner(fixture, agent);
		app.taskSessionRunner = runner;
		if (upgradedCompleted)
		{
			app.persistence.setStatus(tid, "completed");
			app.persistence.setAgentSessionId(tid, "stale-legacy-id");
			auto legacy = app.persistence.loadTasks()[0];
			assert(!legacy.firstSubmissionAccepted);
			task.status = TaskStatus.completed;
			task.agentSessionId = legacy.agentSessionId;
			auto status = task.status;
			auto sessionId = task.agentSessionId;
			app.persistence.normalizeUnacceptedDraft(tid, legacy.firstSubmissionAccepted, status, sessionId);
			task.status = status;
			task.agentSessionId = sessionId;
			assert(app.persistence.loadTasks()[0].agentSessionId.length == 0);
		}
		runner.installControllableSession(tid, fixture.session, agent,
			NativeHistoryProfile(AgentDriver.codex, scratch.path), null);
		assert(task.status == (upgradedCompleted ? TaskStatus.completed : TaskStatus.pending));
		assert(app.persistence.loadTasks()[0].status == (upgradedCompleted ? "completed" : "pending"));

		enum sessionId = "outbox-native-id";
		import ae.sys.database : selectValue;
		app.persistence.db.db.exec("CREATE TEMP TABLE first_write (complete INTEGER);"
			~ "CREATE TEMP TRIGGER audit_first_write AFTER UPDATE OF first_submission_accepted,"
			~ " status, description, agent_session_id ON tasks"
			~ " WHEN OLD.first_submission_accepted IS NOT NEW.first_submission_accepted"
			~ " OR OLD.status IS NOT NEW.status OR OLD.description IS NOT NEW.description"
			~ " OR OLD.agent_session_id IS NOT NEW.agent_session_id"
			~ " BEGIN INSERT INTO first_write VALUES (NEW.first_submission_accepted = 1"
			~ " AND NEW.status = 'active' AND NEW.description = 'first'"
			~ (idBeforeAcceptance ? " AND NEW.agent_session_id = 'outbox-native-id'" : " AND NEW.agent_session_id IS NULL")
			~ "); END;");
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "first",
			base_rev: nullable(task.draftRev))));
		drainNextTicks();
		assert(fixture.session.correlations == [firstId]);
		if (idBeforeAcceptance)
		{
			fixture.session.emitNativeSessionStarted(sessionId);
			fixture.session.emitNativeSessionPersisted(sessionId);
			assert(task.agentSessionId.length == 0 && app.persistence.loadTasks()[0].agentSessionId.length == 0);
		}
		auto row = app.persistence.loadTasks()[0];
		assert(!row.firstSubmissionAccepted && row.description == "" && row.agentSessionId.length == 0);
		assert(row.status == (upgradedCompleted ? "completed" : "pending"));
		assert(app.persistence.db.stmt!"SELECT COUNT(*) FROM first_write".iterate().selectValue!int == 0);
		fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
		drainNextTicks();
		assert(app.persistence.db.stmt!"SELECT COUNT(*) FROM first_write".iterate().selectValue!int == 1);
		assert(app.persistence.db.stmt!"SELECT complete FROM first_write".iterate().selectValue!int == 1,
			"The first outbox receipt did not persist acceptance, active status, description, and native ID together");
		row = app.persistence.loadTasks()[0];
		assert(row.firstSubmissionAccepted && row.status == "active" && row.description == "first");
		assert(row.agentSessionId == (idBeforeAcceptance ? sessionId : null));
		if (!idBeforeAcceptance)
		{
			fixture.session.emitNativeSessionStarted(sessionId);
			assert(app.persistence.loadTasks()[0].agentSessionId == sessionId);
		}
	}
}

@("An item sealed before an admission blocker returns with the current refusal")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;

	enum Blocker { pause, archive, undo, agent }
	foreach (blocker; [Blocker.pause, Blocker.archive, Blocker.undo, Blocker.agent])
	{
		auto scratch = TestDir("outbox-blocker");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = tid in app.tasks;
		task.agentName = "test";
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "sealed",
			base_rev: nullable(task.draftRev))));
		string reason;
		final switch (blocker)
		{
		case Blocker.pause:
			fixture.session.frozenForTest = true;
			task.paused = true;
			reason = "Task is paused";
			break;
		case Blocker.archive:
			task.archiving = true;
			reason = "Task is being archived";
			break;
		case Blocker.undo:
			task.beginNativeUndoBackup((int) {});
			reason = "Native undo is in progress";
			break;
		case Blocker.agent:
			task.agentName = "unavailable";
			reason = "Unknown configured agent: unavailable";
			break;
		}
		drainNextTicks();
		assert(fixture.session.sendCalls == 0 && task.draft == "sealed" && task.outbox.length == 0);
		assert(app.persistence.loadOutbox().length == 0);
		import std.algorithm : any;
		import std.conv : to;
		assert(fixture.socket.sent.any!((frame) {
			if (jsonParse!TestPublicationProbe(frame).type != "draft_updated")
				return false;
			auto update = jsonParse!DraftUpdatedMessage(frame);
			return update.op.json == `"return"` && update.reason == reason;
		}), reason ~ " absent from the draft return frame: " ~ fixture.socket.sent.to!string);
	}
}


@("Outbox archive transition precedes retryable launch preflight")
unittest
{
	import ae.net.asockets : DisconnectType;
	import ae.utils.promise : Promise;
	import configy.attributes : SetInfo;
	import std.algorithm : canFind;
	import cydo.domain.tasks.model : ProcessState, TaskProcessQueue;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskDiagnosticEvent, TaskOverrides, TaskStatus;

	foreach (archiving; [true, false])
	{
		auto scratch = TestDir("outbox-revoked-override");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = tid in app.tasks;
		task.agentName = "claude";
		task.status = TaskStatus.pending;
		task.firstSubmissionAccepted = false;
		TaskOverrides overrides;
		overrides.system_prompt_template = "Stored system prompt";
		task.overrides = overrides;
		auto gate = &app.runtimeState.testConfig.workspaces[0].sandbox.allow_privileged_task_overrides;
		*gate = SetInfo!bool(true);
		auto runner = outboxTestRunner(fixture, app.runtimeState.registeredAgent("claude"));
		app.taskSessionRunner = runner;
		task.installProcessQueue(new TaskProcessQueue(delegate Promise!ProcessState(ProcessState) {
			assert(0, "A refused item must not launch the agent");
		}, ProcessState.Dead));

		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "sealed",
			base_rev: nullable(task.draftRev))));
		assert(task.outboxEntries() == [OutboxEntry(firstId, "sealed", [], OutboxItemState.queued)]);
		*gate = SetInfo!bool(false);
		task.archiving = archiving;
		auto overrideRefusal = runner.retryableLaunchRefusal(*task);
		assert(overrideRefusal.canFind("sandbox.allow_privileged_task_overrides"), overrideRefusal);

		fixture.socket.sent = null;
		drainNextTicks();
		string[] returns, launchDiagnostics;
		foreach (frame; fixture.socket.sent)
		{
			auto head = jsonParse!TestPublicationProbe(frame);
			if (head.type == "draft_updated")
			{
				auto update = jsonParse!DraftUpdatedMessage(frame);
				if (update.op.json == `"return"`)
					returns ~= update.reason;
			}
			if (head.event.json.length && jsonParse!TestPublicationProbe(head.event.json).type == "cydo/task_diagnostic")
			{
				auto diagnostic = jsonParse!TaskDiagnosticEvent(head.event.json);
				if (diagnostic.subject == "Failed to resume session")
					launchDiagnostics ~= diagnostic.body;
			}
		}
		assert(returns == [archiving ? "Task is being archived" : null]);
		assert(launchDiagnostics.length == (archiving ? 0 : 1));
		if (!archiving)
			assert(launchDiagnostics[0].canFind(overrideRefusal));
		assert(task.draft == "sealed" && task.outboxEntries().length == 0);
	}
}

@("Recalling the last sealed item ends its never-accepted startup")
unittest { checkOutboxStartupCancellation(StartupCancellation.recall); }

@("Recalling the last item stays pending even when its task type has on_yield")
unittest { checkOutboxStartupCancellation(StartupCancellation.recallWithYield); }

@("A synchronous outbox launch failure returns the draft and does not retry")
unittest { checkOutboxStartupCancellation(StartupCancellation.synchronousFailure); }

private enum StartupCancellation { recall, recallWithYield, synchronousFailure }

private void checkOutboxStartupCancellation(StartupCancellation scenario)
{
	import ae.net.asockets : DisconnectType;
	import ae.utils.promise : resolve;
	import cydo.foundation.json : toJson;
	import cydo.domain.tasks.model : ProcessState, TaskProcessQueue;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskStatus;
	import cydo.runtime.config : AgentDriver;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.server.app_test_support : GatedSubmissionSession;

	auto scratch = TestDir("outbox-recall-start");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.firstSubmissionAccepted = false;
	task.description = "";
	task.status = TaskStatus.pending;
	const withOnYield = scenario == StartupCancellation.recallWithYield;
	const synchronousFailure = scenario == StartupCancellation.synchronousFailure;
	if (withOnYield)
	{
		import std.file : write;
		import std.path : buildPath;
		import cydo.domain.task_types.catalog : TaskTypeCatalog;
		import cydo.foundation.testing : repositoryTestPath;

		auto definitions = buildPath(scratch.path, "task-types.yaml");
		write(definitions, "task_types:\n"
			~ "  outbox_yielding:\n    model_class: large\n"
			~ "    on_yield:\n      task_type: blank\n      prompt_template: prompts/blank.md\n");
		app.taskTypeCatalog = new TaskTypeCatalog(app.configDir, repositoryTestPath("defs"),
			definitions, (string name) => [name]);
		app.taskTypeCatalog.reloadGlobal();
		task.taskType = "outbox_yielding";
		task.entryPoint = "";
	}
	int successors;
	size_t launches;
	bool launching;
	auto agent = new TestCodexPromptAgent;
	void delegate() failLaunch;
	if (synchronousFailure)
		failLaunch = {
			if (launching)
			{
				launching = false;
				++launches;
				throw new Exception("synchronous test launch failure");
			}
		};
	auto runner = outboxTestRunner(fixture, agent, (int) { ++successors; }, failLaunch);
	app.taskSessionRunner = runner;
	auto transition = runner.makeProcessQueueSF(tid);
	auto replacement = new GatedSubmissionSession;
	if (synchronousFailure)
		task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
			launching = true;
			return transition(state);
		}));
	else
		task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
			if (state == ProcessState.Dead)
				return transition(state);
			auto session = launches++ == 0 ? fixture.session : replacement;
			runner.installControllableSession(tid, session, agent,
				NativeHistoryProfile(AgentDriver.codex, scratch.path), task.agentSessionId);
			return resolve(ProcessState.Alive);
		}));
	fixture.session.starting = true;

	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "recall me",
		base_rev: nullable(task.draftRev))));
	drainNextTicks();
	if (synchronousFailure)
	{
		assert(launches == 1 && runner.sessionForTask(tid) is null && task.status == TaskStatus.pending);
		assert(task.failureText == "synchronous test launch failure" && task.draft == "recall me");
		assert(task.outbox.length == 0 && app.persistence.loadOutbox().length == 0);

		import cydo.server.task_creation : TaskCreation, TaskCreationHost;
		import cydo.agent.session : AgentSubmissionReceipt, MessageSource;
		import cydo.protocol : ContentBlock;
		task.entryPoint = "service";
		task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
			if (state == ProcessState.Dead)
				return transition(state);
			++launches;
			runner.installControllableSession(tid, replacement, agent,
				NativeHistoryProfile(AgentDriver.codex, scratch.path), null);
			return resolve(ProcessState.Alive);
		}));
		auto creation = new TaskCreation(TaskCreationHost(
			taskPrompts: app.taskPrompts,
			getTask: id => id in app.tasks,
			forEachTask: (scope void delegate(ref TaskData) visit) { visit(*task); },
			submitInitialMessage: (int id, ContentBlock[] blocks) =>
				app.submitInitialMessage(id, blocks),
		));
		int started;
		creation.singletonForTask(tid, "service").then((int id) { started = id; }).ignoreResult();
		drainNextTicks();
		assert(launches == 2 && replacement.sendCalls == 1 && !replacement.inputClosed);
		replacement.accept(0, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
		assert(started == tid && task.firstSubmissionAccepted && !replacement.inputClosed);
		return;
	}
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.recall_outbox_item, tid: tid, item_id: firstId)));
	drainNextTicks();
	assert(fixture.session.closed_ && fixture.session.sendCalls == 0);
	assert(task.draft == "recall me" && !task.outbox.length && task.status == TaskStatus.pending);
	if (withOnYield)
	{
		fixture.session.deliverServerExit(0);
		drainNextTicks();
		assert(successors == 0 && launches == 1 && app.tasks.length == 1);
		assert(task.status == TaskStatus.pending && task.taskType == "outbox_yielding");
		return;
	}

	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: tid, item_id: secondId, text: "after End",
		composer: task.draft, base_rev: nullable(task.draftRev))));
	drainNextTicks();
	assert(task.outbox.length == 1 && launches == 1);
	fixture.session.deliverServerExit(0);
	drainNextTicks();
	assert(runner.sessionForTask(tid) is replacement && launches == 2);
	assert(replacement.correlations == [secondId] && task.draft == "recall me");
	replacement.reject(0, "test receipt rejected");
	drainNextTicks();
	assert(task.draft == "after End\n\nrecall me");
}

private enum ExitEntry { firstSend, reopen, resume, recovery, provisionalWake }
private enum ExitCause { execFailure, startupFailure, stderrExit, zeroExit, memoryKill, endBeforeClose, endAfterClose, ordinary }
private enum HeldItems { queued, writing, both }
private enum ExitOrder { exitOnly, closeBeforeExit }
private enum ReceiptOrder { beforeExit, afterExit }

@("Session exits classify one return across outbox entry points, holders and event order")
unittest
{
	import std.traits : EnumMembers;

	foreach (entry; [EnumMembers!ExitEntry])
	foreach (cause; [EnumMembers!ExitCause])
	foreach (held; [EnumMembers!HeldItems])
	foreach (order; [EnumMembers!ExitOrder])
	foreach (receipt; [EnumMembers!ReceiptOrder])
	{
		// With no outstanding write there is no receipt to reorder.
		if (held == HeldItems.queued && receipt == ReceiptOrder.beforeExit)
			continue;
		// Rejecting a write before either closure or End is a live refusal.
		if (held != HeldItems.queued && receipt == ReceiptOrder.beforeExit && order == ExitOrder.exitOnly)
			continue;
		// End closes input. The before/after variants order End against closure explicitly.
		if ((cause == ExitCause.endBeforeClose || cause == ExitCause.endAfterClose) && order == ExitOrder.exitOnly)
			continue;
		// Exec failure precedes any agent write. Memory recovery needs a saved,
		// accepted session and is skipped during a provisional wake.
		if ((cause == ExitCause.execFailure && held != HeldItems.queued)
			|| (cause == ExitCause.memoryKill && (entry == ExitEntry.firstSend || entry == ExitEntry.provisionalWake)))
			continue;

		if (entry == ExitEntry.provisionalWake)
			checkProvisionalExit(cause, held, order, receipt);
		else
			checkExitMatrix(entry, cause, held, order, receipt);
	}
}

private void checkExitMatrix(ExitEntry entry, ExitCause cause, HeldItems held, ExitOrder order, ReceiptOrder receipt)
{
	import ae.net.asockets : DisconnectType;
	import ae.utils.promise : resolve;
	import core.stdc.errno : ENOENT;
	import std.format : format;
	import std.typecons : Nullable;
	import cydo.agent.process : ExecFailure;
	import cydo.domain.tasks.model : ProcessState, TaskProcessQueue, Watermark;
	import cydo.domain.tasks.yield_gate : diskCleanupGate, outputsGate, worktreeBranchGate;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskStatus, TaskWriteResultMessage;
	import cydo.runtime.launch.types : AgentScope, MemoryKill, MemoryKiller, NativeHistoryProfile, ResolvedSandbox, testLaunch;
	import cydo.server.app_test_support : GatedSubmissionSession;
	import cydo.workflow.sessions.task_runner : maxMemoryKillResumes;
	import cydo.workflow.tools.backend : makeTestWorkflowToolsBackend, WorkflowToolsHost;

	const cell = format("%s, %s, %s, %s, %s", entry, cause, held, order, receipt);
	auto scratch = TestDir("outbox-exit-matrix");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	fixture.configureInitialSubmission(scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.firstSubmissionAccepted = entry != ExitEntry.firstSend;
	task.status = entry == ExitEntry.recovery ? TaskStatus.alive
		: task.firstSubmissionAccepted ? TaskStatus.completed : TaskStatus.pending;
	if (task.firstSubmissionAccepted)
	{
		task.agentSessionId = "accepted-session";
		app.persistence.recordFirstSubmission(tid, task.description, task.agentSessionId, cast(string) task.status);
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: id => id in app.tasks, shuttingDown: () => false,
		));
	}
	else
		task.description = "";
	// This fixture drives End through idle settlement without an unrelated disk scan.
	task.naggedYieldGates.mark(diskCleanupGate);

	class ExitSession : GatedSubmissionSession
	{
		bool settled;
		Nullable!MemoryKill attributedKill;
		override @property bool startupSettled() { return settled; }
		override @property Nullable!MemoryKill memoryKill() { return attributedKill; }
	}
	auto session = new ExitSession;
	session.starting = true;
	auto agent = new TestCodexPromptAgent;
	auto runner = outboxTestRunner(fixture, agent, null, null,
		(int id) { task.history.reload(Watermark.none()); });
	app.taskSessionRunner = runner;
	auto transition = runner.makeProcessQueueSF(tid);
	size_t launches;
	task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
		if (state == ProcessState.Dead)
			return transition(state);
		++launches;
		ResolvedSandbox sandbox;
		if (cause == ExitCause.memoryKill)
			sandbox.agentScope = AgentScope.init;
		task.installLaunch(testLaunch(sandbox).launch);
		runner.installControllableSession(tid, session, agent,
			NativeHistoryProfile(agent.driver, scratch.path), task.agentSessionId);
		return resolve(ProcessState.Alive);
	}));
	if (entry == ExitEntry.resume)
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.resume, tid: tid, correlation_id: "matrix-resume")));
	else if (entry == ExitEntry.recovery)
	{
		runner.host_.snapshotTaskIds = () => app.tasks.keys;
		runner.host_.isSingletonTask = (const TaskData*) => false;
		runner.resumeInFlightTasks();
	}

	void seal(string id, string value)
	{
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: id, text: value,
			base_rev: nullable(task.draftRev))));
		drainNextTicks();
	}

	seal(firstId, "A");
	assert(launches == 1 && runner.sessionForTask(tid) is session, cell);
	if (held != HeldItems.queued)
	{
		session.starting = false;
		session.publishedStateChanged();
		drainNextTicks();
	}
	if (held == HeldItems.both)
		seal(secondId, "B");
	assert(session.sendCalls == (held == HeldItems.queued ? 0 : 1), cell);
	assert(task.outbox.length == (held == HeldItems.writing ? 0 : 1), cell);

	const before = fixture.socket.sent.length;
	auto reason = "The agent stopped";
	string failure;
	int code = 8;
	final switch (cause)
	{
	case ExitCause.execFailure:
		session.execFailureForTest = nullable(ExecFailure("/missing/codex", ENOENT));
		reason = null;
		code = 127;
		break;
	case ExitCause.startupFailure:
		failure = session.startupFailure_ = "Native init refused the profile";
		reason = null;
		break;
	case ExitCause.stderrExit:
		failure = "Startup exited with captured stderr";
		session.stderrHandler(failure);
		reason = null;
		break;
	case ExitCause.zeroExit:
		code = 0;
		failure = "Process exited unexpectedly";
		reason = null;
		break;
	case ExitCause.memoryKill:
		// Exhaust the retry budget so the attributed kill records a terminal error.
		task.memoryKillResumes = maxMemoryKillResumes;
		session.attributedKill = nullable(MemoryKill(MemoryKiller.kernelTaskLimit, 1));
		session.startupFailure_ = "Handshake interrupted";
		code = -9;
		reason = null;
		break;
	case ExitCause.endBeforeClose:
	case ExitCause.endAfterClose:
		reason = "The task was stopped before the message was sent";
		break;
	case ExitCause.ordinary:
		session.settled = true;
		if (!task.firstSubmissionAccepted)
		{
			failure = "Process exited unexpectedly";
			reason = null;
		}
		break;
	}

	void closeInput()
	{
		session.closed_ = true;
		session.publishedStateChanged();
		drainNextTicks();
	}
	if (cause == ExitCause.endBeforeClose)
		app.sessionSteering.closeStdin(WsMessage(tid: tid));
	if (order == ExitOrder.closeBeforeExit)
		closeInput();
	if (cause == ExitCause.endAfterClose)
		app.sessionSteering.closeStdin(WsMessage(tid: tid));
	if (held != HeldItems.queued && receipt == ReceiptOrder.beforeExit)
	{
		session.reject(0, "write interrupted by closure");
		drainNextTicks();
	}
	const early = (cause == ExitCause.endBeforeClose || cause == ExitCause.endAfterClose)
		? held == HeldItems.queued || receipt == ReceiptOrder.beforeExit
		: cause == ExitCause.ordinary && reason.length && order == ExitOrder.closeBeforeExit
			&& (held == HeldItems.queued || receipt == ReceiptOrder.beforeExit);
	assert(testOutboxReturns(fixture.socket.sent[before .. $]).length == (early ? 1 : 0), cell);

	session.deliverServerExit(code);
	if (held != HeldItems.queued && receipt == ReceiptOrder.afterExit)
	{
		assert(!testOutboxReturns(fixture.socket.sent[before .. $]).length, cell);
		session.reject(0, "write interrupted by exit");
	}
	drainNextTicks();

	const expectedText = held == HeldItems.both ? "A\n\nB" : "A";
	assertOutboxReturn(fixture, before, expectedText, reason,
		held == HeldItems.both ? [firstId, secondId] : [firstId], cell);
	assert(launches == 1 && runner.sessionForTask(tid) is null, cell);
	if (failure.length)
		assert(task.failureText == failure, cell ~ ": " ~ task.failureText);
	if (cause == ExitCause.memoryKill)
		assert(task.failureText.length && task.failureText != session.startupFailure_, cell);
	if (entry == ExitEntry.resume && held == HeldItems.queued && reason is null)
	{
		size_t replies;
		foreach (frame; fixture.socket.sent)
			if (jsonParse!TestPublicationProbe(frame).type == "task_write_result")
			{
				auto reply = jsonParse!TaskWriteResultMessage(frame);
				if (reply.correlation_id == "matrix-resume")
				{
					assert(reply.error is null, cell);
					++replies;
				}
			}
		assert(replies == 1, cell);
	}
}

private void assertOutboxReturn(GatedSubmissionFixture fixture, size_t before, string expectedText,
	string reason, string[] ids, string context, bool boot = false)
{
	import cydo.domain.tasks.model : parseRawTaskEnvelope;
	import cydo.protocol : TaskDiagnosticEvent;

	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	auto returns = testOutboxReturns(fixture.socket.sent[before .. $]);
	assert(returns.length == (boot ? 0 : 1), context);
	if (!boot)
		assert(returns[0].reason == reason && returns[0].text == expectedText,
			context ~ ": " ~ returns[0].reason ~ " / " ~ returns[0].text);
	assert(task.draft == expectedText, context);
	assert(!task.outbox.length && task.sending.isNull && !app.persistence.loadOutbox().length, context);
	assert(app.persistence.loadTasks()[0].draft == expectedText, context);
	foreach (id; ids)
		assert(app.outbox.recall(*task, WsMessage(item_id: id)) == "already_returned", context);

	size_t cards;
	bool launchDiagnostic;
	foreach (index; 0 .. task.history.length)
	{
		auto envelope = parseRawTaskEnvelope(cast(string) task.history[index].toGC());
		if (envelope.isUnconfirmed || jsonParse!TestPublicationProbe(envelope.event).type != TaskDiagnosticEvent.init.type)
			continue;
		auto diagnostic = jsonParse!TaskDiagnosticEvent(envelope.event);
		if (diagnostic.subject == "Message returned to the composer")
		{
			assert(diagnostic.body == reason, context);
			++cards;
		}
		if (diagnostic.subject == "Agent startup failed" || diagnostic.subject == "Failed to resume session")
			launchDiagnostic = true;
	}
	assert(cards == 1, context);
	assert(reason.length || task.failureText.length || launchDiagnostic, context);
}

private enum LifecycleBoundary { closedThenEnd, closedThenSeal, refusalAtGrant, closedAtGrant, endBeforeMapping }

@("Outbox observes stop and refusal at every lifecycle boundary")
unittest
{
	import core.exception : AssertError;
	import std.conv : to;
	import std.stdio : stderr;

	int failures;
	foreach (boundary; [LifecycleBoundary.closedThenEnd, LifecycleBoundary.closedThenSeal,
		LifecycleBoundary.refusalAtGrant, LifecycleBoundary.closedAtGrant, LifecycleBoundary.endBeforeMapping])
	{
		try checkLifecycleBoundary(boundary);
		catch (AssertError e)
		{
			stderr.writeln(boundary.to!string, ": ", e.msg);
			++failures;
		}
	}
	assert(!failures, "Outbox lifecycle boundary failures");
}

private void checkLifecycleBoundary(LifecycleBoundary boundary)
{
	import ae.net.asockets : DisconnectType, onNextTick, socketManager;
	import cydo.foundation.json : toJson;
	import ae.utils.promise : resolve;
	import cydo.domain.tasks.model : ProcessState, TaskProcessQueue;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskStatus, TaskWriteResultMessage;
	import cydo.runtime.config : AgentDriver;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.server.app_test_support : GatedSubmissionSession;
	import cydo.workflow.tools.backend : makeTestWorkflowToolsBackend, WorkflowToolsHost;

	auto scratch = TestDir("outbox-lifecycle");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	auto agent = new TestCodexPromptAgent;
	auto runner = outboxTestRunner(fixture, agent);
	app.taskSessionRunner = runner;
	task.agentName = "test";
	task.firstSubmissionAccepted = boundary == LifecycleBoundary.closedAtGrant
		|| boundary == LifecycleBoundary.closedThenSeal;
	task.description = "";
	task.status = task.firstSubmissionAccepted ? TaskStatus.active : TaskStatus.pending;
	if (task.firstSubmissionAccepted)
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: id => id in app.tasks,
			shuttingDown: () => false,
		));
	auto replacement = new GatedSubmissionSession;
	auto transition = runner.makeProcessQueueSF(tid);
	int launches;
	task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
		if (state == ProcessState.Dead)
			return transition(state);
		if (task.processQueue.deadPending)
			return resolve(ProcessState.Alive);
		auto session = launches++ == 0 ? fixture.session : replacement;
		runner.installControllableSession(tid, session, agent,
			NativeHistoryProfile(AgentDriver.codex, scratch.path), null);
		return resolve(ProcessState.Alive);
	}));
	if (boundary == LifecycleBoundary.closedAtGrant)
	{
		runner.installControllableSession(tid, fixture.session, agent,
			NativeHistoryProfile(AgentDriver.codex, scratch.path), null);
		task.installProcessQueue(new TaskProcessQueue(transition, ProcessState.Alive));
	}
	else
		fixture.session.starting = boundary != LifecycleBoundary.endBeforeMapping;

	void seal(string id, string text)
	{
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: id, text: text, correlation_id: id,
			composer: task.draft, base_rev: nullable(task.draftRev))));
	}
	enum explicitStopReason = "The task was stopped before the message was sent";
	void end() { app.sessionSteering.closeStdin(WsMessage(tid: tid)); }
	string[] returnReasons()
	{
		string[] reasons;
		foreach (frame; fixture.socket.sent)
			if (jsonParse!TestPublicationProbe(frame).type == "draft_updated")
			{
				auto update = jsonParse!DraftUpdatedMessage(frame);
				if (update.op.json == `"return"`)
					reasons ~= update.reason;
			}
		return reasons;
	}
	seal(firstId, "A");
	if (boundary == LifecycleBoundary.closedAtGrant)
	{
		bool grantQueued;
		onNextTick(socketManager, {
			grantQueued = task.outboxLifecycle.wakePending && task.processQueue.alivePending;
			fixture.session.closed_ = true;
		});
		drainNextTicks();
		assert(grantQueued && fixture.session.sendCalls == 0, "F4 did not close input with a wake queued");
		assert(task.draft == "A" && task.outbox.length == 0
			&& returnReasons() == ["The agent stopped"], "F4 left the closed-input backlog queued");
		return;
	}
	if (boundary == LifecycleBoundary.endBeforeMapping)
	{
		bool cancelledBeforeMapping, returnedImmediately;
		onNextTick(socketManager, {
			cancelledBeforeMapping = runner.sessionForTask(tid) is null && task.processQueue.alivePending;
			end();
			returnedImmediately = task.draft == "A" && returnReasons() == [explicitStopReason];
			seal(secondId, "B");
		});
		drainNextTicks();
		assert(cancelledBeforeMapping && returnedImmediately, "F5 did not return A before startup");
		assert(launches == 1 && fixture.session.correlations == [secondId]
			&& returnReasons() == [explicitStopReason], "F5 lost the post-End seal");
		fixture.session.reject(0, "test complete");
		drainNextTicks();
		return;
	}

	drainNextTicks();
	assert(launches == 1 && runner.sessionForTask(tid) is fixture.session);
	if (boundary == LifecycleBoundary.refusalAtGrant)
	{
		bool grantQueued;
		fixture.session.starting = false;
		app.outbox.lifecycleChanged(tid);
		onNextTick(socketManager, {
			grantQueued = task.outboxLifecycle.wakePending && task.processQueue.alivePending;
			fixture.session.frozenForTest = true;
			task.paused = true;
		});
		drainNextTicks();
		assert(grantQueued && fixture.session.sendCalls == 0, "F3 did not refuse at the queued grant");
		assert(task.draft == "A" && returnReasons() == ["Task is paused"], "F3 did not return the refused draft");
		assert(fixture.session.closed_ && task.status == TaskStatus.pending, "F3 left the unused session open");
		return;
	}
	if (boundary == LifecycleBoundary.closedThenSeal)
	{
		// Publish writable input before closing it, with A still queued for the next grant.
		fixture.session.starting = false;
		fixture.session.publishedStateChanged();
	}
	fixture.session.closed_ = true;
	if (boundary == LifecycleBoundary.closedThenEnd)
	{
		end();
		assert(task.draft == "A" && !task.outbox.length && fixture.session.sendCalls == 0
			&& returnReasons() == [explicitStopReason], "F1 left the backlog queued after End");
	}
	seal(secondId, "B");
	const stopReason = boundary == LifecycleBoundary.closedThenEnd ? explicitStopReason : "The agent stopped";
	if (boundary == LifecycleBoundary.closedThenSeal)
	{
		auto reply = jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]);
		assert(task.draft == "A" && !task.outbox.length && returnReasons() == [stopReason]
			&& reply.error == "draft_conflict", "F2 did not return A before checking B's composer revision");
		seal(secondId, "B");
	}
	assert(task.draft == "A" && task.outbox.length == 1 && task.outbox[0].id == secondId
		&& returnReasons() == [stopReason], "Post-stop seal did not preserve the returned draft");
	task.ending = true;
	app.outbox.lifecycleChanged(tid);
	drainNextTicks();
	assert(task.draft == "A" && task.outbox.length == 1);
	fixture.session.deliverServerExit(0);
	drainNextTicks();
	assert(launches == 2 && replacement.correlations == [secondId]
		&& returnReasons() == [stopReason]);
	replacement.reject(0, "test complete");
	drainNextTicks();
}

@("An accepted outbox item stays sending until its buffered history row publishes")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.foundation.json : toJson;
	import ae.utils.promise : Promise;
	import cydo.agent.contract : DriverHistory, HistoryAccess, TaskHistoryResolution;
	import cydo.agent.session : AgentSubmissionReceipt;
	import cydo.domain.tasks.model : Watermark;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : RequestHistory;
	import cydo.runtime.config : AgentDriver;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("outbox-buffered-receipt");
	auto read = new Promise!DriverHistory;
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path,
		(int tid, HistoryAccess access) => read);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.agentSessionId = "outbox-buffered-thread";
	auto access = HistoryAccess.driverServed(cast(TestCodexPromptAgent) app.runtimeState.registeredAgent("test"),
		NativeHistoryProfile(AgentDriver.codex, scratch.path), task.agentSessionId);
	fixture.resolveHistoryWith((int) => TaskHistoryResolution.access(access));
	task.history.reset(Watermark.driverServed());

	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "buffered prompt",
		base_rev: nullable(task.draftRev))));
	drainNextTicks();
	fixture.session.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	assert(task.sending.get.id == firstId && task.sendingReceiptAccepted);
	assert(fixture.submissionMessages.length == 0 && app.persistence.loadOutbox().length == 0);
	assert(task.history.isLoading);
	app.handleRequestHistory(fixture.socket.client, RequestHistory(tid: tid, start_before: 0));
	app.outbox.stopRequested(tid);
	task.ending = true;
	app.outbox.lifecycleChanged(tid);
	drainNextTicks();
	assert(task.outboxLifecycle.ending is fixture.session && task.sending.get.id == firstId && task.sendingReceiptAccepted);

	fixture.socket.sent = null;
	read.fulfill(DriverHistory.init);
	drainNextTicks();
	import std.algorithm : countUntil;
	import cydo.foundation.json : jsonParse;
	auto published = fixture.socket.sent.countUntil!(frame =>
		jsonParse!TestPublicationProbe(frame).unconfirmedUserEvent.json.length > 0);
	auto sent = fixture.socket.sent.countUntil!(frame =>
		jsonParse!TestPublicationProbe(frame).type == "draft_updated");
	assert(published >= 0 && sent > published);
	assert(task.sending.isNull && task.draft.length == 0);
}


@("Recalling the last sealed item preserves an in-flight singleton Request bootstrap")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.foundation.json : toJson;
	import ae.utils.promise : resolve;
	import cydo.agent.session : AgentSubmissionReceipt, MessageSource;
	import cydo.domain.tasks.model : ProcessState, TaskProcessQueue;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ContentBlock, TaskStatus;
	import cydo.runtime.config : AgentDriver;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.server.task_creation : TaskCreation, TaskCreationHost;

	auto scratch = TestDir("singleton-recall");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.entryPoint = "service";
	task.firstSubmissionAccepted = false;
	task.description = "";
	task.status = TaskStatus.pending;

	auto agent = new TestCodexPromptAgent;
	auto runner = outboxTestRunner(fixture, agent);
	app.taskSessionRunner = runner;
	auto transition = runner.makeProcessQueueSF(tid);
	task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
		if (state == ProcessState.Dead)
			return transition(state);
		runner.installControllableSession(tid, fixture.session, agent,
			NativeHistoryProfile(AgentDriver.codex, scratch.path), null);
		return resolve(ProcessState.Alive);
	}));
	fixture.session.starting = true;
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "user's unreleased draft",
		base_rev: nullable(task.draftRev))));
	drainNextTicks();
	assert(task.outbox.length == 1 && fixture.session.sendCalls == 0);

	auto creation = new TaskCreation(TaskCreationHost(
		taskPrompts: app.taskPrompts,
		getTask: id => id in app.tasks,
		forEachTask: (scope void delegate(ref TaskData) visit) { visit(*task); },
		submitInitialMessage: (int id, ContentBlock[] blocks) =>
			app.submitInitialMessage(id, blocks),
	));
	int started;
	string failure;
	creation.singletonForTask(tid, "service").then((int id) { started = id; },
		(Exception error) { failure = error.msg; }).ignoreResult();
	drainNextTicks();
	assert(fixture.session.sendCalls == 1 && fixture.session.sources == [MessageSource.harness]);
	assert(!task.firstSubmissionAccepted && !fixture.session.inputClosed);

	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.recall_outbox_item, tid: tid, item_id: firstId)));
	drainNextTicks();
	assert(task.draft == "user's unreleased draft");
	assert(task.outbox.length == 0);
	assert(!fixture.session.inputClosed,
		"Recalling the last sealed item closed singleton input before its bootstrap receipt");

	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(failure.length == 0, failure);
	assert(started == tid, "The singleton Request did not complete after its bootstrap receipt");
	assert(fixture.session.sources == [MessageSource.harness]);
}


@("An unpaused session accepts a new seal after subtree Kill fails")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.foundation.json : toJson;
	import cydo.agent.session : AgentSubmissionReceipt;
	import cydo.domain.tasks.model : ProcessState, TaskProcessQueue;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ContentBlock;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.server.app_test_support : GatedSubmissionSession;

	enum killFailure = "Scope kill write failed";
	class KillFailureSession : GatedSubmissionSession
	{
		private bool frozen_;
		override @property bool frozen() const { return frozen_; }
		override @property string pauseUnavailable() const { return null; }
		override void setFrozen(bool value) { frozen_ = value; }
		override void signalScopeKill() { throw new Exception(killFailure); }
	}

	auto scratch = TestDir("outbox-subtree-kill-failure");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	auto agent = new TestCodexPromptAgent;
	auto session = new KillFailureSession;
	auto runner = outboxTestRunner(fixture, agent);
	runner.host_.snapshotTaskIds = () => [task.tid];
	runner.host_.pauseUnavailableReason = () => cast(string) null;
	runner.host_.persistTaskPaused = &app.persistence.setTaskPaused;
	app.taskSessionRunner = runner;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
	runner.installControllableSession(tid, session, agent, NativeHistoryProfile(agent.driver, scratch.path), null);

	assert(runner.pauseTask(tid) is null && task.paused && session.frozen);
	assert(runner.killTaskTree(tid, (int) => true) == [killFailure]);
	assert(task.paused && !task.sessionKilled && runner.sessionForTask(tid) is session);
	assert(runner.unpauseTask(tid) is null && !task.paused && !session.frozen);

	enum prompt = "Send after the failed Kill";
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: prompt,
		base_rev: nullable(task.draftRev))));
	drainNextTicks();
	assert(session.correlations == [firstId], "The new seal did not reach the surviving session");
	assert(session.contents == [[ContentBlock("text", prompt)]]);
	session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(task.outbox.length == 0 && task.sending.isNull);
}

@("Recalling queued items preserves a singleton Request waiting for its write grant")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.foundation.json : toJson;
	import ae.utils.promise : resolve;
	import cydo.agent.session : AgentSubmissionReceipt, MessageSource;
	import cydo.domain.tasks.model : ProcessState, TaskProcessQueue;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ContentBlock, TaskStatus;
	import cydo.runtime.config : AgentDriver;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.server.task_creation : TaskCreation, TaskCreationHost;

	auto scratch = TestDir("singleton-recall-before-grant");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.entryPoint = "service";
	task.firstSubmissionAccepted = false;
	task.description = "";
	task.status = TaskStatus.pending;

	auto agent = new TestCodexPromptAgent;
	auto runner = outboxTestRunner(fixture, agent);
	app.taskSessionRunner = runner;
	auto transition = runner.makeProcessQueueSF(tid);
	task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
		if (state == ProcessState.Dead)
			return transition(state);
		runner.installControllableSession(tid, fixture.session, agent,
			NativeHistoryProfile(AgentDriver.codex, scratch.path), null);
		return resolve(ProcessState.Alive);
	}));
	fixture.session.starting = true;
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "user's unreleased draft",
		base_rev: nullable(task.draftRev))));
	drainNextTicks();
	assert(runner.sessionForTask(tid) is fixture.session);
	assert(task.outbox.length == 1 && fixture.session.sendCalls == 0);

	auto creation = new TaskCreation(TaskCreationHost(
		taskPrompts: app.taskPrompts,
		getTask: id => id in app.tasks,
		forEachTask: (scope void delegate(ref TaskData) visit) { visit(*task); },
		submitInitialMessage: (int id, ContentBlock[] blocks) =>
			app.submitInitialMessage(id, blocks),
	));
	int started;
	string failure;
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: tid, item_id: secondId, text: "another draft",
		base_rev: nullable(task.draftRev))));
	creation.singletonForTask(tid, "service").then((int id) { started = id; },
		(Exception error) { failure = error.msg; }).ignoreResult();
	assert(task.processQueue.alivePending && fixture.session.sendCalls == 0);
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.recall_outbox_item, tid: tid, item_id: firstId)));
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.recall_outbox_item, tid: tid, item_id: secondId)));
	drainNextTicks();
	assert(task.draft == "another draft\n\nuser's unreleased draft");
	assert(task.outbox.length == 0);
	assert(!fixture.session.inputClosed, "Recall closed the session before singleton startup");
	assert(fixture.session.sources == [MessageSource.harness],
		"Only the independent singleton bootstrap should reach the agent");

	fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(failure.length == 0, failure);
	assert(started == tid, "The singleton Request did not complete after its bootstrap receipt");
}

@("Outbox seals on a sleeping task preserve the wait until confirmation and abandon on failure")
unittest
{
	import ae.net.asockets : DisconnectType;
	import ae.utils.promise : Promise;
	import cydo.agent.session : AgentSubmissionReceipt;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ContentBlock, TaskStatus;
	import cydo.workflow.sessions.task_runner : DeferredExitTestSession, SleepingExitFixture;

	foreach (outcome; ["launch refusal", "recall during startup", "first write refusal", "native confirmation"])
	{
		auto scratch = TestDir("outbox-sleeping-wake");
		auto f = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) f.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		f.configureInitialSubmission(scratch.path);
		auto sleeper = new SleepingExitFixture(scratch.path, sharedTasks: &f.app.tasks);
		assert(f.tid == sleeper.task.tid);
		auto td = &f.app.tasks[f.tid];
		sleeper.runner.host_.sessionEnded = &f.app.outbox.sessionEnded;
		sleeper.runner.host_.taskLaunchFailed = &f.app.outbox.launchFailed;
		sleeper.runner.host_.broadcastHistoryOperations = (int id) { f.app.outbox.schedule(id); };
		f.app.persistence = sleeper.database;
		f.app.taskLifecycle.onSleepEnded = &sleeper.waits.onSleepEnded;
		f.app.conditionWaits = sleeper.waits;
		f.app.taskSessionRunner = sleeper.runner;
		f.app.taskTypeCatalog = sleeper.runner.host_.taskTypeCatalog;
		sleeper.waits.schedule(f.tid);
		sleeper.assertIntact();
		scope (exit) sleeper.waits.suspend(f.tid);

		string submittedUuid;
		int writes;
		auto receipt = new Promise!AgentSubmissionReceipt;
		sleeper.agent.configureSession = (DeferredExitTestSession target) {
			if (outcome == "recall during startup")
				target.starting = true;
			target.submit = (const(ContentBlock)[] content, string uuid) {
				assert(content.length == 1 && content[0].text == testWaitEndedUserMessage("marker", "sealed wake"));
				++writes;
				submittedUuid = uuid;
				return receipt;
			};
		};
		if (outcome == "launch refusal")
			sleeper.agent.createFailure = "Agent launcher is unavailable";

		f.app.handleWsMessage(f.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: f.tid, correlation_id: "seal-sleep",
			base_rev: nullable(td.draftRev), item_id: firstId, text: "sealed wake")));
		drainNextTicks();

		if (outcome == "launch refusal")
		{
			sleeper.assertIntact();
			assert(sleeper.agent.createCalls == 1 && writes == 0);
			assert(td.outbox.length == 0 && td.draft == "sealed wake");
			continue;
		}

		assert(sleeper.agent.createCalls == 1);
		auto target = sleeper.agent.sessions[0];
		if (outcome == "recall during startup")
		{
			assert(writes == 0 && td.outbox.length == 1);
			f.app.handleWsMessage(f.socket.client, toJson(WsMessage(
				type: WsRequestType.recall_outbox_item, tid: f.tid, correlation_id: "recall-sleep",
				item_id: firstId)));
			drainNextTicks();
			assert(writes == 0 && td.outbox.length == 0 && td.draft == "sealed wake");
			assert(td.processQueue.deadPending);
			target.exit(0);
			drainNextTicks();
			sleeper.assertIntact();
			assert(sleeper.runner.sessionForTask(f.tid) is null && sleeper.waits.cancelledWait(f.tid) is null);
			continue;
		}

		sleeper.assertIntact(false);
		assert(writes == 1 && submittedUuid.length > 0);
		if (outcome == "first write refusal")
		{
			receipt.reject(new Exception("first write rejected"));
			drainNextTicks();
			assert(td.outbox.length == 0 && td.sending.isNull && td.draft == "sealed wake");
			assert(td.processQueue.deadPending);
			target.exit(0);
			drainNextTicks();
			sleeper.assertIntact();
			assert(sleeper.runner.sessionForTask(f.tid) is null && sleeper.waits.cancelledWait(f.tid) is null);
			continue;
		}

		receipt.fulfill(AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
		assert(td.outbox.length == 0 && td.sending.isNull);
		sleeper.assertIntact(false);
		assert(!td.processQueue.deadPending && sleeper.waits.cancelledWait(f.tid) is null);

		f.app.planHistoryBroadcast(f.tid, f.session.nativeUserEcho("sealed wake", null, submittedUuid));
		drainNextTicks();
		assert(td.status == TaskStatus.active && sleeper.database.loadConditionWaits().length == 0);
		assert(writes == 1);
	}
}

@("A model eligibility rise holds queued input until the switch settles")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.agent.contract : SessionConfig;
	import cydo.agent.session : AgentSubmissionReceipt, InputState, ModelChange;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : LiveModelStatus, TaskOverrides;
	import cydo.runtime.config : ModelSpec, ModelSpecFields;
	import cydo.server.app_test_support : GatedModelChangeSession, GatedSubmissionRunner;
	import cydo.server.live_model : LiveModelSync;
	import cydo.workflow.sessions.task_runner : TaskSessionRunnerHost;

	// Also exercise startup, where the model edge and the first ready input
	// publication occur in the same sample.
	foreach (starting; [false, true])
	{
		auto scratch = TestDir("outbox-model-order");
		auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
		scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
		auto app = fixture.app;
		auto tid = fixture.tid;
		auto task = tid in app.tasks;
		task.agentName = "test";
		task.overrides = TaskOverrides(model_class: nullable("large"));
		auto agent = app.runtimeState.registeredAgent("test");
		agent.setModelAliases(["large": ModelSpec(ModelSpecFields("old-model"))]);
		auto session = new GatedModelChangeSession;
		session.starting = starting;
		session.setEligible(false);
		auto sync = new LiveModelSync(() => app.taskSessionRunner, (int id) => id in app.tasks,
			app.taskSettings, &app.taskList.catalogChanged, &app.outbox.schedule,
			(Exception error) { assert(false, error.msg); });
		GatedSubmissionRunner runner;
		bool publishedReady;
		runner = new GatedSubmissionRunner(app, null, false, TaskSessionRunnerHost(
			liveModelReady: &sync.reconcileReported,
			catalogChanged: (int id) {
				if (starting && session.publishedInputState == InputState.ready && !publishedReady)
				{
					publishedReady = true;
					assert(runner.liveModelHoldsOutbox(id));
				}
				app.outbox.lifecycleChanged(id);
			},
		));
		app.taskSessionRunner = runner;
		runner.mapTestSession(tid, session, agent, sessionConfig: SessionConfig(model: "old-model"));

		agent.setModelAliases(["large": ModelSpec(ModelSpecFields("new-model"))]);
		app.liveModelSync.reconcileAll();
	app.taskList.publisher.flush();
		assert(session.inputState == (starting ? InputState.starting : InputState.ready));
		assert(runner.liveModelView(tid).get.status == LiveModelStatus.waiting);
		assert(session.requests.length == 0);

		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "queued",
			base_rev: nullable(task.draftRev))));
		session.starting = false;
		session.setEligible(true);
		assert(publishedReady == starting);
		assert(runner.liveModelHoldsOutbox(tid));
		assert(session.requests.length == 0 && session.sendCalls == 0);
		drainNextTicks();
		assert(session.requests == [ModelChange(model: nullable("new-model"))]);
		assert(runner.liveModelView(tid).get.status == LiveModelStatus.applying);
		assert(session.sendCalls == 0 && task.outbox.length == 1);

		session.gate.fulfill(ModelSpec(ModelSpecFields("new-model")));
		drainNextTicks();
		assert(runner.liveModelView(tid).get.status == LiveModelStatus.synced);
		assert(session.correlations == [firstId]);
		session.accept(0, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
	}
}

@("An owner-bound outbox wake rechecks model reconciliation at grant")
unittest
{
	import ae.net.asockets : DisconnectType, onNextTick, socketManager;
	import cydo.agent.contract : SessionConfig;
	import cydo.agent.session : AgentSubmissionReceipt;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : LiveModelStatus, TaskOverrides;
	import cydo.runtime.config : ModelSpec, ModelSpecFields;
	import cydo.server.app_test_support : GatedModelChangeSession, GatedSubmissionRunner;
	import cydo.workflow.sessions.task_runner : TaskSessionRunnerHost;

	auto scratch = TestDir("outbox-model-grant");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.overrides = TaskOverrides(model_class: nullable("large"));
	auto agent = app.runtimeState.registeredAgent("test");
	agent.setModelAliases(["large": ModelSpec(ModelSpecFields("old-model"))]);
	auto session = new GatedModelChangeSession;
	auto runner = new GatedSubmissionRunner(app, null);
	app.taskSessionRunner = runner;
	runner.mapTestSession(tid, session, agent, sessionConfig: SessionConfig(model: "old-model"));

	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "queued",
		base_rev: nullable(task.draftRev))));
	onNextTick(socketManager, {
		assert(task.outboxLifecycle.wakePending && task.processQueue.alivePending);

		agent.setModelAliases(["large": ModelSpec(ModelSpecFields("new-model"))]);
		app.liveModelSync.reconcileAll();
	app.taskList.publisher.flush();
	});
	drainNextTicks();
	assert(runner.liveModelView(tid).get.status == LiveModelStatus.applying);
	assert(!task.outboxLifecycle.wakePending);
	assert(session.sendCalls == 0 && task.outbox.length == 1);

	session.gate.fulfill(ModelSpec(ModelSpecFields("new-model")));
	drainNextTicks();
	assert(session.correlations == [firstId]);
	session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
}

private void checkProvisionalExit(ExitCause cause, HeldItems held, ExitOrder order, ReceiptOrder receipt)
{
	import ae.net.asockets : DisconnectType;
	import ae.utils.promise : Promise;
	import core.stdc.errno : ENOENT;
	import std.format : format;
	import cydo.agent.process : ExecFailure;
	import cydo.agent.session : AgentSubmissionReceipt, EndingCause;
	import cydo.domain.tasks.model : Watermark;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ContentBlock, TaskStatus;
	import cydo.workflow.sessions.task_runner : DeferredExitTestSession, SleepingExitFixture;

	const cell = format("provisional wake, %s, %s, %s, %s", cause, held, order, receipt);
	auto scratch = TestDir("outbox-provisional-exit");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	fixture.configureInitialSubmission(scratch.path);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto sleeper = new SleepingExitFixture(scratch.path, sharedTasks: &app.tasks);
	assert(sleeper.task.tid == tid, cell);
	auto task = tid in app.tasks;
	auto runner = sleeper.runner;
	app.persistence = sleeper.database;
	app.taskLifecycle.onSleepEnded = &sleeper.waits.onSleepEnded;
	app.taskSessionRunner = runner;
	app.taskTypeCatalog = runner.host_.taskTypeCatalog;
	runner.host_.sessionEnded = &app.outbox.sessionEnded;
	runner.host_.taskLaunchFailed = &app.outbox.launchFailed;
	runner.host_.taskStopRequested = &app.outbox.stopRequested;
	runner.host_.broadcastHistoryOperations = (int id) { app.outbox.schedule(id); };
	runner.host_.resetHistoryWatermarkAfterExit = (int id) { task.history.reload(Watermark.none()); };
	runner.host_.appendTaskDiagnostic = &app.historyPipeline.appendTaskDiagnostic;
	sleeper.waits.schedule(tid);
	scope (exit) sleeper.waits.suspend(tid);

	auto receiptGate = new Promise!AgentSubmissionReceipt;
	size_t writes;
	sleeper.agent.configureSession = (DeferredExitTestSession session) {
		session.starting = held == HeldItems.queued;
		session.startupUnsettledForTest = cause != ExitCause.ordinary;
		session.submit = (const(ContentBlock)[] content, string uuid) {
			++writes;
			return receiptGate;
		};
	};
	void seal(string id, string value)
	{
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: id, text: value,
			base_rev: nullable(task.draftRev))));
		drainNextTicks();
	}

	seal(firstId, "A");
	assert(sleeper.agent.createCalls == 1, cell);
	if (held == HeldItems.both)
		seal(secondId, "B");
	assert(writes == (held == HeldItems.queued ? 0 : 1), cell);
	auto session = sleeper.agent.sessions[0];
	int code = 8;
	auto reason = "The agent stopped";
	if (cause == ExitCause.execFailure)
	{
		session.execFailureAtExit = nullable(ExecFailure("/missing/claude", ENOENT));
		reason = null;
		code = 127;
	}
	else if (cause == ExitCause.startupFailure)
	{
		session.failureAtExit = "Native init refused the profile";
		reason = null;
	}
	else if (cause == ExitCause.stderrExit)
		session.emitStderr("Startup exited with captured stderr");
	else if (cause == ExitCause.zeroExit)
		code = 0;
	else if (cause == ExitCause.ordinary)
		session.starting = false;

	const ending = cause == ExitCause.endBeforeClose || cause == ExitCause.endAfterClose;
	if (ending)
		reason = "The task was stopped before the message was sent";
	const before = fixture.socket.sent.length;
	if (cause == ExitCause.endBeforeClose)
		app.sessionSteering.closeStdin(WsMessage(tid: tid));
	if (order == ExitOrder.closeBeforeExit)
	{
		session.beginEnding(EndingCause.lost);
		app.outbox.lifecycleChanged(tid);
		drainNextTicks();
	}
	if (cause == ExitCause.endAfterClose)
		app.sessionSteering.closeStdin(WsMessage(tid: tid));
	if (held != HeldItems.queued && receipt == ReceiptOrder.beforeExit)
	{
		receiptGate.reject(new Exception("write interrupted by closure"));
		drainNextTicks();
	}
	if (reason is null)
		assert(!testOutboxReturns(fixture.socket.sent[before .. $]).length, cell);
	session.exit(code);
	if (held != HeldItems.queued && receipt == ReceiptOrder.afterExit)
	{
		assert(!testOutboxReturns(fixture.socket.sent[before .. $]).length, cell);
		receiptGate.reject(new Exception("write interrupted by exit"));
	}
	drainNextTicks();

	assertOutboxReturn(fixture, before, held == HeldItems.both ? "A\n\nB" : "A", reason,
		held == HeldItems.both ? [firstId, secondId] : [firstId], cell);
	assert(sleeper.agent.createCalls == 1 && runner.sessionForTask(tid) is null, cell);
	if (ending)
		assert(task.status == TaskStatus.completed && sleeper.database.loadConditionWaits().length == 0, cell);
	else
		sleeper.assertIntact();
}

@("Closure after writable input waits for the startup refusal and retains the card")
unittest { checkExitReturn(ExitReturn.startupRefusal); }

@("A later startup failure on a settled session returns the seals without a reason")
unittest { checkExitReturn(ExitReturn.laterStartupRefusal); }

@("End returns only the backlog when the outstanding write is accepted")
unittest { checkExitReturn(ExitReturn.acceptedDuringEnd); }

private enum ExitReturn { startupRefusal, laterStartupRefusal, acceptedDuringEnd }

private void checkExitReturn(ExitReturn scenario)
{
	import ae.net.asockets : DisconnectType;
	import cydo.agent.session : AgentSubmissionReceipt;
	import cydo.domain.tasks.model : parseRawTaskEnvelope, ProcessState, TaskProcessQueue, Watermark;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskDiagnosticEvent, TaskStatus;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.server.app_test_support : GatedSubmissionSession;

	const acceptedDuringEnd = scenario == ExitReturn.acceptedDuringEnd;
	const laterStartupRefusal = scenario == ExitReturn.laterStartupRefusal;
	auto scratch = TestDir("outbox-exit-return");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.firstSubmissionAccepted = laterStartupRefusal || acceptedDuringEnd;
	task.status = task.firstSubmissionAccepted ? TaskStatus.active : TaskStatus.pending;
	auto agent = new TestCodexPromptAgent;

	class TestSession : GatedSubmissionSession
	{
		override @property bool startupSettled() { return acceptedDuringEnd || laterStartupRefusal; }
	}
	auto session = new TestSession;
	auto runner = outboxTestRunner(fixture, agent, null, null,
		(int id) { task.history.reload(Watermark.none()); });
	runner.host_.transitionTaskFrom = &app.taskLifecycle.transitionTask;
	app.taskSessionRunner = runner;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
	runner.installControllableSession(tid, session, agent, NativeHistoryProfile(agent.driver, scratch.path), null);

	void seal(string id, string text)
	{
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: id, text: text,
			base_rev: nullable(task.draftRev))));
		drainNextTicks();
	}
	seal(firstId, "A");
	assert(session.correlations == [firstId] && !task.sending.isNull);
	seal(secondId, "B");
	assert(session.correlations == [firstId] && task.outbox.length == 1);

	const before = fixture.socket.sent.length;
	if (acceptedDuringEnd)
	{
		app.sessionSteering.closeStdin(WsMessage(tid: tid));
		assert(!testOutboxReturns(fixture.socket.sent[before .. $]).length);
		session.accept(0, AgentSubmissionReceipt.localEnqueued);
	}
	else
	{
		if (laterStartupRefusal)
			session.startupFailure_ = "CyDo MCP failed on a later native init";
		session.closed_ = true;
		session.publishedStateChanged();
		session.reject(0, "input closed");
		drainNextTicks();
		assert(!testOutboxReturns(fixture.socket.sent[before .. $]).length);
		if (!laterStartupRefusal)
			session.startupFailure_ = "Native init refused the profile";
		session.deliverServerExit(8);
	}
	drainNextTicks();

	auto returns = testOutboxReturns(fixture.socket.sent[before .. $]);
	assert(returns.length == 1);
	assert(returns[0].reason == (acceptedDuringEnd ? "The task was stopped before the message was sent"
		: null));
	if (!acceptedDuringEnd)
		assert(task.failureText == session.startupFailure_);
	assert(task.draft == (acceptedDuringEnd ? "B" : "A\n\nB"));
	assert(!task.outbox.length && task.sending.isNull && !app.persistence.loadOutbox().length);
	assert(app.outbox.recall(*task, WsMessage(item_id: firstId)) == (acceptedDuringEnd ? "already_sent" : "already_returned"));
	assert(app.outbox.recall(*task, WsMessage(item_id: secondId)) == "already_returned");

	size_t countCards()
	{
		size_t count;
		foreach (index; 0 .. task.history.length)
		{
			auto envelope = parseRawTaskEnvelope(cast(string) task.history[index].toGC());
			if (!envelope.isUnconfirmed && jsonParse!TestPublicationProbe(envelope.event).type == TaskDiagnosticEvent.init.type
				&& jsonParse!TaskDiagnosticEvent(envelope.event).subject == "Message returned to the composer")
				++count;
		}
		return count;
	}
	assert(countCards() == 1);
	if (!acceptedDuringEnd)
	{
		task.history.reload(Watermark.none());
		assert(countCards() == 1);
	}
}

@("A card returned after native init survives a later startup-classified failure")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.domain.tasks.model : parseRawTaskEnvelope, ProcessState, TaskProcessQueue;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskDiagnosticEvent;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("outbox-late-init-failure");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = tid in app.tasks;
	auto agent = new TestCodexPromptAgent;
	auto session = fixture.session;
	auto runner = outboxTestRunner(fixture, agent, null, null,
		&app.historyLineage.resetHistoryWatermarkAfterExit);
	runner.host_.transitionTaskFrom = &app.taskLifecycle.transitionTask;
	app.taskSessionRunner = runner;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid), ProcessState.Alive));
	runner.installControllableSession(tid, session, agent, NativeHistoryProfile(agent.driver, scratch.path), "saved");
	assert(session.startupSettled && task.firstSubmissionAccepted);

	const before = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "follow-up",
		base_rev: nullable(task.draftRev))));
	session.closed_ = true;
	session.publishedStateChanged();
	assert(testOutboxReturns(fixture.socket.sent[before .. $]).length == 1);

	session.startupFailure_ = "CyDo MCP failed on a later native init";
	session.deliverServerExit(8);
	drainNextTicks();
	assertOutboxReturn(fixture, before, "follow-up", "The agent stopped", [firstId], "retained card");
	assert(task.failureText == session.startupFailure_);
	string[] subjects;
	foreach (index; 0 .. task.history.length)
	{
		auto envelope = parseRawTaskEnvelope(cast(string) task.history[index].toGC());
		if (!envelope.isUnconfirmed && jsonParse!TestPublicationProbe(envelope.event).type == TaskDiagnosticEvent.init.type)
			subjects ~= jsonParse!TaskDiagnosticEvent(envelope.event).subject;
	}
	assert(subjects == ["Message returned to the composer", "Agent startup failed"]);
}

@("A live write refusal returns the backlog with its own reason and leaves input usable")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.agent.session : AgentSubmissionReceipt;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;

	auto scratch = TestDir("outbox-live-refusal");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	auto task = fixture.tid in app.tasks;
	void seal(string id, string value)
	{
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: fixture.tid, item_id: id, text: value,
			composer: task.draft, base_rev: nullable(task.draftRev))));
		drainNextTicks();
	}

	seal(firstId, "A");
	seal(secondId, "B");
	assert(fixture.session.correlations == [firstId] && task.outbox.length == 1);
	const before = fixture.socket.sent.length;
	enum refusal = "Agent refused this write";
	fixture.session.reject(0, refusal);
	drainNextTicks();
	assertOutboxReturn(fixture, before, "A\n\nB", refusal, [firstId, secondId], "live refusal");

	seal(thirdId, "C");
	assert(fixture.session.correlations == [firstId, thirdId]);
	fixture.session.accept(1, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(task.sending.isNull && !app.persistence.loadOutbox().length);
	assert(task.draft == "A\n\nB" && testOutboxReturns(fixture.socket.sent[before .. $]).length == 1);
}

@("Shutdown leaves queued input for restart when it requests Dead")
unittest { checkShutdownRecovery(ShutdownBoundary.queued); }

@("Shutdown leaves queued input for restart when it refuses a drain wake")
unittest { checkShutdownRecovery(ShutdownBoundary.drainWake); }

@("Shutdown leaves queued input for restart when it refuses a startup wake")
unittest { checkShutdownRecovery(ShutdownBoundary.startupWake); }

@("Shutdown leaves queued input for restart after an in-flight Git probe rejects")
unittest { checkShutdownRecovery(ShutdownBoundary.gitProbe); }

@("Shutdown leaves a rejected write and its backlog for restart")
unittest { checkShutdownRecovery(ShutdownBoundary.rejected); }

@("Shutdown leaves an unsettled write and its backlog for restart")
unittest { checkShutdownRecovery(ShutdownBoundary.unsettled); }

@("Shutdown leaves an already owed End return for restart")
unittest { checkShutdownRecovery(ShutdownBoundary.owed); }

private enum ShutdownBoundary { queued, drainWake, startupWake, gitProbe, rejected, unsettled, owed }

private void checkShutdownRecovery(ShutdownBoundary boundary)
{
	import cydo.agent.process : withAgentProcessRegistryForTest;

	withAgentProcessRegistryForTest(() => exerciseShutdownRecovery(boundary));
}

private void exerciseShutdownRecovery(ShutdownBoundary boundary)
{
	import ae.net.asockets : DisconnectType, onNextTick, socketManager;
	import ae.utils.promise : Promise;
	import cydo.domain.tasks.model : ProcessState, TaskProcessQueue;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.sessions.task_runner : LaunchGitProbes;
	import cydo.workflow.workspace.project_repos : ProjectRepoResolution;

	auto scratch = TestDir("outbox-shutdown");
	auto databasePath = scratch.path ~ "/tasks.sqlite";
	auto fixture = new GatedSubmissionFixture(databasePath, scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	auto agent = new TestCodexPromptAgent;
	auto runner = outboxTestRunner(fixture, agent);
	runner.host_.shuttingDown = () => app.shuttingDown;
	app.taskSessionRunner = runner;

	const mapped = boundary != ShutdownBoundary.startupWake && boundary != ShutdownBoundary.gitProbe;
	const inFlight = boundary == ShutdownBoundary.rejected || boundary == ShutdownBoundary.unsettled
		|| boundary == ShutdownBoundary.owed;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid),
		mapped ? ProcessState.Alive : ProcessState.Dead));
	if (mapped)
	{
		fixture.session.starting = boundary == ShutdownBoundary.queued;
		runner.installControllableSession(tid, fixture.session, agent,
			NativeHistoryProfile(agent.driver, scratch.path), null);
	}

	auto gitProbe = new Promise!LaunchGitProbes;
	int probes;
	if (boundary == ShutdownBoundary.gitProbe)
	{
		runner.host_.projectRepo = (string) => ProjectRepoResolution(scratch.path, true);
		runner.host_.runLaunchProbe = (LaunchGitProbes delegate()) {
			++probes;
			return gitProbe;
		};
	}

	void seal(string id, string value)
	{
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: id, text: value,
			composer: "editing", base_rev: nullable(task.draftRev))));
	}
	const before = fixture.socket.sent.length;
	seal(firstId, "A");
	seal(secondId, "B");

	void shutdown()
	{
		assert(app.persistence.loadOutbox()[tid].length == 2 && task.draft == "editing");
		app.shutdown();
		assert(!app.clientHub.isConnected(fixture.socket.client));
	}
	if (boundary == ShutdownBoundary.drainWake || boundary == ShutdownBoundary.startupWake)
	{
		onNextTick(socketManager, {
			assert(task.processQueue.alivePending && !fixture.session.sendCalls);
			if (boundary == ShutdownBoundary.drainWake)
				assert(task.outboxLifecycle.wakePending && runner.canWrite(tid, fixture.session));
			else
				assert(task.outboxLifecycle.starting && runner.sessionForTask(tid) is null);
			shutdown();
		});
		drainNextTicks();
	}
	else
	{
		drainNextTicks();
		if (boundary == ShutdownBoundary.gitProbe)
			assert(probes == 1 && task.processQueue.alivePending && runner.sessionForTask(tid) is null);
		else if (inFlight)
			assert(fixture.session.correlations == [firstId] && task.sending.get.id == firstId);
		else
			assert(!fixture.session.sendCalls && task.sending.isNull && task.outbox.length == 2);
		if (boundary == ShutdownBoundary.owed)
		{
			app.sessionSteering.closeStdin(WsMessage(tid: tid));
			assert(task.turns.endRequested && task.sending.get.id == firstId);
		}
		shutdown();
	}

	if (boundary == ShutdownBoundary.gitProbe)
		gitProbe.reject(new Exception("Git probe interrupted by shutdown"));
	if (boundary == ShutdownBoundary.rejected || boundary == ShutdownBoundary.owed)
		fixture.session.reject(0, "input closed for shutdown");
	drainNextTicks();
	if (mapped)
	{
		fixture.session.deliverServerExit(0);
		drainNextTicks();
	}
	assert(runner.sessionForTask(tid) is null && !task.processQueue.alivePending);

	// Shutdown disconnects the browser. Inspect history and SQLite as well as
	// the frames it received, since a late return can go unseen.
	assert(!testOutboxReturns(fixture.socket.sent[before .. $]).length,
		"Shutdown published a return before disconnecting the browser");
	import cydo.domain.tasks.model : parseRawTaskEnvelope;
	import cydo.protocol : TaskDiagnosticEvent;
	foreach (index; 0 .. task.history.length)
	{
		auto envelope = parseRawTaskEnvelope(cast(string) task.history[index].toGC());
		if (!envelope.isUnconfirmed && jsonParse!TestPublicationProbe(envelope.event).type == TaskDiagnosticEvent.init.type)
			assert(jsonParse!TaskDiagnosticEvent(envelope.event).subject != "Message returned to the composer",
				"Shutdown added a return card to the exiting process");
	}
	assert(task.draft == "editing" && task.draftRev == 2 && !task.failureText.length);
	auto savedDraft = app.persistence.loadTasks()[0];
	assert(savedDraft.draft == task.draft && savedDraft.draftRev == task.draftRev);
	auto saved = app.persistence.loadOutbox().get(tid, null);
	assert(saved.length == 2 && saved[0].id == firstId && saved[1].id == secondId,
		"Shutdown consumed sealed inputs before boot recovery");

	auto boot = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) boot.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	assert(boot.tid == tid);
	boot.app.tasks.remove(tid);
	boot.app.persistence = Persistence(databasePath, Durability.fast);
	boot.app.initializeDraftImageService();
	const beforeBoot = boot.socket.sent.length;
	boot.app.loadPersistedTasks();
	drainNextTicks();
	assertOutboxReturn(boot, beforeBoot, "A\n\nB\n\nediting",
		"The server restarted before the message was sent", [firstId, secondId], "boot recovery", true);
}

@("End now while the receipt is held returns only the seals made before the first End")
unittest { checkRepeatedEnd(false); }

@("End now after the End return keeps a later seal for the replacement session")
unittest { checkRepeatedEnd(true); }

private void checkRepeatedEnd(bool returnedBeforeSeal)
{
	import ae.net.asockets : DisconnectType;
	import ae.utils.promise : resolve;
	import cydo.agent.session : AgentSubmissionReceipt;
	import cydo.domain.tasks.model : parseRawTaskEnvelope, ProcessState, TaskProcessQueue;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : ContentBlock, TaskDiagnosticEvent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.server.app_test_support : GatedSubmissionSession;
	import cydo.workflow.tools.backend : makeTestWorkflowToolsBackend, WorkflowToolsHost;

	auto scratch = TestDir("outbox-repeat-end");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	auto agent = new TestCodexPromptAgent;
	auto runner = outboxTestRunner(fixture, agent);
	app.taskSessionRunner = runner;
	app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
		getTask: id => id in app.tasks,
		shuttingDown: () => false,
	));
	auto replacement = new GatedSubmissionSession;
	auto transition = runner.makeProcessQueueSF(tid);
	task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
		if (state == ProcessState.Dead)
			return transition(state);
		if (!task.processQueue.deadPending)
			runner.installControllableSession(tid, replacement, agent,
				NativeHistoryProfile(agent.driver, scratch.path), null);
		return resolve(ProcessState.Alive);
	}, ProcessState.Alive));
	runner.installControllableSession(tid, fixture.session, agent,
		NativeHistoryProfile(agent.driver, scratch.path), null);

	void seal(string id, string value)
	{
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: id, text: value,
			composer: task.draft, base_rev: nullable(task.draftRev))));
		drainNextTicks();
	}

	const reason = "The task was stopped before the message was sent";
	const returned = returnedBeforeSeal ? "B" : "A\n\nB";
	seal(firstId, "A");
	seal(secondId, "B");
	const before = fixture.socket.sent.length;
	void checkOneReturn()
	{
		auto returns = testOutboxReturns(fixture.socket.sent[before .. $]);
		assert(returns.length == 1);
		assert(returns[0].reason == reason && returns[0].prefix == returned);
		string[] cards;
		foreach (index; 0 .. task.history.length)
		{
			auto envelope = parseRawTaskEnvelope(cast(string) task.history[index].toGC());
			if (!envelope.isUnconfirmed
				&& jsonParse!TestPublicationProbe(envelope.event).type == TaskDiagnosticEvent.init.type)
			{
				auto diagnostic = jsonParse!TaskDiagnosticEvent(envelope.event);
				if (diagnostic.subject == "Message returned to the composer")
					cards ~= diagnostic.body;
			}
		}
		assert(cards == [reason]);
		assert(task.draft == returned);
	}

	app.sessionSteering.closeStdin(WsMessage(tid: tid));
	assert(task.turns.endRequested && !fixture.session.closes);
	if (returnedBeforeSeal)
	{
		fixture.session.accept(0, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
		assert(task.sending.isNull);
		checkOneReturn();
	}
	seal(thirdId, "C");
	app.sessionSteering.closeStdin(WsMessage(tid: tid));
	drainNextTicks();
	assert(fixture.session.closes == 1 && fixture.session.correlations == [firstId]);
	if (!returnedBeforeSeal)
	{
		assert(!testOutboxReturns(fixture.socket.sent[before .. $]).length);
		fixture.session.reject(0, "input closed by End");
		drainNextTicks();
	}
	checkOneReturn();
	assert(task.outbox.length == 1 && task.outbox[0].id == thirdId && !replacement.sendCalls);

	fixture.session.deliverServerExit(0);
	drainNextTicks();
	assert(runner.sessionForTask(tid) is replacement);
	assert(replacement.correlations == [thirdId]);
	assert(replacement.contents == [[ContentBlock("text", "C")]]);
	replacement.accept(0, AgentSubmissionReceipt.appServerAccepted);
	drainNextTicks();
	checkOneReturn();
	assert(task.sending.isNull && !task.outbox.length && !app.persistence.loadOutbox().length);
	assert(app.outbox.recall(*task, WsMessage(item_id: thirdId)) == "already_sent");
}

@("A stopped draft records agent unavailability and returns its seal without a reason")
unittest
{
	import ae.net.asockets : DisconnectType;
	import cydo.domain.tasks.model : TaskProcessQueue;
	import cydo.foundation.json : toJson;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : TaskStatus;

	auto scratch = TestDir("outbox-unavailable-draft");
	auto fixture = new GatedSubmissionFixture(":memory:", scratch.path);
	scope (exit) fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	auto app = fixture.app;
	const tid = fixture.tid;
	auto task = tid in app.tasks;
	task.agentName = "test";
	task.firstSubmissionAccepted = false;
	task.description = null;
	task.status = TaskStatus.pending;
	auto runner = outboxTestRunner(fixture, new TestCodexPromptAgent);
	runner.host_.taskAgent = (const TaskData* current) => app.taskAgent(current);
	app.taskSessionRunner = runner;
	task.installProcessQueue(new TaskProcessQueue(runner.makeProcessQueueSF(tid)));

	const before = fixture.socket.sent.length;
	app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
		type: WsRequestType.seal_draft, tid: tid, item_id: firstId, text: "sealed",
		base_rev: nullable(task.draftRev))));
	assert(task.outbox.length == 1 && runner.sessionForTask(tid) is null);
	app.runtimeState.testConfig.agents.remove("test");
	drainNextTicks();

	assert(task.failureText == "Unknown configured agent: test");
	assert(app.persistence.loadTasks()[0].failureText == task.failureText);
	assert(task.status == TaskStatus.pending && !task.firstSubmissionAccepted);
	assert(runner.sessionForTask(tid) is null && !task.processQueue.alivePending);
	assertOutboxReturn(fixture, before, "sealed", null, [firstId], "unavailable stopped draft");
}

private final class RefusingKillSession : GatedSubmissionSession
{
	bool busy;
	override @property InputState inputState() { return busy ? InputState.busy : super.inputState; }
	override void signalScopeKill() { throw new Exception(killRefusal); }
}

private enum killRefusal = "scope refused Kill";

/// An accepted task with a live, writable session that refuses the scope Kill.
private final class RefusedKillFixture
{
	GatedSubmissionFixture fixture;
	RefusingKillSession session;
	TaskSessionRunner runner;
	TaskData* task;

	this(string root)
	{
		fixture = new GatedSubmissionFixture(":memory:", root);
		auto app = fixture.app;
		const tid = fixture.tid;
		task = tid in app.tasks;
		task.agentName = "test";
		task.naggedYieldGates.mark(diskCleanupGate);
		auto agent = new TestCodexPromptAgent;
		session = new RefusingKillSession;
		runner = outboxTestRunner(fixture, agent);
		app.taskSessionRunner = runner;
		app.workflowTools = makeTestWorkflowToolsBackend(WorkflowToolsHost(
			getTask: id => id in app.tasks, shuttingDown: () => false,
		));
		auto transition = runner.makeProcessQueueSF(tid);
		task.installProcessQueue(new TaskProcessQueue((ProcessState state) {
			assert(state == ProcessState.Dead, "The live session must not be replaced");
			return transition(state);
		}, ProcessState.Alive));
		runner.installControllableSession(tid, session, agent,
			NativeHistoryProfile(agent.driver, root), null);
	}

	void send(WsMessage request)
	{
		fixture.app.handleWsMessage(fixture.socket.client, toJson(request));
	}

	void seal(string id, string text)
	{
		send(WsMessage(type: WsRequestType.seal_draft, tid: task.tid, item_id: id, text: text,
			composer: task.draft, base_rev: nullable(task.draftRev)));
	}

	void kill()
	{
		const before = fixture.socket.sent.length;
		send(WsMessage(type: WsRequestType.kill, tid: task.tid, scope_: nullable(KillScope.task)));
		assert(errorReplies(fixture.socket.sent[before .. $]) == [killRefusal]);
	}

	void close()
	{
		fixture.socket.disconnectIfConnected("test complete", DisconnectType.requested);
	}
}

private string[] errorReplies(string[] frames)
{
	return frames.filter!(frame => jsonParse!TestPublicationProbe(frame).type == "error")
		.map!(frame => jsonParse!ErrorMessage(frame).message).array;
}

@("A refused Kill leaves the session writable and a later End returns the pre-End seal once")
unittest
{
	auto scratch = TestDir("outbox-refused-kill");
	auto f = new RefusedKillFixture(scratch.path);
	scope (exit) f.close();
	auto app = f.fixture.app;
	auto task = f.task;
	const before = f.fixture.socket.sent.length;

	f.kill();
	drainNextTicks();
	assert(f.runner.canWrite(task.tid, f.session) && !task.sessionKilled && !f.session.closes);
	assert(!testOutboxReturns(f.fixture.socket.sent[before .. $]).length);

	f.seal(firstId, "writable after Kill refusal");
	drainNextTicks();
	assert(f.session.correlations == [firstId]);
	f.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	f.session.busy = true;
	f.seal(secondId, "sealed before End");
	drainNextTicks();
	assert(task.sending.isNull && task.outbox.length == 1);

	f.send(WsMessage(type: WsRequestType.close_stdin, tid: task.tid));
	drainNextTicks();
	// End now closes the session.
	f.send(WsMessage(type: WsRequestType.close_stdin, tid: task.tid));
	drainNextTicks();
	assert(f.session.closes == 1 && f.session.inputClosed);
	f.session.deliverServerExit(0);
	drainNextTicks();

	assertOutboxReturn(f.fixture, before, "sealed before End",
		"The task was stopped before the message was sent", [secondId], "End after refused Kill");
}

@("Refused Kills between a drain wake and its grant still deliver the seal")
unittest
{
	auto scratch = TestDir("outbox-refused-kill");
	auto f = new RefusedKillFixture(scratch.path);
	scope (exit) f.close();
	auto task = f.task;
	const before = f.fixture.socket.sent.length;

	f.seal(firstId, "kept");
	onNextTick(socketManager, {
		assert(task.outboxLifecycle.wakePending && task.processQueue.alivePending && !f.session.sendCalls);
		f.kill();
		f.kill();
	});
	drainNextTicks();

	assert(f.session.correlations == [firstId]);
	f.session.accept(0, AgentSubmissionReceipt.localEnqueued);
	drainNextTicks();
	assert(task.sending.isNull && !task.outbox.length && !f.fixture.app.persistence.loadOutbox().length);
	assert(!testOutboxReturns(f.fixture.socket.sent[before .. $]).length);
}

@("End refused on a paused task leaves the queued seal for delivery")
unittest
{
	auto scratch = TestDir("outbox-refused-kill");
	auto f = new RefusedKillFixture(scratch.path);
	scope (exit) f.close();
	auto app = f.fixture.app;
	auto task = f.task;
	f.session.busy = true;
	f.seal(firstId, "kept");
	drainNextTicks();
	assert(task.outbox.length == 1 && !f.session.sendCalls);
	f.session.frozenForTest = true;
	task.paused = true;
	const before = f.fixture.socket.sent.length;

	f.send(WsMessage(type: WsRequestType.close_stdin, tid: task.tid));
	drainNextTicks();

	assert(errorReplies(f.fixture.socket.sent[before .. $]) == ["Task is paused"]);
	assert(task.outbox.length == 1 && !f.session.closes);
	task.paused = false;
	f.session.frozenForTest = false;
	f.session.busy = false;
	app.outbox.lifecycleChanged(task.tid);
	drainNextTicks();
	assert(f.session.correlations == [firstId]);
	assert(!testOutboxReturns(f.fixture.socket.sent[before .. $]).length);
}

@("A submission cancelled by a still-writable session is written again instead of returned")
unittest
{
	foreach (wake; [false, true])
	{
		auto scratch = TestDir("outbox-refused-kill");
		auto f = new RefusedKillFixture(scratch.path);
		scope (exit) f.close();
		auto task = f.task;
		const before = f.fixture.socket.sent.length;
		f.seal(firstId, "kept");
		drainNextTicks();
		assert(f.session.sendCalls == 1);

		Exception cancellation = new SessionSubmissionCancelled("cancelled");
		if (wake)
			cancellation = new TaskWakeFailed(cancellation);
		f.session.gates[0].reject(cancellation);
		drainNextTicks();

		assert(f.session.correlations == [firstId, firstId]);
		f.session.accept(1, AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
		assert(task.sending.isNull && !task.outbox.length);
		assert(!testOutboxReturns(f.fixture.socket.sent[before .. $]).length);
	}
}
