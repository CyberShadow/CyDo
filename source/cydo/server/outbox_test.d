module cydo.server.outbox_test;

version (unittest):

import std.algorithm : find;
import std.typecons : nullable;
import std.json : JSONType, parseJSON;

import cydo.foundation.client : Client;
import cydo.foundation.json : JSONFragment, jsonParse;

import cydo.agent.contract : Agent;
import cydo.domain.storage.persistence : Durability, Persistence;
import cydo.domain.tasks.model : PendingSubmission, TaskData;
import cydo.foundation.testing : TestDir;
import cydo.protocol : DraftImage, DraftUpdatedMessage, OutboxEntry, OutboxItemState, TranslatedEvent, UserMessageConsumedEvent, WsMessage, WsRequestType;
import cydo.server.app_test_support : GatedSubmissionFixture, TestCodexPromptAgent, TestPublicationProbe;
import cydo.server.draft_images : DraftImageService;
import cydo.server.drafts : DraftSync, DraftSyncHost;
import cydo.server.outbox : Outbox, OutboxHost;

private enum firstId = "a96b559e-c03b-42aa-9097-b092e80e1959";
private enum secondId = "0e8b8b8e-741c-4534-a7c9-219a17c9ccdc";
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

	fixture.outbox.returnAll(fixture.task, "agent stopped");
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
	fixture.outbox.returnAll(fixture.task, "agent stopped");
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

@("Returning image-only items sends an empty JSON string prefix")
unittest
{
	auto scratch = TestDir("outbox-image-only-return");
	auto fixture = new Fixture(scratch.path ~ "/tasks.sqlite");
	fixture.addImage(photo);
	assert(fixture.outbox.seal(fixture.task, fixture.request(firstId, "", "composer", [photo.id])) is null);

	fixture.outbox.returnAll(fixture.task, "agent stopped");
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

@("A receipt rejected after exit returns its item and the queue sealed during ending")
unittest { checkDrainReceipts(true, false); }

@("Three seals made during startup drain in order as each receipt and readiness turn settle")
unittest { checkDrainReceipts(false, true); }

private void checkDrainReceipts(bool ending, bool succeeds)
{
	import ae.net.asockets : DisconnectType;
	import cydo.agent.session : AgentSubmissionReceipt, InputState;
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
	if (ending)
	{
		task.ending = true;
		app.outbox.lifecycleChanged(tid);
		assert(task.outbox.length == 0 && task.draft == "second\n\nrecalled");
		enum afterEndId = "19982a2a-0b1c-4a95-9973-9eb3c52f0fab";
		import cydo.foundation.json : toJson;
		app.handleWsMessage(fixture.socket.client, toJson(WsMessage(
			type: WsRequestType.seal_draft, tid: tid, item_id: afterEndId, text: "after End",
			composer: task.draft, base_rev: nullable(task.draftRev))));
		drainNextTicks();
		assert(task.outbox.length == 1 && session.sendCalls == 1);
		runner.binding.session = null;
		task.ending = false;
		app.outbox.lifecycleChanged(tid);
	}
	session.reject(0, "write rejected");
	drainNextTicks();
	assert(task.sending.isNull && task.outbox.length == 0);
	row = app.persistence.loadTasks()[0];
	assert(row.status == "pending" && !row.firstSubmissionAccepted && row.description == "");
	const prefix = ending ? "first\n\nafter End" : "first";
	assert(task.draft == prefix ~ "\n\nsecond\n\nrecalled");
	assert(app.persistence.loadOutbox().length == 0);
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
	void delegate(int) spawnYield = null, void delegate() beforeLaunchSelection = null)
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
		resetHistoryWatermarkOnly: (int) {},
		appendTaskDiagnostic: &app.historyPipeline.appendTaskDiagnostic,
		pump: (int) => false,
		hasLiveBatchOwner: (int) => false,
		hasPendingChildQuestion: (int) => false,
		recordChildTerminal: (int) => false,
		spawnOnYieldContinuation: spawnYield,
	);
	configureControllableSessionHost(host, agent);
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
	host.sessionRemoving = &app.outbox.sessionRemoving;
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
			assertTaskWriteResult(frame, resume, failure);
			replied = true;
		}
		if (head.type == "draft_updated")
		{
			auto update = jsonParse!DraftUpdatedMessage(frame);
			assert(update.op.json == `"return"` && update.reason == failure);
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

	assert(task.sending.isNull && task.draft == "first");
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
		assert(returns == [archiving ? "Task is being archived" : overrideRefusal]);
		assert(launchDiagnostics.length == (archiving ? 0 : 1));
		if (!archiving)
			assert(launchDiagnostics[0].canFind(overrideRefusal));
		assert(task.draft == "sealed" && task.outboxEntries().length == 0);
	}
}

@("Recalling the last sealed item ends its never-accepted startup")
unittest { checkOutboxStartup(false); }

@("A startup exit after input closes returns the outbox without retrying")
unittest { checkOutboxStartup(true); }

@("Recalling the last item stays pending even when its task type has on_yield")
unittest { checkOutboxStartup(false, true); }

@("A synchronous outbox launch failure returns the draft and does not retry")
unittest { checkOutboxStartup(false, false, true); }

private void checkOutboxStartup(bool startupFails, bool withOnYield = false, bool synchronousFailure = false)
{
	import ae.net.asockets : DisconnectType;
	import cydo.foundation.json : toJson;
	import ae.utils.promise : resolve;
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
				NativeHistoryProfile(AgentDriver.codex, scratch.path), null);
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
	assert(runner.sessionForTask(tid) is fixture.session);
	assert(task.status == TaskStatus.pending && task.outbox.length == 1);
	if (startupFails)
	{
		fixture.session.closed_ = true;
		app.outbox.lifecycleChanged(tid);
		drainNextTicks();
		assert(launches == 1 && task.outbox.length == 0 && task.draft == "recall me"
			&& fixture.session.sendCalls == 0);

		fixture.session.startupFailure_ = "agent exited before startup completed";
		fixture.session.deliverServerExit(127);
		drainNextTicks();
		assert(launches == 1 && runner.sessionForTask(tid) is null && task.status == TaskStatus.pending);
		assert(task.failureText == fixture.session.startupFailure_ && task.draft == "recall me");
		assert(task.outbox.length == 0 && app.persistence.loadOutbox().length == 0);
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
	task.firstSubmissionAccepted = boundary == LifecycleBoundary.closedAtGrant;
	task.description = "";
	task.status = task.firstSubmissionAccepted ? TaskStatus.active : TaskStatus.pending;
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
			returnedImmediately = task.draft == "A" && returnReasons() == ["The agent stopped"];
			seal(secondId, "B");
		});
		drainNextTicks();
		assert(cancelledBeforeMapping && returnedImmediately, "F5 did not return A before startup");
		assert(launches == 1 && fixture.session.correlations == [secondId]
			&& returnReasons() == ["The agent stopped"], "F5 lost the post-End seal");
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
	fixture.session.closed_ = true;
	if (boundary == LifecycleBoundary.closedThenEnd)
	{
		end();
		assert(task.draft == "A" && !task.outbox.length && fixture.session.sendCalls == 0
			&& returnReasons() == ["The agent stopped"], "F1 left the backlog queued after End");
	}
	seal(secondId, "B");
	if (boundary == LifecycleBoundary.closedThenSeal)
	{
		auto reply = jsonParse!TaskWriteResultMessage(fixture.socket.sent[$ - 1]);
		assert(task.draft == "A" && !task.outbox.length && returnReasons() == ["The agent stopped"]
			&& reply.error == "draft_conflict", "F2 did not return A before checking B's composer revision");
		seal(secondId, "B");
	}
	assert(task.draft == "A" && task.outbox.length == 1 && task.outbox[0].id == secondId
		&& returnReasons() == ["The agent stopped"], "Post-stop seal did not preserve the returned draft");
	task.ending = true;
	app.outbox.lifecycleChanged(tid);
	drainNextTicks();
	assert(task.draft == "A" && task.outbox.length == 1);
	fixture.session.deliverServerExit(0);
	drainNextTicks();
	assert(launches == 2 && replacement.correlations == [secondId]
		&& returnReasons() == ["The agent stopped"]);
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
		sleeper.runner.host_.sessionRemoving = &f.app.outbox.sessionRemoving;
		sleeper.runner.host_.taskLaunchFailed = &f.app.outbox.launchFailed;
		sleeper.runner.host_.broadcastHistoryOperations = (int id) { f.app.outbox.schedule(id); };
		f.app.persistence = sleeper.database;
		f.app.taskLifecycle.onSleepEnded = &sleeper.waits.onSleepEnded;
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
				assert(content.length == 1 && content[0].text == "sealed wake");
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
			assert(sleeper.runner.sessionForTask(f.tid) is null && sleeper.notices.length == 0);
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
			assert(sleeper.runner.sessionForTask(f.tid) is null && sleeper.notices.length == 0);
			continue;
		}

		receipt.fulfill(AgentSubmissionReceipt.localEnqueued);
		drainNextTicks();
		assert(td.outbox.length == 0 && td.sending.isNull);
		sleeper.assertIntact(false);
		assert(!td.processQueue.deadPending && sleeper.notices.length == 0);

		f.app.planHistoryBroadcast(f.tid, f.session.nativeUserEcho("sealed wake", null, submittedUuid));
		drainNextTicks();
		assert(td.status == TaskStatus.active && sleeper.database.loadConditionWaits().length == 0);
		assert(sleeper.notices == ["cancelled_by_message marker previous output"]);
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
