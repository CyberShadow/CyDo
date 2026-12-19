module cydo.server.outbox;

import std.algorithm : any, canFind, filter, map;
import std.array : array, join, replace;
import std.logger : errorf;
import std.string : strip, stripLeft, stripRight;
import std.typecons : nullable;

import cydo.foundation.json : JSONFragment, toJson;
import ae.utils.promise : Promise, reject, resolve;

import cydo.agent.session : AgentSession, InputState, SubmissionOutcome;
import cydo.domain.storage.persistence : OutboxItem, Persistence;
import cydo.domain.task_types.definition : UserEntryPointDef;
import cydo.domain.tasks.model : TaskData, TurnClaim, TurnPurpose;
import cydo.protocol : CydoMeta, ContentBlock, DraftImageList, DraftOperation, DraftUpdatedMessage, TaskStatus,
	WsMessage;
import cydo.server.draft_images : draftImageSubmissionBlock, validDraftId;
import cydo.server.task_prompts : TaskPrompts;
import cydo.workflow.sessions.task_runner : TaskSessionRunner;
import cydo.workflow.workspace.worktree_allocator : WorktreePreparationFailure;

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
	TaskData* delegate(int tid) lookup;
	void delegate(void delegate()) nextTick;
	string delegate(int tid) refusal;
	TaskSessionRunner delegate() runner;
	void delegate(int tid) bindTaskAgent;
	void delegate(int tid) materialize;
	void delegate(int tid) resumeGranted;
	SubmissionOutcome delegate(int tid, scope void delegate()) prepareLaunchPrompt;
	const(UserEntryPointDef)* delegate(TaskData* task) entryPoint;
	TaskPrompts delegate() prompts;
	Promise!SubmissionOutcome delegate(int tid, AgentSession owner, TurnClaim claim,
		const(ContentBlock)[] content, const(ContentBlock)[] broadcastContent, const(CydoMeta)[] meta,
		string nonce, bool isContextBootstrap, void delegate(TaskData*) accepted,
		void delegate() releaseSessionStart) send;
	bool delegate(int tid, bool resumeWait) activateRunningTurn;
	void delegate(int tid, string text) titleAcceptedSubmission;
	void delegate(int tid) publishTask;
	void delegate(int tid, void delegate()) afterSubmissionHistory;
	bool delegate(const(TaskData)* task) reopensForUser;
	void delegate(Exception) failFast;
	Promise!SubmissionOutcome delegate(int tid, string itemId, ContentBlock[] blocks) sendRoute;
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
			|| !validDraftId(request.item_id) || request.item_id in task.drainedOutboxIds
			|| host.persistence.hasOutboxItem(request.item_id)
			|| request.image_ids.any!(id => !composerImages.any!(image => image.id == id)))
			return "draft_conflict";
		if (!request.text.strip.length && !request.image_ids.length)
			return "validation";

		auto images = composerImages.filter!(image => request.image_ids.canFind(image.id)).array.dup;
		auto remaining = composerImages.filter!(image => !request.image_ids.canFind(image.id)).array;
		long seq;
		host.persistence.transaction({
			seq = host.persistence.insertOutboxItem(task.tid, request.item_id, request.text);
			foreach (image; images)
				host.persistence.sealDraftImage(task.tid, image.id, seq);
			host.persistence.writeDraft(task.tid, request.composer);
		});
		task.mutateOutbox((ref queued, ref sending) {
			queued ~= OutboxItem(request.item_id, request.text, images, seq);
		});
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
			task.mutateOutbox((ref queued, ref sending) {
				queued = queued[0 .. index] ~ queued[index + 1 .. $];
			});
			publish(task, DraftOperation.recall, request.correlation_id, prefix);
			return null;
		}
		return request.item_id in task.drainedOutboxIds ? "already_sent" : "already_returned";
	}

	void returnAll(ref TaskData task, string reason, bool startup = false)
	{
		returnOutbox(task, reason, includeSending: true, startup: startup);
	}

	private void returnOutbox(ref TaskData task, string reason, bool includeSending, bool startup = false)
	{
		const returnSending = includeSending && !task.sending.isNull && !task.sendingReceiptAccepted;
		auto items = returnSending ? [task.sending.get] ~ task.outbox : task.outbox;
		if (!items.length)
			return;
		auto prefix = items.map!(item => normalizeNewlines(item.text).strip)
			.filter!(text => text.length).join("\n\n");
		returnItems(task, items, prefix, startup ? "startup-return" : "return");
		task.mutateOutbox((ref queued, ref sending) {
			if (returnSending)
				sending.nullify();
			queued = null;
		});
		if (!startup)
			publish(task, DraftOperation.returned, null, prefix, reason);
		host.diagnostic(task.tid, "Message returned to the composer", reason, !startup);
		if (!startup)
			schedule(task.tid);
	}

	private enum Phase { stopped, starting, open, ending }

	private struct Observation
	{
		Phase phase;
		AgentSession session;
	}

	private Observation observe(ref TaskData task, bool removingSession = false)
	{
		auto lifecycle = &task.outboxLifecycle;
		auto runner = host.runner();
		auto session = runner.sessionForTask(task.tid);
		if (session is null)
		{
			lifecycle.owned = lifecycle.ending = null;
			return Observation(lifecycle.starting || task.processQueue.alivePending
				? Phase.starting : Phase.stopped);
		}

		if (lifecycle.owned !is session)
			lifecycle.owned = null;
		const open = !removingSession && runner.canWrite(task.tid, session)
			&& !task.turns.endRequested && !task.sessionKilled;
		if (lifecycle.ending !is session && !open)
		{
			lifecycle.ending = session;
			cancelQueuedForStop(task);
		}
		return Observation(lifecycle.ending is session ? Phase.ending : Phase.open, session);
	}

	void beforeSeal(ref TaskData task)
	{
		observe(task);
	}

	private void cancelQueuedForStop(ref TaskData task)
	{
		++task.outboxLifecycle.stopEpoch;
		returnOutbox(task, "The agent stopped", includeSending: false);
	}

	void stopRequested(int tid)
	{
		if (auto task = host.lookup(tid))
			cancelQueuedForStop(*task);
	}

	void sessionRemoving(int tid)
	{
		if (auto task = host.lookup(tid))
			observe(*task, removingSession: true);
	}

	void launchFailed(int tid, string reason)
	{
		if (auto task = host.lookup(tid))
			returnAll(*task, reason);
	}

	void lifecycleChanged(int tid)
	{
		auto task = host.lookup(tid);
		if (task is null || (!task.outbox.length && task.sending.isNull && task.outboxLifecycle.owned is null
			&& task.outboxLifecycle.ending is null))
			return;
		observe(*task);
		if (task.outbox.length || task.outboxLifecycle.owned !is null)
			schedule(tid);
	}

	private void finishAcceptedSending(ref TaskData task)
	{
		assert(task.sendingReceiptAccepted);
		task.sendingReceiptAccepted = false;
		task.mutateOutbox((ref queued, ref sending) { sending.nullify(); });
		publish(task, DraftOperation.sent, null);
		schedule(task.tid);
	}

	void schedule(int tid)
	{
		auto task = host.lookup(tid);
		if (task is null || task.outboxLifecycle.scheduled)
			return;
		task.outboxLifecycle.scheduled = true;
		host.nextTick({
			if (auto current = host.lookup(tid))
			{
				current.outboxLifecycle.scheduled = false;
				pump(*current);
			}
		});
	}

	private void pump(ref TaskData task)
	{
		const tid = task.tid;
		if (task.resource.isVirtual)
		{
			if (!task.sending.isNull || !task.outbox.length)
				return;
			if (auto reason = host.refusal(tid))
				return returnAll(task, reason);
			drain(task, null).except(host.failFast).ignoreResult();
			return;
		}

		auto observation = observe(task);
		if (!task.sending.isNull)
			return;
		final switch (observation.phase)
		{
		case Phase.ending, Phase.starting:
			return;
		case Phase.stopped:
			if (!task.outbox.length)
				return;
			if (auto reason = host.refusal(tid))
			{
				returnAll(task, reason);
				return;
			}
			start(tid, task);
			return;
		case Phase.open:
			auto session = observation.session;
			if (!task.outbox.length)
			{
				if (task.outboxLifecycle.owned is session
					&& (!task.firstSubmissionAccepted || task.status == TaskStatus.sleeping)
					&& !task.turns.submissionPending
					&& !host.runner().sessionBinding(tid).promptSubmitted)
					host.runner().requestDead(tid).ignoreResult();
				return;
			}
			if (auto reason = host.refusal(tid))
			{
				returnAll(task, reason);
				return;
			}
			if (session.inputState != InputState.ready || task.outboxLifecycle.wakePending)
				return;
			task.outboxLifecycle.wakePending = true;
			host.runner().wakeSession(tid, target => grantDrain(tid, target), onRejected: (Exception error) {
				if (auto current = host.lookup(tid))
				{
					current.outboxLifecycle.wakePending = false;
					auto observed = observe(*current);
					if (observed.phase == Phase.open && observed.session is session)
						returnAll(*current, error.msg);
				}
			}, owner: session, userReopen: true).ignoreResult();
		}
	}

	private void start(int tid, ref TaskData task)
	{
		task.outboxLifecycle.starting = true;
		const stopEpoch = task.outboxLifecycle.stopEpoch;
		startForOutbox(tid, {
			if (auto current = host.lookup(tid))
			{
				auto observed = observe(*current);
				if (!current.firstSubmissionAccepted || current.status == TaskStatus.sleeping)
					current.outboxLifecycle.owned = observed.session;
				schedule(tid);
			}
		}).then({
			if (auto current = host.lookup(tid))
			{
				current.outboxLifecycle.starting = false;
				schedule(tid);
			}
		}, (Exception error) {
			if (auto current = host.lookup(tid))
			{
				current.outboxLifecycle.starting = false;
				observe(*current);
				if (current.outboxLifecycle.stopEpoch == stopEpoch)
					returnAll(*current, error.msg);
				else
					schedule(tid);
			}
		}).ignoreResult();
	}

	private Promise!void grantDrain(int tid, AgentSession target)
	{
		auto task = host.lookup(tid);
		assert(task !is null);
		task.outboxLifecycle.wakePending = false;
		auto observation = observe(*task);
		if (!task.outbox.length || !task.sending.isNull || observation.phase != Phase.open
			|| observation.session !is target || target.inputState != InputState.ready)
		{
			schedule(tid);
			return resolve();
		}
		if (auto reason = host.refusal(tid))
		{
			returnAll(*task, reason);
			return resolve();
		}
		if (task.outbox[0].images.length)
			if (auto reason = target.imageInputRefusal)
			{
				returnAll(*task, reason);
				return resolve();
			}
		// Delivery refusals are SubmissionOutcomes. A rejected drain promise
		// is an unexpected failure, such as a failure to publish its receipt.
		return drain(*task, target).except(host.failFast);
	}

	private Promise!void drain(ref TaskData task, AgentSession target)
	{
		const tid = task.tid;
		auto item = task.outbox[0];
		task.mutateOutbox((ref queued, ref sending) {
			sending = nullable(queued[0]);
			queued = queued[1 .. $];
		});
		task.drainedOutboxIds[item.id] = true;
		publish(task, DraftOperation.drain, null);
		return submitOutboxItem(tid, target, item).then((SubmissionOutcome outcome) {
			auto current = host.lookup(tid);
			if (current is null)
				return;
			if (outcome.rejection !is null)
			{
				returnAll(*current, outcome.rejection.msg);
				return;
			}

			host.persistence.consumeOutboxItem(item.seq);
			current.sendingReceiptAccepted = true;
			host.afterSubmissionHistory(tid, {
				if (auto task = host.lookup(tid))
					if (!task.sending.isNull && task.sending.get.id == item.id)
						finishAcceptedSending(*task);
			});
		});
	}

	private Promise!void startForOutbox(int tid, void delegate() onGrant)
	{
		auto task = host.lookup(tid);
		const resume = task.firstSubmissionAccepted;
		try
		{
			if (!resume)
				host.bindTaskAgent(tid);
			else if (!task.agentSessionId.length)
				throw new Exception("This task has no saved session to resume");
			host.runner().preflightRetryableTaskLaunch(tid);
			if (!resume)
			{
				if (!task.overrides.prompt_template.isNull)
					host.prompts().validateFirstMessageOverride(task);
				host.materialize(tid);
			}
		}
		catch (Exception failure)
		{
			host.runner().reportLaunchFailure(tid, failure);
			return reject!void(failure);
		}
		return host.runner().startTask(tid, {
			if (auto current = host.lookup(tid))
				if (resume && current.status != TaskStatus.sleeping)
					host.resumeGranted(tid);
			onGrant();
		}, userReopen: true, allowSleeping: true);
	}

	private Promise!SubmissionOutcome submitOutboxItem(int tid, AgentSession owner, const OutboxItem item)
	{
		auto task = host.lookup(tid);
		ContentBlock[] blocks;
		if (item.text.length)
			blocks ~= ContentBlock("text", item.text);
		foreach (image; item.images)
		{
			auto stored = host.persistence.loadDraftImage(tid, image.id).get;
			blocks ~= draftImageSubmissionBlock(stored.meta, stored.data);
		}
		if (task.resource.isVirtual)
			return host.sendRoute(tid, item.id, blocks);

		auto prepared = prepareUserPrompt(task, blocks, item.text, materialize: false);
		if (prepared.outcome.rejection !is null)
			return resolve(prepared.outcome);
		auto claim = host.runner().claimTurn(tid, TurnPurpose.mainWork);
		claim.bindPurpose(host.reopensForUser(task) ? TurnPurpose.userWork : TurnPurpose.mainWork);
		prepared.beginDispatch(task, blocks);
		return host.send(tid, owner, claim, prepared.message, blocks, prepared.meta, item.id,
			prepared.meta.length > 0, accepted => commitAcceptedUserMessage(accepted, item.text, owner),
			() => prepared.releaseSessionStart()).then((SubmissionOutcome outcome) {
			host.runner().settleClaim(tid, claim, outcome);
			return outcome;
		});
	}

	struct PreparedSubmission
	{
		ContentBlock[] message;
		CydoMeta[] meta;
		SubmissionOutcome outcome;
		private TaskData* sessionStartOwner;

		bool ownsSessionStart() const { return sessionStartOwner !is null; }

		void beginDispatch(TaskData* task, ContentBlock[] blocks)
		{
			// Validate prompts before launching, then claim framing in FIFO write order.
			// A follow-up already dispatched when the agent rejects the bootstrap may start without framing.
			if (task.claimSessionStart())
				sessionStartOwner = task;
			else
			{
				message = blocks;
				meta = null;
			}
		}

		void releaseSessionStart()
		{
			if (ownsSessionStart)
				sessionStartOwner.releaseSessionStart();
		}
	}

	PreparedSubmission prepareUserPrompt(TaskData* td, ContentBlock[] blocks, string textContent,
		bool materialize = true)
	{
		auto prepared = PreparedSubmission(message: blocks);
		if (td.firstSubmissionAccepted)
			return prepared;
		const tid = td.tid;
		try
			prepared.outcome = host.prepareLaunchPrompt(tid, {
				string entryPointTemplate;
				if (td.entryPoint.length > 0)
				{
					auto ep = host.entryPoint(td);
					if (ep !is null)
						entryPointTemplate = ep.prompt_template;
				}
				host.prompts().renderSessionStartMessage(td, blocks, textContent, entryPointTemplate,
					prepared.message, prepared.meta);
			});
		catch (Exception e)
		{
			errorf("Failed to prepare prompt for task %d: %s", tid, e.toString());
			prepared.outcome = SubmissionOutcome(e);
		}
		if (prepared.outcome.rejection is null && materialize)
		{
			try
				host.materialize(tid);
			catch (WorktreePreparationFailure e)
				prepared.outcome = SubmissionOutcome(e);
		}
		return prepared;
	}

	private void commitAcceptedUserMessage(TaskData* accepted, string textContent, AgentSession outboxOwner)
	{
		const tid = accepted.tid;
		recordAcceptedDescription(accepted, textContent, outboxOwner);
		// A waiting task resumes when a tool result is delivered or
		// assistant work is observed.
		host.activateRunningTurn(tid, false);
		host.titleAcceptedSubmission(tid, textContent);
	}

	void recordAcceptedDescription(TaskData* task, string text, AgentSession outboxOwner = null)
	{
		if (!task.firstSubmissionAccepted)
			recordFirstSubmission(task, task.description.length == 0 ? text : task.description, outboxOwner);
		else if (task.description.length == 0 && text.length > 0)
		{
			host.persistence.setDescription(task.tid, text);
			task.description = text;
		}
	}

	void recordFirstSubmission(TaskData* task, string description, AgentSession outboxOwner = null)
	{
		const tid = task.tid;
		if (!task.agentSessionId.length)
		{
			if (outboxOwner is null)
				task.agentSessionId = host.runner().confirmedNativeSessionId(tid);
			else if (auto binding = host.runner().liveHistoryBinding(tid, outboxOwner))
				task.agentSessionId = binding.sessionId;
		}
		if (!task.agentSessionId.length)
			task.nativeIdOnStartOwner = outboxOwner;
		const promote = outboxOwner !is null || task.status == TaskStatus.pending || task.status == TaskStatus.failed;
		const status = promote ? TaskStatus.active : task.status;
		host.persistence.recordFirstSubmission(tid, description, task.agentSessionId, cast(string) status);
		task.description = description;
		task.firstSubmissionAccepted = true;
		if (task.status != status)
		{
			task.status = status;
			host.publishTask(tid);
		}
	}

	private void returnItems(ref TaskData task, const(OutboxItem)[] items, string prefix, string site)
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
			draft_images: nullable(DraftImageList(task.draftImages.dup, host.persistence.draftImageSequence())),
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

unittest
{
	import std.json : parseJSON;
	import std.uni : isWhite;
	import std.utf : toUTF8;

	const table = parseJSON(import("composer-whitespace.json"));
	dchar[] white;
	foreach (dchar cp; 0 .. 0x110000)
		if (cp.isWhite)
			white ~= cp;
	assert(white == table["white"].array.map!(cp => cast(dchar) cp.integer).array);
	foreach (value; table["white"].array)
	{
		auto space = [cast(dchar) value.integer].toUTF8;
		assert(prepend("prefix" ~ space, space ~ "tail") == "prefix\n\ntail");
		assert((space ~ "item" ~ space).strip == "item");
	}
	foreach (value; table["nonwhite"].array)
	{
		auto scalar = [cast(dchar) value.integer].toUTF8;
		assert(prepend("prefix" ~ scalar, scalar ~ "tail") ==
			"prefix" ~ scalar ~ "\n\n" ~ scalar ~ "tail");
	}
}
