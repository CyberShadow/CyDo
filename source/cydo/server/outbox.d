module cydo.server.outbox;

import std.algorithm : any, canFind, filter, map;
import std.array : array, join, replace;
import std.string : strip, stripLeft, stripRight;
import std.typecons : nullable;

import cydo.foundation.json : JSONFragment, toJson;

import cydo.domain.storage.persistence : OutboxItem, Persistence;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : DraftImageList, DraftOperation, DraftUpdatedMessage, WsMessage;
import cydo.workflow.history.pipeline : HistoryEventPipeline;
import cydo.server.draft_images : validDraftId;

package(cydo):

void restorePersistedTasks(scope void delegate() load, scope void delegate() prepareResume,
	scope void delegate() resume)
{
	load();
	prepareResume();
	resume();
}

struct OutboxHost
{
	Persistence* persistence;
	void delegate(string payload) broadcast;
	void delegate(int tid, string subject, string body, bool publish) diagnostic;
}

final class Outbox
{
	private OutboxHost host;

	this(OutboxHost host)
	{
		this.host = host;
	}

	string seal(ref TaskData task, WsMessage request)
	{
		auto composerImages = task.draftImages;
		if (request.base_rev.isNull || request.base_rev.get != task.draftRev
			|| !validDraftId(request.item_id) || host.persistence.hasOutboxItem(request.item_id)
			|| request.image_ids.any!(id => !composerImages.any!(image => image.id == id)))
			return "draft_conflict";
		if (!request.text.strip.length && !request.image_ids.length)
			return "validation";

		auto images = composerImages.filter!(image => request.image_ids.canFind(image.id)).array;
		auto remaining = composerImages.filter!(image => !request.image_ids.canFind(image.id)).array;
		long seq;
		host.persistence.transaction({
			seq = host.persistence.insertOutboxItem(task.tid, request.item_id, request.text);
			foreach (image; images)
				host.persistence.sealDraftImage(task.tid, image.id, seq);
			host.persistence.writeDraft(task.tid, request.composer);
		});
		task.outbox ~= OutboxItem(request.item_id, request.text, images, seq);
		task.draftImages = remaining;
		task.updateComposer(request.composer, "seal");
		publish(task, DraftOperation.seal, request.correlation_id);
		return null;
	}

	string recall(ref TaskData task, WsMessage request)
	{
		foreach (index, item; task.outbox)
		{
			if (item.id != request.item_id)
				continue;
			auto prefix = normalizeNewlines(item.text);
			returnItems(task, [item], prefix, "recall");
			task.outbox = task.outbox[0 .. index] ~ task.outbox[index + 1 .. $];
			publish(task, DraftOperation.recall, request.correlation_id, prefix);
			return null;
		}
		return "already_returned";
	}

	void returnAll(ref TaskData task, string reason, bool startup = false)
	{
		if (!task.outbox.length)
			return;
		auto prefix = task.outbox.map!(item => normalizeNewlines(item.text).strip)
			.filter!(text => text.length).join("\n\n");
		returnItems(task, task.outbox, prefix, startup ? "startup-return" : "return");
		task.outbox = null;
		if (!startup)
			publish(task, DraftOperation.returned, null, prefix, reason);
		host.diagnostic(task.tid, "Message returned to the composer", reason, !startup);
	}

	void recoverFailedCopilotSubmission(TaskData* task, string nonce, HistoryEventPipeline historyPipeline)
	{
		import std.datetime : Clock;
		import ae.utils.time.types : AbsTime;

		import cydo.protocol : TranslatedEvent, UserMessageConsumedEvent;

		assert(task && nonce.length);
		const tid = task.tid;
		const browser = task.consumeAppServerAcceptedCorrelation(nonce, task.history.generation);
		assert(browser);
		auto text = task.takeCopilotBrowserSubmission(nonce).text;
		// Cancelled removes the accepted bubble because it never entered the conversation.
		auto event = UserMessageConsumedEvent(uuid: nonce, consumed_as: "cancelled", correlation_id: nonce);
		historyPipeline.appendAndBroadcastTaskEvent(tid,
			TranslatedEvent(toJson(event), null, AbsTime(Clock.currStdTime)));

		task.updateComposer(mergeRecoveredSubmissionDraft(task.draft, text), "recovery");
		host.persistence.writeDraft(tid, task.draft);
		publish(*task, DraftOperation.set, null);
	}

	private static string mergeRecoveredSubmissionDraft(string current, string text)
	{
		// Match the browser's recovery merge in useSessionManager.ts.
		return current.length ? current ~ "\n\n" ~ text : text;
	}

	private void returnItems(ref TaskData task, OutboxItem[] items, string prefix, string site)
	{
		auto text = prepend(prefix, task.draft);
		host.persistence.transaction({
			foreach (item; items)
				host.persistence.returnOutboxItem(item.seq);
			host.persistence.writeDraft(task.tid, text);
		});
		task.draftImages = host.persistence.loadComposerImages(task.tid);
		task.updateComposer(text, site);
	}

	private void publish(ref TaskData task, DraftOperation op, string correlation,
		string prefix = null, string reason = null)
	{
		auto message = DraftUpdatedMessage(tid: task.tid, rev: task.draftRev,
			op: JSONFragment(toJson(cast(string) op)),
			text: task.draft, reason: reason, outbox: nullable(task.outboxEntries()),
			draft_images: nullable(DraftImageList(task.draftImages, host.persistence.draftImageSequence())),
			correlation_id: correlation);
		if (op == DraftOperation.recall || op == DraftOperation.returned)
			message.prefix = prefix.strip.length ? prefix : "";
		host.broadcast(toJson(message));
	}
}

private string normalizeNewlines(string text)
{
	return text.replace("\r\n", "\n");
}

private string prepend(string prefix, string composer)
{
	composer = normalizeNewlines(composer);
	if (!prefix.strip.length)
		return composer;
	if (!composer.strip.length)
		return prefix;
	return prefix.stripRight ~ "\n\n" ~ composer.stripLeft;
}
