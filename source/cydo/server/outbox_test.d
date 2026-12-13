module cydo.server.outbox_test;

version (unittest):

import std.algorithm : find;
import std.typecons : nullable;
import std.json : JSONType, parseJSON;

import ae.net.http.websocket : WebSocketAdapter;
import cydo.foundation.json : JSONFragment, jsonParse;

import cydo.domain.storage.persistence : Durability, Persistence;
import cydo.domain.tasks.model : TaskData;
import cydo.foundation.testing : TestDir;
import cydo.protocol : DraftImage, DraftUpdatedMessage, OutboxEntry, OutboxItemState, WsMessage;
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

	this(string path)
	{
		store = Persistence(path, Durability.fast);
		reader = Persistence(path, Durability.fast);
		task = TaskData(store.createTask(), "", "");
		outbox = new Outbox(OutboxHost(&store, &recordUpdate,
			(int tid, string subject, string reason, bool publish) {
				assert(publish);
				assert(tid == task.tid);
				assert(subject == "Message returned to the composer");
				diagnostics ~= reason;
			}));
	}

	void addImage(DraftImage image)
	{
		store.addDraftImage(task.tid, image.id, image.name, image.media_type, [1]);
		task.draftImages ~= image;
	}

	WsMessage request(string id, string text, string composer = "", string[] images = null)
	{
		return WsMessage(type: "seal_draft", tid: task.tid, correlation_id: "seal-request",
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
		fixture.request(secondId, " \n ", "overwrite")) == "validation");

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
	assert(fixture.diagnostics == ["agent stopped"]);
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
		finishTaskWrite: (WebSocketAdapter, WsMessage request, string error) {
			assert(request.correlation_id == "stale");
			errors ~= error;
		},
	));
	sync.setDraft(null, WsMessage(type: "set_draft", tid: fixture.task.tid,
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

	fixture.task = TaskData(fixture.store.createTask(), "", "");
	assert(fixture.outbox.seal(fixture.task, fixture.request(firstId, "reused")) is null);
}
