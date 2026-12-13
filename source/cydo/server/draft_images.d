module cydo.server.draft_images;

import std.algorithm : canFind, filter;
import std.array : array;
import std.base64 : Base64;
import std.uuid : UUIDParsingException, parseUUID;

import ae.net.http.common : HttpStatusCode;
import cydo.foundation.json : toJson;
import ae.utils.promise.await : async, await;

import cydo.domain.storage.persistence : Persistence;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : ContentBlock, DraftImage, DraftImageList, DraftImagesUpdatedMessage;
import cydo.runtime.image.converter : HeicConverter, maxHeicInputBytes;
import cydo.runtime.image.heif : sniffImageMediaType;

import cydo.web.transport : DraftImageUploadReady, DraftImageUploadResult;

package(cydo):

enum maxDraftImageBytes = maxHeicInputBytes;

ContentBlock draftImageSubmissionBlock(DraftImage image, const(ubyte)[] bytes)
{
	return ContentBlock(type: "image", data: Base64.encode(bytes), media_type: image.media_type);
}

bool validDraftId(string id)
{
	try
	{
		auto range = id;
		auto uuid = parseUUID(range);
		return !uuid.empty && uuid.toString() == id;
	}
	catch (UUIDParsingException)
		return false;
}

final class DraftImageService
{
	private Persistence* persistence;
	private long sequence_;
	private TaskData* delegate(int tid) lookupTask;
	private bool delegate(ref TaskData) canWriteDraft;
	private void delegate(string payload) broadcast;

	this(Persistence* persistence, TaskData* delegate(int) lookupTask,
		bool delegate(ref TaskData) canWriteDraft, void delegate(string) broadcast)
	{
		this.persistence = persistence;
		sequence_ = persistence.draftImageSequence();
		this.lookupTask = lookupTask;
		this.canWriteDraft = canWriteDraft;
		this.broadcast = broadcast;
	}

	long sequence() { return sequence_; }

	void upload(int tid, string id, string name, string mediaType, immutable(ubyte)[] bytes,
		HeicConverter converter, DraftImageUploadReady ready)
	{
		if (!validDraftId(id) || name.length == 0)
			return ready(DraftImageUploadResult(HttpStatusCode.BadRequest, "Expected an image UUID and filename"));
		auto task = lookupTask(tid);
		if (task is null)
			return ready(DraftImageUploadResult(HttpStatusCode.NotFound, "Task not found"));
		if (!canWriteDraft(*task))
			return ready(forbiddenUpload());
		if (bytes.length > maxDraftImageBytes)
			return ready(DraftImageUploadResult(HttpStatusCode.RequestEntityTooLarge, "Image exceeds 32 MiB"));

		auto sniffed = sniffImageMediaType(bytes);
		if (sniffed is null || (sniffed != mediaType && !(sniffed == "image/heic" && mediaType == "image/heif")))
			return ready(DraftImageUploadResult(HttpStatusCode.UnsupportedMediaType, "Image does not match a supported media type"));

		auto image = DraftImage(id, name, sniffed);
		if (sniffed != "image/heic")
			return ready(store(*task, image, bytes));

		convertAndStore(tid, image, bytes, converter, ready);
	}

	auto load(int tid, string id)
	{
		return persistence.loadDraftImage(tid, id);
	}

	auto loadComposerImage(int tid, string id)
	{
		return persistence.loadComposerImage(tid, id);
	}

	void remove(ref TaskData task, const string[] ids)
	{
		auto remaining = task.draftImages.filter!(image => !ids.canFind(image.id)).array;
		if (remaining.length == task.draftImages.length)
			return;
		persistence.removeDraftImages(task.tid, ids);
		task.draftImages = remaining;
		broadcastImages(task);
	}

	private void convertAndStore(int tid, DraftImage image, immutable(ubyte)[] bytes,
		HeicConverter converter, DraftImageUploadReady ready)
	{
		auto status = converter.status;
		if (!status.available)
			return ready(DraftImageUploadResult(HttpStatusCode.UnprocessableContent,
				"HEIC conversion is unavailable on this server: " ~ status.reason));

		async({
			immutable(ubyte)[] jpeg;
			try
				jpeg = converter.toJpeg(bytes).await();
			catch (Exception e)
				return DraftImageUploadResult(HttpStatusCode.UnprocessableContent, e.msg);
			image.media_type = "image/jpeg";
			auto task = lookupTask(tid);
			if (task is null)
				return DraftImageUploadResult(HttpStatusCode.NotFound, "Task not found");
			if (!canWriteDraft(*task))
				return forbiddenUpload();
			return store(*task, image, jpeg);
		}).then(ready).ignoreResult();
	}

	private static DraftImageUploadResult forbiddenUpload()
	{
		return DraftImageUploadResult(HttpStatusCode.Forbidden, "This task does not support draft images");
	}

	private DraftImageUploadResult store(ref TaskData task, DraftImage image, const(ubyte)[] bytes)
	{
		if (persistence.hasDraftImage(task.tid, image.id))
			return DraftImageUploadResult(HttpStatusCode.Conflict, "Image id already exists");

		sequence_ = persistence.addDraftImage(task.tid, image.id, image.name, image.media_type, bytes);
		task.draftImages ~= image;
		broadcastImages(task);
		return DraftImageUploadResult(HttpStatusCode.OK, null, image, sequence_);
	}

	private void broadcastImages(ref TaskData task)
	{
		broadcast(toJson(DraftImagesUpdatedMessage(tid: task.tid,
			draft_images: DraftImageList(task.draftImages, sequence_))));
	}
}

version (unittest)
{
	import ae.utils.promise : Promise;
	import cydo.runtime.image.converter : HeicConversionStatus;

	private final class GatedFakeConverter : HeicConverter
	{
		immutable(ubyte)[][] inputs;
		Promise!(immutable(ubyte)[])[] gates;

		override @property HeicConversionStatus status()
		{
			return HeicConversionStatus(true);
		}

		override void retire() {}

		override Promise!(immutable(ubyte)[]) toJpeg(immutable(ubyte)[] input)
		{
			inputs ~= input;
			auto gate = new Promise!(immutable(ubyte)[]);
			gates ~= gate;
			return gate;
		}
	}

	// The brand box is sufficient for upload validation. The fake supplies the JPEG.
	enum testHeicBytes = "\x00\x00\x00\x10ftypheic\x00\x00\x00\x00";
	enum testJpegBytes = cast(immutable(ubyte)[]) "\xff\xd8\xff\xd9";
}

version (unittest) private final class DraftImageTestFixture
{
	import cydo.domain.storage.persistence : Durability;

	enum id = "46bb1404-49e1-4d81-9830-d43879aa48cc";
	enum png = cast(immutable(ubyte)[]) "\x89PNG\r\n\x1a\n";
	enum heic = cast(immutable(ubyte)[]) testHeicBytes;

	Persistence persistence;
	TaskData task;
	DraftImageService service;
	GatedFakeConverter converter;
	string[] broadcasts;
	DraftImageUploadResult[] results;
	bool canWriteDraft = true;

	this()
	{
		persistence = Persistence(":memory:", Durability.fast);
		task.tid = persistence.createTask();
		converter = new GatedFakeConverter;
		service = new DraftImageService(&persistence,
			(int tid) => tid == task.tid ? &task : null,
			(ref TaskData) => canWriteDraft,
			(string payload) { broadcasts ~= payload; });
	}

	void upload(string name, string mediaType, immutable(ubyte)[] bytes)
	{
		service.upload(task.tid, id, name, mediaType, bytes, converter,
			(DraftImageUploadResult result) { results ~= result; });
	}
}

@("Draft image upload rejects mismatched and unrecognized bytes")
unittest
{
	foreach (bytes; [DraftImageTestFixture.png, cast(immutable(ubyte)[]) "garbage"])
	{
		auto fixture = new DraftImageTestFixture;
		fixture.upload("photo.jpg", "image/jpeg", bytes);
		assert(fixture.results.length == 1);
		assert(fixture.results[0].status == HttpStatusCode.UnsupportedMediaType);
		assert(fixture.service.load(fixture.task.tid, fixture.id).isNull);
		assert(fixture.broadcasts.length == 0);
	}
}

@("Draft image upload rejects bodies over 32 MiB")
unittest
{
	auto fixture = new DraftImageTestFixture;
	auto bytes = new ubyte[32 * 1024 * 1024 + 1];
	bytes[0 .. fixture.png.length] = fixture.png;
	fixture.upload("large.png", "image/png", cast(immutable) bytes);
	assert(fixture.results.length == 1);
	assert(fixture.results[0].status == HttpStatusCode.RequestEntityTooLarge);
	assert(fixture.service.load(fixture.task.tid, fixture.id).isNull);
}

@("Draft image upload stores converted JPEG bytes with the original HEIC filename")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto fixture = new DraftImageTestFixture;
	fixture.upload("Original photo.heic", "image/heic", fixture.heic);
	drainNextTicks();
	assert(fixture.converter.inputs == [fixture.heic]);
	assert(fixture.results.length == 0);
	fixture.converter.gates[0].fulfill(testJpegBytes);
	drainNextTicks();

	auto expected = DraftImage(fixture.id, "Original photo.heic", "image/jpeg");
	assert(fixture.results.length == 1 && fixture.results[0].status == HttpStatusCode.OK);
	assert(fixture.results[0].image == expected);
	auto stored = fixture.service.load(fixture.task.tid, fixture.id);
	assert(!stored.isNull && stored.get.meta == expected && stored.get.data == testJpegBytes);
}

@("Draft image upload fails if its task is deleted during conversion")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto fixture = new DraftImageTestFixture;
	const tid = fixture.task.tid;
	fixture.upload("photo.heic", "image/heif", fixture.heic);
	drainNextTicks();
	assert(fixture.converter.gates.length == 1 && fixture.results.length == 0);
	fixture.persistence.deleteTask(tid);
	fixture.task.tid = -1;
	fixture.converter.gates[0].fulfill(testJpegBytes);
	drainNextTicks();

	assert(fixture.results.length == 1 && fixture.results[0].status == HttpStatusCode.NotFound);
	assert(fixture.service.load(tid, fixture.id).isNull);
	assert(fixture.broadcasts.length == 0);
}

@("Draft image upload rechecks admission after HEIC conversion")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	auto fixture = new DraftImageTestFixture;
	fixture.upload("photo.heic", "image/heic", fixture.heic);
	drainNextTicks();
	assert(fixture.converter.gates.length == 1 && fixture.results.length == 0);

	fixture.canWriteDraft = false;
	fixture.converter.gates[0].fulfill(testJpegBytes);
	drainNextTicks();

	assert(fixture.results.length == 1 && fixture.results[0].status == HttpStatusCode.Forbidden);
	assert(fixture.service.load(fixture.task.tid, fixture.id).isNull);
	assert(fixture.task.draftImages.length == 0 && fixture.broadcasts.length == 0);
}

@("Successful draft image upload broadcasts the task's image metadata")
unittest
{
	import std.json : parseJSON;

	auto fixture = new DraftImageTestFixture;
	fixture.upload("photo.png", "image/png", fixture.png);

	assert(fixture.results.length == 1 && fixture.results[0].status == HttpStatusCode.OK);
	assert(fixture.broadcasts.length == 1);
	auto message = parseJSON(fixture.broadcasts[0]);
	assert(message["type"].str == "draft_images_updated");
	assert(message["tid"].integer == fixture.task.tid);
	auto list = message["draft_images"];
	const firstSeq = fixture.results[0].seq;
	assert(firstSeq == fixture.service.sequence && firstSeq == list["seq"].integer);
	assert(list["images"].array.length == 1);
	auto image = list["images"][0];
	assert(image["id"].str == fixture.id);
	assert(image["name"].str == "photo.png");
	assert(image["media_type"].str == "image/png");

	fixture.service.remove(fixture.task, [fixture.id]);
	auto removed = parseJSON(fixture.broadcasts[1])["draft_images"];
	assert(removed["images"].array.length == 0 && removed["seq"].integer == firstSeq);
	fixture.upload("second.png", "image/png", fixture.png);
	assert(fixture.results[1].seq > firstSeq);
}
