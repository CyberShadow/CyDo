module cydo.server.outbox;

import std.algorithm : any, canFind, filter, map;
import std.array : array, replace;
import std.logger : errorf;
import std.string : strip, stripLeft, stripRight;
import std.typecons : Nullable, nullable;

import cydo.foundation.json : JSONFragment, toJson;
import ae.utils.promise : Promise, reject, resolve;

import cydo.agent.resolver : TaskAgentUnavailable;
import cydo.agent.session : AgentSession, InputState, SessionSubmissionCancelled, SubmissionOutcome;
import cydo.domain.storage.persistence : OutboxItem, Persistence;
import cydo.domain.task_types.definition : UserEntryPointDef, WorktreeMode;
import cydo.domain.tasks.model : TaskData, TurnClaim, TurnPurpose;
import cydo.protocol : CydoMeta, ContentBlock, DraftImageList, DraftOperation, DraftUpdatedMessage, TaskStatus,
	TranslatedEvent, UserMessageConsumedEvent, WsMessage;
import cydo.server.draft_images : draftImageSubmissionBlock, validDraftId;
import cydo.server.session_steering : refusalText;
import cydo.server.task_prompts : TaskPrompts;
import cydo.workflow.sessions.task_runner : TaskAction, TaskRefusal, TaskSessionRunner;
import cydo.workflow.workspace.worktree_allocator : PreparationCancellation, PreparationCause,
	PreparationOutcome, PreparationRequest, WorktreeAllocator, WorktreePreparationFailure;

package(cydo):

void restorePersistedTasks(scope void delegate() load, scope void delegate() prepareResume,
	scope void delegate() resume)
{
	load();
	prepareResume();
	resume();
}

struct OutboxRefusal
{
	string reason;
	TaskRefusal admission;
}

struct OutboxHost
{
	Persistence* persistence;
	void delegate(string payload) broadcast;
	void delegate(int tid, string subject, string body, bool publish, string raw) diagnostic;
	TaskData* delegate(int tid) lookup;
	void delegate(void delegate()) nextTick;
	OutboxRefusal delegate(int tid) refusal;
	TaskSessionRunner delegate() runner;
	void delegate(int tid) bindTaskAgent;
	WorktreeAllocator delegate() allocator;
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
	void delegate(int tid, TaskAgentUnavailable) reportUnavailable;
	bool delegate() shuttingDown;
	void delegate(int tid, TranslatedEvent event) appendTaskEvent;
}

final class Outbox
{
	private OutboxHost host;

	this(OutboxHost host)
	{
		this.host = host;
	}

	version (unittest) package(cydo.server) void setBindTaskAgentForTest(void delegate(int) bindTaskAgent)
	{
		host.bindTaskAgent = bindTaskAgent;
	}

	string seal(ref TaskData task, WsMessage request)
	{
		auto composerImages = task.draftImages;
		if (request.base_rev.get != task.draftRev
			|| !validDraftId(request.item_id) || request.item_id in task.drainedOutboxIds
			|| host.persistence.hasOutboxItem(request.item_id)
			|| request.image_ids.any!(id => !composerImages.any!(image => image.id == id)))
			return "draft_conflict";
		if (!request.text.length && !request.image_ids.length)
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

	void returnUnadmitted(int tid, string uuid, string raw)
	{
		auto task = host.lookup(tid);
		if (task is null)
			return;
		auto submission = task.takeUnadmittedBrowserSubmission(uuid);
		if (submission.isNull)
			return;

		host.appendTaskEvent(tid, TranslatedEvent(toJson(UserMessageConsumedEvent(
			uuid: uuid, consumed_as: "cancelled", correlation_id: submission.get.nonce)), raw));
		auto prefix = normalizeNewlines(submission.get.text);
		enum reason = "Claude Code finished the command without adding the message to the conversation";
		returnItems(*task, [], prefix, "unadmitted-return");
		publish(*task, DraftOperation.returned, null, prefix, reason);
		host.diagnostic(tid, "Message returned to the composer", reason, true, raw);
	}

	void returnAll(ref TaskData task, string reason, bool startup = false)
	{
		returnOutbox(task, reason, includeSending: true, startup: startup);
	}

	private void returnOutbox(ref TaskData task, string reason, bool includeSending, bool startup = false,
		long throughSeq = long.max)
	{
		const returnSending = includeSending && !task.sending.isNull && !task.sendingReceiptAccepted;
		size_t count;
		foreach (ref item; task.outbox)
		{
			if (item.seq > throughSeq)
				break;
			++count;
		}
		auto queuedItems = task.outbox[0 .. count];
		auto items = returnSending ? [task.sending.get] ~ queuedItems : queuedItems;
		if (!items.length)
			return;
		auto prefix = returnedPrefix(items);
		returnItems(task, items, prefix, startup ? "startup-return" : "return");
		task.mutateOutbox((ref queued, ref sending) {
			if (returnSending)
				sending.nullify();
			queued = queued[count .. $];
		});
		if (!startup)
			publish(task, DraftOperation.returned, null, prefix, reason);
		host.diagnostic(task.tid, "Message returned to the composer", reason, !startup, null);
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

	private string admissionRefusal(int tid)
	{
		auto refusal = host.refusal(tid);
		if (refusal.admission.kind == TaskRefusal.Kind.unavailableAgent)
			host.reportUnavailable(tid, new TaskAgentUnavailable(refusal.admission.agentState, refusal.reason));
		return refusal.reason;
	}

	private static string archiveTransitionRefusal(const TaskData* task)
	{
		return task.archiving
			? refusalText(TaskRefusal(TaskRefusal.Kind.archiving), TaskAction.send, task.resource.isVirtual) : null;
	}

	private string drainRefusal(int tid)
	{
		if (auto reason = admissionRefusal(tid))
			return reason;
		return archiveTransitionRefusal(host.lookup(tid));
	}

	private void pump(ref TaskData task)
	{
		if (host.shuttingDown())
		{
			if (!task.outboxLifecycle.starting)
				returnOutbox(task, "CyDo is shutting down", includeSending: false);
			return;
		}
		const tid = task.tid;
		if (task.resource.isVirtual)
		{
			if (!task.sending.isNull || !task.outbox.length)
				return;
			if (auto reason = drainRefusal(tid))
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
			auto reason = admissionRefusal(tid);
			if (reason is null && preparationEntry(&task) is null)
				reason = archiveTransitionRefusal(&task);
			if (reason !is null)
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
			if (auto reason = drainRefusal(tid))
			{
				returnAll(task, reason);
				return;
			}
			if (session.inputState != InputState.ready || task.outboxLifecycle.wakePending
				|| host.runner().liveModelHoldsOutbox(tid))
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
		const accepted = task.firstSubmissionAccepted;
		const stopEpoch = task.outboxLifecycle.stopEpoch;
		const firstSeq = task.outbox[0].seq;
		const lastSeq = task.outbox[$ - 1].seq;

		void startupSettled(Exception error = null)
		{
			if (auto current = host.lookup(tid))
			{
				current.outboxLifecycle.starting = false;
				if (error !is null)
				{
					observe(*current);
					if (current.outboxLifecycle.stopEpoch == stopEpoch)
						returnAll(*current, error.msg);
				}
				schedule(tid);
			}
		}

		void launch()
		{
			host.runner().startTask(tid, {
				if (auto current = host.lookup(tid))
				{
					if (accepted && current.status != TaskStatus.sleeping)
						host.resumeGranted(tid);
					auto observed = observe(*current);
					if (!current.firstSubmissionAccepted || current.status == TaskStatus.sleeping)
						current.outboxLifecycle.owned = observed.session;
					schedule(tid);
				}
			}, userReopen: true, allowSleeping: true)
				.then(() => startupSettled(), &startupSettled).except(host.failFast).ignoreResult();
		}

		Exception preflightFailure;
		try
		{
			if (!accepted)
				host.bindTaskAgent(tid);
			host.runner().preflightRetryableTaskLaunch(tid);
			if (!accepted && !task.overrides.prompt_template.isNull)
				host.prompts().validateFirstMessageOverride(&task);
		}
		catch (Exception failure)
			preflightFailure = failure;
		if (preflightFailure !is null)
		{
			host.runner().reportLaunchFailure(tid, preflightFailure);
			startupSettled(preflightFailure);
			return;
		}

		Nullable!PreparationCancellation recalled(TaskData* current)
		{
			if (!current.outbox.length || current.outbox[0].seq != firstSeq)
				return nullable(PreparationCancellation(PreparationCause.recall, "The first sealed message was recalled"));
			return typeof(return).init;
		}

		void settle(PreparationOutcome outcome)
		{
			auto current = host.lookup(tid);
			assert(current !is null, "A reserved first-send task cannot disappear");
			final switch (outcome.kind)
			{
			case PreparationOutcome.Kind.prepared:
				launch();
				return;
			case PreparationOutcome.Kind.failed:
				host.runner().reportLaunchFailure(tid, outcome.failure);
				returnAll(*current, outcome.failure.msg);
				break;
			case PreparationOutcome.Kind.cancelled:
				final switch (outcome.cancellation.cause)
				{
				case PreparationCause.stop, PreparationCause.recall:
					break;
				case PreparationCause.shutdown:
					returnAll(*current, outcome.cancellation.reason);
					break;
				case PreparationCause.invalid:
					returnOutbox(*current, outcome.cancellation.reason, includeSending: true, throughSeq: lastSeq);
					break;
				case PreparationCause.resume, PreparationCause.hold:
					assert(false, "Unexpected cancellation of a first send");
				}
				break;
			}
			current.outboxLifecycle.starting = false;
			schedule(tid);
		}

		if (accepted || !materialize(tid, &recalled, &settle))
			launch();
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
		if (host.runner().liveModelHoldsOutbox(tid))
			return resolve();
		if (auto reason = drainRefusal(tid))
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

	Promise!SubmissionOutcome afterMaterialization(int tid, Promise!SubmissionOutcome delegate(bool materialized) start,
		SubmissionOutcome delegate(WorktreePreparationFailure) rejectStart)
	{
		auto result = new Promise!SubmissionOutcome;
		if (!materialize(tid, null, (PreparationOutcome outcome) {
			final switch (outcome.kind)
			{
			case PreparationOutcome.Kind.prepared:
				start(true).then(&result.fulfill, &result.reject).ignoreResult();
				break;
			case PreparationOutcome.Kind.failed:
				result.fulfill(rejectStart(outcome.failure));
				break;
			case PreparationOutcome.Kind.cancelled:
				result.fulfill(SubmissionOutcome(new SessionSubmissionCancelled(outcome.cancellation.reason)));
				break;
			}
		}))
		{
			if (auto reason = archiveTransitionRefusal(host.lookup(tid)))
				return resolve(SubmissionOutcome(new SessionSubmissionCancelled(reason)));
			return start(false);
		}
		return result;
	}

	private bool needsWorktree(const TaskData* task)
	{
		return !host.runner().taskAlive(task.tid) && !task.firstSubmissionAccepted && !task.agentBound
			&& (task.status == TaskStatus.pending || task.status == TaskStatus.failed)
			&& task.worktreeTid == 0 && task.entryPoint.length > 0;
	}

	private const(UserEntryPointDef)* preparationEntry(TaskData* task)
	{
		if (!needsWorktree(task))
			return null;
		auto entry = host.entryPoint(task);
		return entry !is null && entry.worktree != WorktreeMode.inherit ? entry : null;
	}

	private bool materialize(int tid, Nullable!PreparationCancellation delegate(TaskData*) extraStale,
		void delegate(PreparationOutcome) settle)
	{
		auto task = host.lookup(tid);
		auto entry = preparationEntry(task);
		if (entry is null)
			return false;

		const stopEpoch = task.outboxLifecycle.stopEpoch;
		const mode = entry.worktree;
		const targetType = entry.resolvedType();
		auto allocator = host.allocator();
		auto attempt = allocator.reserve(tid, {
			auto current = host.lookup(tid);
			assert(current !is null, "A reserved first-send task cannot disappear");
			alias Cause = PreparationCause;
			if (current.outboxLifecycle.stopEpoch != stopEpoch)
				return nullable(PreparationCancellation(Cause.stop, "The task was stopped before it started"));
			if (extraStale !is null)
			{
				auto extra = extraStale(current);
				if (!extra.isNull)
					return extra;
			}
			if (!needsWorktree(current))
				return nullable(PreparationCancellation(Cause.invalid, "Task no longer accepts this first message"));
			for (auto ancestor = current; ancestor !is null;
				ancestor = ancestor.parentTid > 0 ? host.lookup(ancestor.parentTid) : null)
				if (ancestor.archived)
					return nullable(PreparationCancellation(Cause.invalid, "Task is archived"));
			if (auto refusal = host.refusal(tid).reason)
				return nullable(PreparationCancellation(Cause.invalid, refusal));
			auto currentEntry = host.entryPoint(current);
			if (currentEntry is null || !currentEntry.enabled || currentEntry.worktree != mode
				|| currentEntry.resolvedType() != targetType)
				return nullable(PreparationCancellation(Cause.invalid, "The task entry point changed while preparing its worktree"));
			return Nullable!PreparationCancellation.init;
		});
		if (attempt is null)
		{
			settle(PreparationOutcome(PreparationOutcome.Kind.cancelled, cancellation:
				PreparationCancellation(PreparationCause.invalid, "Task worktree preparation is already in progress")));
			return true;
		}

		auto request = PreparationRequest(tid, task.parentTid, task.workspace, task.projectPath, mode);
		allocator.prepareAttempt(attempt, request, (PreparationOutcome outcome) {
			if (outcome.kind == PreparationOutcome.Kind.prepared)
				allocator.assign(tid, outcome.ownerTid);
			settle(outcome);
		}).except(host.failFast).ignoreResult();
		return true;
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

		auto prepared = prepareUserPrompt(task, blocks, item.text);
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

	PreparedSubmission prepareUserPrompt(TaskData* td, ContentBlock[] blocks, string textContent)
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
		text = text.strip;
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
			message.prefix = prefix;
		host.broadcast(toJson(message));
	}
}

private string normalizeNewlines(string text)
{
	return text.replace("\r\n", "\n");
}

private string prepend(string prefix, string composer)
{
	prefix = normalizeNewlines(prefix);
	composer = normalizeNewlines(composer);
	if (!prefix.length)
		return composer;
	if (!prefix.strip.length)
		return prefix ~ composer;
	if (!composer.strip.length)
		return prefix;
	return prefix.stripRight ~ "\n\n" ~ composer.stripLeft;
}

private string returnedPrefix(const(OutboxItem)[] items)
{
	string prefix;
	foreach (ref item; items)
	{
		auto text = normalizeNewlines(item.text);
		auto stripped = text.strip;
		prefix = prepend(prefix, stripped.length ? stripped : text);
	}
	return prefix;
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
	foreach (entry; table["prepend"].array)
	{
		auto prefix = entry["prefix"].str;
		auto composer = entry["composer"].str;
		assert(prepend(prefix, composer) == entry["result"].str, entry.toString);
	}
	foreach (entry; table["returned"].array)
	{
		auto items = entry["items"].array.map!(text => OutboxItem(text: text.str)).array;
		assert(returnedPrefix(items) == entry["prefix"].str, entry.toString);
	}
}
