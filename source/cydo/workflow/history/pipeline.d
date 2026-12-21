module cydo.workflow.history.pipeline;

version (unittest) import cydo.foundation.client : TestClient;

version (unittest) import std.path : buildPath;

version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;

import core.time : MonoTime;
import std.algorithm : any, canFind, startsWith;
import std.algorithm.mutation : move;
import std.exception : enforce;
import std.file : read;
version (unittest) import cydo.foundation.platform.fs : getSize = pathSize;
import std.format : format;
import std.logger : errorf, infof, tracef, warningf;
version (unittest) import std.path : dirName;
import std.string : representation;
import std.typecons : Nullable, Tuple;
import std.uuid : randomUUID;

import ae.net.asockets : ConnectionState, onNextTick, socketManager;
import cydo.foundation.client : Client;
import ae.sys.data : Data;
import ae.utils.array : as;
import cydo.foundation.json : JsonParser, JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.vec : Vec;
import ae.utils.promise : Promise;
import ae.utils.promise.concurrency : threadAsync;
import ae.utils.time.types : AbsTime;

import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.contract : Agent, DriverHistory, HistoryTarget, PersistedHistoryBoundary, PersistedHistoryBoundaryKind;
import cydo.agent.drivers.claude_branches : ClaudeRewindMarker;
import cydo.agent.drivers.claude_queue : ClaudeQueueClassification, ClaudeHistoryError, ClaudeQueueOutcome, ClaudeQueueOutcomeKind,
	classifyClaudeQueueRecords, replayHistoryRowEligible;
import cydo.protocol.references : EventKind;
import cydo.protocol : CydoMeta, HistoryOutlineEntry, TaskReloadReason, ResumePoint, TaskHistoryResumeMessage, TaskStateMessage;
import cydo.foundation.server_epoch : serverEpoch;
import cydo.protocol : Base, ContentBlock, ItemStartedEvent, TaskDiagnosticEvent, TaskDiagnosticSeverity, TaskEventEnvelope, TaskResourceKind,
	EventPatchEvent, TaskEventSeqEnvelope, TranslatedEvent,
	UnconfirmedUserEventEnvelope, UserMessageConsumedEvent, UserMessageOriginEvent, HistoryBoundary,
	HistoryBoundaryKind, extractContentText, historyFrame, sequencedUserReceipt, translatedEventAs, ErrorMessage, HistoryOperations, HistoryOperationsMessage, TaskHistoryEndMessage, TaskHistoryStartMessage, TaskStatus, ErrorOperation;
import cydo.runtime.config : AgentDriver;
import cydo.protocol.context_order : ContextOrder;
import cydo.protocol.user_event : UserEventInput;
import cydo.domain.storage.persistence : LoadedHistory;
import cydo.agent.queue_operation : QueueOperationProbe, parseQueueOperation;
import cydo.domain.tasks.model : SendOrderingViolation, PendingSubmission, HistoryReplayDelivery, HistoryStore, ResourceHistoryReplay, ResourceRunTail, TaskData, Watermark, buildSyntheticUserEvent, TaskEnvelope, RawTaskEnvelope, parseRawTaskEnvelope, parseTaskEnvelope, ownerTid, runStateFromOwnerHost, watermarkFromPath;
import cydo.protocol : RawHistorySource;
import cydo.agent.contract : ResourceDiscovery, ResourceRunState;
import cydo.workflow.history.native_history : unavailableHistoryBody;
import cydo.agent.contract : HistoryAccess, TaskHistoryResolution, TaskHistoryResolutionKind, UnavailableHistory, UnavailableHistoryKind;
import cydo.foundation.text.jsonl : completeJsonlPrefix;
import cydo.workflow.history.file_load : FileHistoryJob, FileHistoryRead, runFileHistoryJob;
import cydo.workflow.history.jsonl_store : HistorySnapshot, HistorySnapshotBoundary, loadTaskHistoryContent;

import cydo.workflow.history.operations : HistoryBoundaryEvent,
	UnjournaledHistoryRecovery, unjournaledHistoryRecovery;
import cydo.workflow.history.jsonl_tracker : JsonlTracker;
import cydo.workflow.history.outline : historyOutline;
import cydo.workflow.history.question_events : locateQuestionEvent;
import cydo.workflow.history.window : ReplayWindow, selectReplayWindow;

package(cydo):

private enum maxStreamingDeltaBytes = 64 * 1024;

struct HistoryBroadcastPlan
{
	TranslatedEvent[] prependedEvents;
	TranslatedEvent currentEvent;
	bool consumeCurrent;
	LocalUserProvenance localUserProvenance;
}

enum LocalUserProvenance { ordinary, registeredLocal }
enum HistoryEventRetention { inferred, task, generation }

alias HistoryLoaded = void delegate();
alias FileHistoryDone = void delegate(FileHistoryRead, Exception);
alias FileHistoryRunner = void delegate(FileHistoryRead delegate(), FileHistoryDone);

// An admitted file preview uses the normal file load and needs no driver access.
// The resolver throws to reject an individual request.
alias ResolveHistoryPreview = Nullable!HistoryAccess delegate(ref TaskData);

struct HistoryEventPipelineHost
{
	void delegate(Client, Data) sendTo;
	bool delegate(Client) clientConnected;
	TaskData* delegate(int tid) getTask;
	void delegate(int tid, scope Client[] awaitingReply, TaskReloadReason reason, string undoAnchor) resourceHistoryInvalidated;
	void delegate(Client ws, int tid) reloadResourceSubscriber;
	void delegate(int tid) publishTaskSnapshot;
	TaskHistoryResolution delegate(int tid) resolveTaskHistory;
	void delegate(int tid, const ref TaskHistoryResolution resolution)
		reportUnavailableHistory;
	string delegate(string translated, string agentName) injectAgentNameIntoSessionInit;
	string delegate(string translated, int tid) normalizeKnownSystemMessageMeta;
	string delegate(ref const UserEventInput event, int tid) replayMetaJson;
	string[] delegate() configuredAgentNames;
	string delegate(string subject, string body) makeTaskDiagnosticEventJson;
	bool delegate(int tid) latchClaudeHistoryRejection;
	void delegate(int tid) onHistoryQueueDrained;
	void delegate(int tid, Data data, Nullable!ulong generation, scope void delegate() onEnqueued) sendToSubscribed;
	bool delegate(Client ws, int tid) isSubscribed;
	Client[] delegate(int tid) subscribers;
	void delegate(int tid, Data data, scope Client[] excluded, ulong generation, scope void delegate() onEnqueued) sendBufferedHistory;
	void delegate(Client ws, int tid, Nullable!HistoryOperations operations, ulong generation) subscribe;
	Nullable!HistoryReplayDelivery delegate(Client ws, int tid) lastHistoryDelivery;
	void delegate(Client ws, int tid, HistoryReplayDelivery delivery) recordHistoryDelivery;
	HistoryOperations delegate(int tid, Agent agent) historyOperations;
	void delegate(int tid) broadcastHistoryOperations;
	void delegate(int tid, size_t seq, string event, string raw, int sourceLine,
		LocalUserProvenance localUserProvenance)
		noteLiveBoundaryCandidate;
	TaskStateMessage delegate(int tid) taskState;
	HistoryBroadcastPlan delegate(int tid, TranslatedEvent ev) planBroadcast;
	Promise!DriverHistory delegate(int tid, HistoryAccess access) loadDriverHistory;
	FileHistoryRunner runFileHistoryJob;
	void delegate(int tid, string itemId, ulong generation) liveToolStarted;
	void delegate(int tid) liveTurnEnded;
	JsonlTracker.ClaudePromptSeed delegate(int tid, string path) captureClaudePromptSeed;
	void delegate(int tid, ResourceDiscovery[] discoveries) discoverResources;
	void delegate(int tid) resourceFeedActivity;
	bool delegate() shuttingDown;
}

/// The user_message/consumed confirmations recorded at `lineNum`.
private TranslatedEvent[] queueConfirmations(const ClaudeQueueOutcome[int] outcomes,
	const string[][int] targets, int lineNum)
{
	auto here = lineNum in targets;
	if (here is null)
		return null;
	TranslatedEvent[] result;
	foreach (enqueueUuid; *here)
	{
		import std.conv : to;
		auto enqueueLine = enqueueUuid["enqueue-".length .. $].to!int;
		string consumedAs;
		auto outcome = outcomes[enqueueLine];
		final switch (outcome.kind)
		{
			case ClaudeQueueOutcomeKind.queued:
				assert(false, "a queued message records no outcome");
			case ClaudeQueueOutcomeKind.turnStart: consumedAs = "turn_start"; break;
			case ClaudeQueueOutcomeKind.steering: consumedAs = "steering"; break;
			case ClaudeQueueOutcomeKind.removed: consumedAs = "removed"; break;
			case ClaudeQueueOutcomeKind.cancelled: consumedAs = "cancelled"; break;
		}
		result ~= TranslatedEvent(toJson(UserMessageConsumedEvent(
			uuid: enqueueUuid, consumed_as: consumedAs,
			native_uuid: outcome.kind == ClaudeQueueOutcomeKind.steering ? outcome.nativeUuid : null,
			native_origin: outcome.originLine <= lineNum ? outcome.nativeOrigin : null)),
			null, AbsTime.init, lineNum);
	}
	return result;
}

package(cydo) string withBrowserNonce(string translated, string nonce)
{
	return translated[0 .. $ - 1] ~ `,"browser_nonce":` ~ toJson(nonce) ~ `}`;
}

class HistoryEventPipeline
{
	package(cydo) HistoryEventPipelineHost host_;
	private alias RouteReceiptAcceptance = void delegate();
	private RouteReceiptAcceptance[string][int] routeReceiptAcceptances_;
	private immutable string epoch_;
	private struct DriverLoad
	{
		ulong generation;
		HistoryAccess access;
	}

	private struct SequencedFrame
	{
		size_t seq;
		Data data;
		Nullable!ulong cursor;

		void recordEnqueue(ref HistoryStore history) const
		{
			if (!cursor.isNull)
				history.issueCursor(seq, cursor.get);
		}

		void enqueue(Client ws, ref HistoryStore history, void delegate(Client, Data) sendTo)
		{
			sendTo(ws, data);
			recordEnqueue(history);
		}
	}

	private static final class HistoryReply
	{
		Client requester;
		SequencedFrame[] buffered;

		void delegate(Client, Data) sendTo;

		this(Client requester, void delegate(Client, Data) sendTo)
		{
			this.requester = requester;
			this.sendTo = sendTo;
		}

		void assertCoveredByResume(size_t length)
		{
			foreach (ref frame; buffered)
				assert(frame.seq < length, "Buffered frame exceeds the history resume cut");
		}

		void publishOmitted(ref HistoryStore history, ReplayWindow window = ReplayWindow.init, size_t length = 0)
		{
			foreach (ref frame; buffered)
				if (frame.seq >= length || (frame.seq < window.start && !window.context.canFind(frame.seq)))
					frame.enqueue(requester, history, sendTo);
		}
	}

	private struct PendingHistory
	{
		HistoryLoaded continuation;
		ResolveHistoryPreview resolvePreview;
		bool requiresLoad = true;
		HistoryReply reply;
		void delegate(string message) fail;
		ulong resolvedGeneration = ulong.max;
	}

	private static final class HistoryQueue
	{
		Vec!PendingHistory pending;
		bool[Client] deferredResourceReloads;
		HistoryLoaded submissionSettled;
		bool completingLoad;
		bool waitingForRewindOwner;
		bool draining;
	}

	/// Continuations belong to the task, independently of any read generation.
	private HistoryQueue[int] historyQueues_;
	private static final class ResourceLoad
	{
		ulong generation;
		string[][] bufferedFeeds;
		ResourceHistoryReplay replay;

		this(ulong generation)
		{
			this.generation = generation;
		}
	}

	private static final class FileLoad
	{
		ulong generation;
		JsonlTracker.ClaudePromptSeed seedClaudePromptVerdict;

		this(ulong generation, JsonlTracker.ClaudePromptSeed seedClaudePromptVerdict)
		{
			this.generation = generation;
			this.seedClaudePromptVerdict = seedClaudePromptVerdict;
		}
	}

	private FileLoad[int] fileLoads_;
	private ResourceLoad[int] resourceLoads_;
	this(HistoryEventPipelineHost host)
	{
		host_ = host;
		version (unittest)
		{
			if (host_.sendTo is null)
				host_.sendTo = (client, data) => (cast(TestClient) client).sendForTest(data);
			if (host_.clientConnected is null)
				host_.clientConnected = client => (cast(TestClient) client).state == ConnectionState.connected;
		}
		version (unittest)
			if (host_.replayMetaJson is null)
				host_.replayMetaJson = (ref const UserEventInput event, int tid) => null;
		if (host_.runFileHistoryJob is null)
		{
			version (unittest) host_.runFileHistoryJob = (job, done) { runInlineFileHistoryJob(job, done); };
			else host_.runFileHistoryJob = (job, done) { runThreadedFileHistoryJob(job, done); };
		}
		epoch_ = serverEpoch();
	}

	static void runThreadedFileHistoryJob(FileHistoryRead delegate() job, FileHistoryDone done)
	{
		// Give exceptions escaping completion their own tick, outside the promise.
		threadAsync(job).then(
			(FileHistoryRead result) {
				onNextTick(socketManager, () { done(result, null); });
			},
			(Exception failure) {
				onNextTick(socketManager, () { done(null, failure); });
			}).ignoreResult();
	}

	version (unittest) private static void runInlineFileHistoryJob(
		FileHistoryRead delegate() job, FileHistoryDone done)
	{
		FileHistoryRead result;
		Exception failure;
		try result = job();
		catch (Exception error) failure = error;
		done(result, failure);
	}

	/// Returns the resolution used to load history, or null when history was
	/// already loaded and no resolution was performed.
	Nullable!TaskHistoryResolution ensureHistoryLoaded(int tid)
	{
		return ensureFileHistoryLoaded(tid, true);
	}

	/// Exit-path variant of `ensureHistoryLoaded`. On exit, the live binding
	/// is about to be torn down and re-resolved against config alone by the
	/// post-exit reset (HistoryLineage.resetHistoryWatermark); that later resolution is
	/// the sole owner of the unavailable-history diagnostic for the exit
	/// sequence, so this variant loads history the same way but never reports.
	Nullable!TaskHistoryResolution ensureHistoryLoadedForExit(int tid)
	{
		return ensureFileHistoryLoaded(tid, false);
	}

	private Nullable!TaskHistoryResolution ensureFileHistoryLoaded(int tid, bool reportUnavailable)
	{
		auto td = host_.getTask(tid);
		while (td !is null && td.resource.isVirtual)
		{
			prepareRewindView(tid);
			auto resolution = resolveResource(tid);
			assert(!td.history.isDriverServed, "Synchronous load requires file-backed history");
			if (!td.history.isLoaded)
			{
				auto load = new ResourceLoad(td.history.generation);
				resourceLoads_[tid] = load;
				bool installed;
				try
					installed = loadFileHistory(tid, td, resolution, reportUnavailable, load);
				catch (Exception failure)
				{
					endSynchronousFileLoad(tid, failure);
					throw failure;
				}
				if (!installed)
				{
					td = host_.getTask(tid);
					continue;
				}
				endSynchronousFileLoad(tid);
			}
			return Nullable!TaskHistoryResolution(resolution);
		}
		assert(td is null || !td.history.isDriverServed,
			"Synchronous load requires file-backed history");
		if (td is null || td.history.isLoaded)
			return Nullable!TaskHistoryResolution.init;
		auto resolution = host_.resolveTaskHistory(tid);
		assert(resolution.kind != TaskHistoryResolutionKind.access
			|| !resolution.requireAccess().isDriverServed,
			"Synchronous load requires file-backed history");
		auto load = fileLoads_.get(tid, null);
		assert(load is null || load.generation == td.history.generation);
		if (load is null)
			loadFileHistory(tid, td, resolution, reportUnavailable);
		else
		{
			fileLoads_.remove(tid);
			auto queue = historyQueues_[tid];
			Exception failure;
			{
				queue.completingLoad = true;
				scope(exit) queue.completingLoad = false;
				try
					loadFileHistory(tid, td, resolution, reportUnavailable);
				catch (Exception error)
				{
					abandonFileLoad(tid, load.generation);
					failure = error;
				}
			}
			endSynchronousFileLoad(tid, failure);
			if (failure !is null)
				throw failure;
		}
		return Nullable!TaskHistoryResolution(resolution);
	}

	private void endSynchronousFileLoad(int tid, Exception failure = null)
	{
		auto queue = historyQueues_.get(tid, null);
		if (queue !is null)
			drainHistoryQueue(tid, queue, failure);
	}

	version (unittest) void whenHistoryLoaded(int tid, HistoryLoaded dg)
	{
		whenHistoryLoaded(tid, dg, null);
	}

	void whenHistoryLoaded(int tid, HistoryLoaded dg, void delegate(string) fail)
	{
		enqueueHistory(tid, dg, fail);
	}

	/// Finish after live publication and any replays holding the buffered receipt.
	void afterSubmissionHistory(int tid, HistoryLoaded settled)
	{
		if (auto entry = tid in historyQueues_)
		{
			auto queue = *entry;
			assert(queue.submissionSettled is null);
			queue.submissionSettled = settled;
		}
		else
			settled();
	}

	TaskHistoryResolution resolveResource(int tid, bool invalidate = false,
		TaskReloadReason reason = TaskReloadReason.history_lineage, string undoAnchor = null)
	{
		auto task = host_.getTask(tid);
		assert(task.resource.isVirtual);
		TaskHistoryResolution resolution;
		try
			resolution = host_.resolveTaskHistory(tid);
		catch (Exception error)
		{
			resolution = TaskHistoryResolution.unavailableResourceLookup(error.msg);
		}
		if (!invalidate && task.history.hasResourceResolution)
			resolution.retainMissingDriverResource(task.history.resourceResolution);
		bool missing = resolution.kind == TaskHistoryResolutionKind.missingResource;
		bool changed = missing != task.resourceMissing;
		task.resourceMissing = missing;
		bool reloaded;
		if (invalidate || !task.history.hasResourceResolution ||
			!resolution.matchesResourceHistory(task.history.resourceResolution))
			reloaded = resetResourceHistory(task, resolution);
		if (reloaded)
			host_.resourceHistoryInvalidated(tid, null, reason, undoAnchor);
		else if (changed)
			host_.publishTaskSnapshot(tid);
		return resolution;
	}

	private bool resetResourceHistory(TaskData* task, TaskHistoryResolution resolution,
		bool recheck = false)
	{
		resourceLoads_.remove(task.tid);
		return task.history.resetResource(resolution, recheck);
	}

	private Nullable!int rewindOwnerNeedingHistory(int tid)
	{
		auto task = host_.getTask(tid);
		if (task is null || task.resource.kind != TaskResourceKind.claude_pre_undo)
			return Nullable!int.init;
		auto owner = ownerTid(*task, host_.getTask);
		if (!task.needsRewindDiscovery() && host_.getTask(owner).history.isLoaded)
			return Nullable!int.init;
		auto resolution = host_.resolveTaskHistory(owner);
		return resolution.kind == TaskHistoryResolutionKind.access
			&& resolution.requireAccess().agent.driver == AgentDriver.claude
			? Nullable!int(owner) : Nullable!int.init;
	}

	void prepareRewindView(int tid)
	{
		auto owner = rewindOwnerNeedingHistory(tid);
		if (!owner.isNull)
			ensureHistoryLoaded(owner.get);
	}

	private void enqueueHistory(int tid, HistoryLoaded dg, void delegate(string) fail,
		ResolveHistoryPreview resolvePreview = null, HistoryReply reply = null)
	{
		auto td = host_.getTask(tid);
		auto existing = tid in historyQueues_;
		if (existing is null && fail is null && (td is null || (td.history.isLoaded && !td.resource.isVirtual && resolvePreview is null)))
		{
			dg();
			return;
		}
		auto queue = existing is null ? new HistoryQueue : *existing;
		if (existing is null)
		{
			historyQueues_[tid] = queue;
			if (td !is null) td.history.onReset = () {
				const generation = host_.getTask(tid).history.generation;
				if (auto load = tid in fileLoads_)
					if ((*load).generation != generation)
						fileLoads_.remove(tid);
				if (auto load = tid in resourceLoads_)
					if ((*load).generation != generation)
						resourceLoads_.remove(tid);
				if (!queue.draining && queue.pending.length > 0)
					onNextTick(socketManager, () { drainHistoryQueue(tid, queue); });
			};
		}
		queue.pending ~= PendingHistory(dg, resolvePreview, true, reply, fail);
		drainHistoryQueue(tid, queue);
	}

	void unsubscribe(Client ws, int tid, void delegate(Client, int) unsubscribeSocket)
	{
		void deactivate()
		{
			if (host_.clientConnected(ws))
				unsubscribeSocket(ws, tid);
		}

		if (auto entry = tid in historyQueues_)
		{
			auto queue = *entry;
			foreach (ref item; queue.pending[])
			{
				if (item.reply !is null && item.reply.requester == ws)
				{
					queue.pending ~= PendingHistory(&deactivate, null, false, null,
						message => warningf("History unsubscribe failed for task %d: %s", tid, message));
					return;
				}
			}
		}
		deactivate();
	}

	/// Run queued replies after publication has removed the task.
	void taskDeleted(int tid)
	{
		assert(host_.getTask(tid) is null);
		fileLoads_.remove(tid);
		resourceLoads_.remove(tid);
		if (auto entry = tid in historyQueues_)
			drainHistoryQueue(tid, *entry);
	}

	bool hasPendingHistory(int tid)
	{
		return tid in historyQueues_ || tid in resourceLoads_;
	}

	private void drainHistoryQueue(int tid, HistoryQueue queue, Exception loadFailure = null)
	{
		if (queue.draining || queue.completingLoad || queue.pending.length == 0)
			return;
		queue.draining = true;
		scope (exit)
		{
			queue.draining = false;
			if (queue.pending.length == 0)
			{
				historyQueues_.remove(tid);
				if (queue.submissionSettled !is null)
					queue.submissionSettled();
				if (auto td = host_.getTask(tid))
				{
					td.history.onReset = null;
					if (host_.onHistoryQueueDrained !is null)
						host_.onHistoryQueueDrained(tid);
				}
			}
		}

		Exception continuationFailure;
		while (queue.pending.length > 0)
		{
			auto next = queue.pending[0];
			try
			{
				if (loadFailure !is null)
				{
					auto failure = loadFailure;
					loadFailure = null;
					throw failure;
				}
				auto td = host_.getTask(tid);
				if (td !is null && td.history.isLoaded)
				{
					auto receipts = td.history.takeBufferedReceipts();
					if (receipts.length > 0)
						publishBufferedHistory(tid, td, queue, receipts);
				}
				Nullable!HistoryAccess preview;
				if (next.requiresLoad && td !is null)
				{
					if (td.history.isLoading || tid in resourceLoads_)
						break;
					if (td.resource.isVirtual && next.resolvedGeneration != td.history.generation)
					{
						if (queue.waitingForRewindOwner)
							break;
						auto owner = rewindOwnerNeedingHistory(tid);
						if (!owner.isNull && !host_.getTask(owner.get).history.isLoaded)
						{
							Exception ownerFailure;
							queue.waitingForRewindOwner = true;
							whenHistoryLoaded(owner.get, () {
								queue.waitingForRewindOwner = false;
								drainHistoryQueue(tid, queue);
							}, (string message) {
								queue.waitingForRewindOwner = false;
								auto failure = new Exception(message);
								if (queue.draining)
									ownerFailure = failure;
								else
									drainHistoryQueue(tid, queue, failure);
							});
							if (ownerFailure !is null)
								throw ownerFailure;
							if (queue.waitingForRewindOwner)
								break;
							continue;
						}
						auto resolution = resolveResource(tid);
						if (td.history.needsResourceRecheck && !isSupersededResourceReopen(td, next.reply))
							resetResourceHistory(td, resolution, recheck: true);
						queue.pending[0].resolvedGeneration = td.history.generation;
						if (!td.history.isLoaded)
						{
							if (td.history.isDriverServed)
							{
								startDriverLoad(tid, td, queue, resolution.requireAccess());
								break;
							}
							startResourceFileLoad(tid, td, queue, resolution);
							continue;
						}
					}
					if (td.status == TaskStatus.importable)
					{
						if (next.resolvePreview !is null)
							preview = next.resolvePreview(*td);
						assert(!td.history.isDriverServed || !preview.isNull,
							"Importable driver history requires a validated preview request");
					}
				}
				if (next.requiresLoad && td !is null && !td.history.isLoaded)
				{
					auto resolution = preview.isNull ? host_.resolveTaskHistory(tid)
						: TaskHistoryResolution.access(preview.get);
					if (resolution.kind == TaskHistoryResolutionKind.access
						&& resolution.requireAccess().isDriverServed)
					{
						startDriverLoad(tid, td, queue, resolution.requireAccess());
						break;
					}
					startFileLoad(tid, td, queue, resolution);
					continue;
				}

				next.continuation();
			}
			catch (Exception failure)
			{
				if (next.fail !is null)
					next.fail(failure.msg);
				else if (continuationFailure is null)
					continuationFailure = failure;
			}
			queue.pending.popFront();
			if (next.reply !is null)
				finishResourceReload(tid, queue, next.reply.requester);
		}
		if (continuationFailure !is null)
			throw continuationFailure;
	}

	private static FileHistoryRead delegate() fileHistoryWork(FileHistoryJob job)
	{
		return () => runFileHistoryJob(job);
	}

	private JsonlTracker.ClaudePromptSeed captureFilePromptSeed(int tid, HistoryAccess access)
	{
		if (host_.captureClaudePromptSeed is null || access.agent.driver != AgentDriver.claude
			|| !access.byteLimit.isNull)
			return JsonlTracker.ClaudePromptSeed.init;
		return host_.captureClaudePromptSeed(tid, access.path);
	}

	private void abandonFileLoad(int tid, ulong generation)
	{
		auto task = host_.getTask(tid);
		if (task !is null && task.history.generation == generation && task.history.isLoading)
			task.history.abandonFileLoad(generation);
	}

	private void startFileLoad(int tid, TaskData* task, HistoryQueue queue, TaskHistoryResolution resolution)
	{
		if (resolution.kind != TaskHistoryResolutionKind.access)
		{
			loadFileHistory(tid, task, resolution, true);
			return;
		}
		auto access = resolution.requireAccess();
		auto seed = captureFilePromptSeed(tid, access);
		auto ticket = task.history.beginFileLoad();
		auto load = new FileLoad(ticket.generation, seed);
		fileLoads_[tid] = load;
		scope(failure)
			if (fileLoads_.get(tid, null) is load)
			{
				fileLoads_.remove(tid);
				abandonFileLoad(tid, load.generation);
			}
		auto job = fileHistoryJob(task, access, ticket.maxBytes, false, false);
		host_.runFileHistoryJob(fileHistoryWork(job),
			(result, failure) { finishFileLoad(tid, queue, load, resolution, result, failure); });
	}

	private void finishFileLoad(int tid, HistoryQueue queue, FileLoad load,
		TaskHistoryResolution resolution, FileHistoryRead result, Exception failure)
	{
		if (fileLoads_.get(tid, null) !is load)
			return;
		fileLoads_.remove(tid);
		auto task = host_.getTask(tid);
		if (task is null || task.history.generation != load.generation)
			return;
		if (failure !is null)
			abandonFileLoad(tid, load.generation);
		else
		{
			queue.completingLoad = true;
			scope(exit) queue.completingLoad = false;
			try
				loadFileHistory(tid, task, resolution, true, fileLoad: load, completedRead: result);
			catch (Exception error)
			{
				abandonFileLoad(tid, load.generation);
				failure = error;
			}
		}
		if (queue.draining && failure !is null)
			throw failure;
		drainHistoryQueue(tid, queue, failure);
	}

	private void startResourceFileLoad(int tid, TaskData* task, HistoryQueue queue, TaskHistoryResolution resolution)
	{
		auto load = new ResourceLoad(task.history.generation);
		resourceLoads_[tid] = load;
		scope(failure)
			if (resourceLoads_.get(tid, null) is load)
				resourceLoads_.remove(tid);
		if (resolution.kind != TaskHistoryResolutionKind.access)
		{
			loadFileHistory(tid, task, resolution, true, load);
			return;
		}
		auto job = fileHistoryJob(task, resolution.requireAccess(), 0, true, false);
		host_.runFileHistoryJob(fileHistoryWork(job),
			(result, failure) { finishResourceFileLoad(tid, queue, load, resolution, result, failure); });
	}

	private void finishResourceFileLoad(int tid, HistoryQueue queue, ResourceLoad load,
		TaskHistoryResolution resolution, FileHistoryRead result, Exception failure)
	{
		if (resourceLoads_.get(tid, null) !is load)
			return;
		{
			queue.completingLoad = true;
			scope(exit) queue.completingLoad = false;
			try
			{
				loadFileHistory(tid, host_.getTask(tid), resolution, true, load,
					completedRead: result, readFailure: failure);
				failure = null;
			}
			catch (Exception error)
				failure = error;
		}
		if (queue.draining && failure !is null)
			throw failure;
		drainHistoryQueue(tid, queue, failure);
	}

	private void startDriverLoad(int tid, TaskData* td, HistoryQueue queue, HistoryAccess access)
	{
		if (td.resource.isVirtual)
		{
			startResourceDriverLoad(tid, td, queue, access);
			return;
		}
		auto load = DriverLoad(td.history.beginDriverLoad(), access);

		// Settle on a tick of its own: the promise would turn an exception
		// escaping a continuation into a rejection nobody observes.
		Promise!DriverHistory read;
		try
			read = host_.loadDriverHistory(tid, access);
		catch (Exception failure)
		{
			onNextTick(socketManager, () {
				finishDriverLoad(tid, queue, load, DriverHistory.init, failure);
			});
			return;
		}
		read.then(
			(DriverHistory value) {
				onNextTick(socketManager, () { finishDriverLoad(tid, queue, load, value, null); });
			},
			(Exception failure) {
				onNextTick(socketManager, () {
					finishDriverLoad(tid, queue, load, DriverHistory.init, failure);
				});
			}).ignoreResult();
	}

	private void finishDriverLoad(int tid, HistoryQueue queue, DriverLoad load,
		DriverHistory value, Exception failure)
	{
		assert(!value.missingResource, "Whole-session history cannot report a missing resource");
		if (queue.pending.length == 0)
			return;
		Exception publicationFailure;
		auto td = host_.getTask(tid);
		if (td !is null)
		{
			if (td.history.generation != load.generation)
				return;
			LoadedHistory loaded;
			bool prefixHasInit;
			try
			{
				foreach (event; filterTransientStatusEvents(value.events))
				{
					prefixHasInit = prefixHasInit || isSessionInit(event.translated);
					auto translated = host_.injectAgentNameIntoSessionInit(event.translated,
						td.agentName);
					loaded.history ~= Data(toJson(TaskEventEnvelope(tid,
						event.ts.stdTime, JSONFragment(translated))).representation);
					loaded.rawSource ~= event.raw;
					loaded.sourceLine ~= event.sourceLine;
				}
			}
			catch (Exception error)
			{
				loaded = LoadedHistory.init;
				prefixHasInit = false;
				value = DriverHistory.init;
				failure = error;
			}
			resolveDeferredTurnBoundary(td, loaded);
			const bufferedStart = loaded.history.length;
			import std.algorithm.mutation : move;
			td.history.completeDriverLoad(load.generation, move(loaded), value.mode,
				prefixHasInit
					? delegate bool(const(char)[] envelope) { return envelopeHasSessionInit(envelope); }
					: null, value.nativeTurnIds);
			try
			{
				queue.completingLoad = true;
				scope(exit) queue.completingLoad = false;
				if (failure !is null)
				{
					auto unavailable = TaskHistoryResolution.unavailable(UnavailableHistory(
						UnavailableHistoryKind.driverRead, td.agentName,
						load.access.sessionId, failure.msg, load.access.agent.nativeHistoryRule,
						load.access.profile));
					host_.reportUnavailableHistory(tid, unavailable);
				}
				if (load.access.target.isSession && td.status != TaskStatus.importable && value.resources.length)
					host_.discoverResources(tid, value.resources);
				rebuildVisibleTurnAnchors(tid);
				host_.broadcastHistoryOperations(tid);
			}
			catch (Exception error)
			{
				publicationFailure = error;
			}
			assert(td.history.generation == load.generation,
				"Driver load completion callbacks must not reset history");
			try
			{
				import std.range : iota;
				td.history.takeBufferedReceipts();
				publishBufferedHistory(tid, td, queue, iota(bufferedStart, td.history.length));
			}
			catch (Exception error)
			{
				if (publicationFailure is null)
					publicationFailure = error;
			}
		}
		drainHistoryQueue(tid, queue, publicationFailure);
	}

	private struct ResourceOutcome
	{
		LoadedHistory history;
		TranslatedEvent[] feeds;
		LoadedHistory feedHistory;
		bool diagnostic;
		bool missing;
		import cydo.domain.tasks.model : VisibleTurnAnchors;
		VisibleTurnAnchors anchors;
	}

	private ResourceOutcome buildResourceOutcome(TaskData* task, ResourceLoad load,
		scope void delegate(ref ResourceOutcome) build, UnavailableHistory* failureContext)
	{
		import std.algorithm.mutation : move;
		import cydo.domain.storage.persistence : noSourceLine;

		auto tid = task.tid;
		ResourceOutcome outcome;
		try
		{
			build(outcome);
			if (load.replay !is null)
			{
				foreach (rows; load.bufferedFeeds)
					translateResourceRows(load.replay, rows, (TranslatedEvent event) {
						outcome.feeds ~= event;
						return true;
					});
				if (!task.history.resourceTail.holds)
					outcome.feeds ~= load.replay.replay.flushHistoryReplay();
			}
			foreach (event; outcome.feeds)
			{
				outcome.feedHistory.history ~= Data(toJson(TaskEventEnvelope(tid, event.ts.stdTime,
					JSONFragment(event.translated))).representation);
				outcome.feedHistory.rawSource ~= event.raw;
				outcome.feedHistory.sourceLine ~= noSourceLine;
			}
		}
		catch (Exception error)
		{
			outcome = ResourceOutcome.init;
			load.replay = null;
			auto unavailable = failureContext is null
				? UnavailableHistory(UnavailableHistoryKind.context, null, null, error.msg)
				: *failureContext;
			unavailable.detail = error.msg;
			addUnavailableDiagnostic(tid, outcome.history, unavailable);
			outcome.diagnostic = true;
		}
		return move(outcome);
	}

	private void startResourceDriverLoad(int tid, TaskData* task, HistoryQueue queue, HistoryAccess access)
	{
		auto load = new ResourceLoad(task.history.generation);
		resourceLoads_[tid] = load;
		Promise!DriverHistory read;
		try
			read = host_.loadDriverHistory(tid, access);
		catch (Exception failure)
		{
			onNextTick(socketManager, () {
				finishResourceDriverLoad(tid, queue, load, access, DriverHistory.init, failure);
			});
			return;
		}
		read.then(
			(DriverHistory value) {
				onNextTick(socketManager, () {
					finishResourceDriverLoad(tid, queue, load, access, value, null);
				});
			},
			(Exception failure) {
				onNextTick(socketManager, () {
					finishResourceDriverLoad(tid, queue, load, access, DriverHistory.init, failure);
				});
			}).ignoreResult();
	}

	private void finishResourceDriverLoad(int tid, HistoryQueue queue, ResourceLoad load,
		HistoryAccess access, DriverHistory value, Exception failure)
	{
		auto task = host_.getTask(tid);
		if (task is null || task.history.generation != load.generation)
			return;

		assert(task.resource.isVirtual);

		auto unavailable = UnavailableHistory(UnavailableHistoryKind.driverRead, task.agentName,
			access.sessionId, null, access.agent.nativeHistoryRule, access.profile);
		Exception publicationFailure;
		try
			settleResourceLoad(tid, load, (ref ResourceOutcome outcome) {
				if (failure !is null)
					throw failure;
				outcome.missing = value.missingResource;
				outcome.history = translatedDriverHistory(tid, task.agentName, value);
			}, value.mode, &unavailable, value.recheckResource);
		catch (Exception error)
			publicationFailure = error;
		drainHistoryQueue(tid, queue, publicationFailure);
	}

	private bool settleResourceLoad(int tid, ResourceLoad load,
		scope void delegate(ref ResourceOutcome) build, ubyte mode = 0,
		UnavailableHistory* failureContext = null, bool recheck = false)
	{
		auto task = host_.getTask(tid);
		if (resourceLoads_.get(tid, null) !is load)
			return false;
		scope (exit)
			if (resourceLoads_.get(tid, null) is load)
				resourceLoads_.remove(tid);
		if (task is null || task.history.generation != load.generation)
			return false;
		auto outcome = buildResourceOutcome(task, load, build, failureContext);
		resolveDeferredTurnBoundary(task, outcome.history);
		if (!task.history.installResource(load.generation, outcome.history, load.replay, mode,
			outcome.diagnostic, outcome.feedHistory, missing: outcome.missing, recheck: recheck))
			return false;
		task.visibleTurnAnchors = move(outcome.anchors);
		if (outcome.missing)
		{
			task.resourceMissing = true;
			host_.publishTaskSnapshot(tid);
		}
		publishInstalledGeneration(tid, task, task.history.takeResourceReload());
		return true;
	}

	private void publishInstalledGeneration(int tid, TaskData* task, bool definitiveReload)
	{
		auto queue = historyQueues_.get(tid, null);
		bool[Client] requesters;
		if (queue !is null)
			foreach (ref pending; queue.pending[])
				if (pending.reply !is null)
					requesters[pending.reply.requester] = true;

		if (definitiveReload)
		{
			// Rotate the public lineage before constructing the replacement cut.
			// The queued replies settle before their sockets receive any reload.
			foreach (ws; requesters.byKey)
				queue.deferredResourceReloads[ws] = true;
			host_.resourceHistoryInvalidated(tid, requesters.keys, TaskReloadReason.history_lineage, null);
			return;
		}

		const length = task.history.length;
		const delivery = HistoryReplayDelivery(task.history.deliveryGeneration, length);
		SequencedFrame[] frames;
		foreach (ws; host_.subscribers(tid))
		{
			if (!hasResourceGeneration(ws, task))
			{
				if (task.history.hasPendingResourceReload)
				{
					if (ws in requesters)
						queue.deferredResourceReloads[ws] = true;
					else
						host_.reloadResourceSubscriber(ws, tid);
				}
				continue;
			}
			if (ws in requesters)
				continue;
			if (frames.length == 0)
				foreach (seq; 0 .. length)
					frames ~= sequencedFrame(task, seq, false);
			foreach (ref frame; frames)
				frame.enqueue(ws, task.history, host_.sendTo);
			host_.recordHistoryDelivery(ws, tid, delivery);
		}
	}

	private void finishResourceReload(int tid, HistoryQueue queue, Client ws)
	{
		if (ws !in queue.deferredResourceReloads ||
			queue.pending[].canFind!(pending => pending.reply !is null && pending.reply.requester is ws))
			return;
		queue.deferredResourceReloads.remove(ws);
		if (auto task = host_.getTask(tid))
			if (!hasResourceGeneration(ws, task))
				host_.reloadResourceSubscriber(ws, tid);
	}

	// A subscriber returning after a provisional reload can use the installed
	// cut. Rechecking it here would invalidate the other subscribers again.
	private bool isSupersededResourceReopen(TaskData* task, HistoryReply reply)
	{
		if (reply is null || host_.lastHistoryDelivery is null)
			return false;
		auto delivery = host_.lastHistoryDelivery(reply.requester, task.tid);
		return !delivery.isNull && delivery.get.generation != task.history.deliveryGeneration
			&& !host_.isSubscribed(reply.requester, task.tid);
	}

	private void addUnavailableDiagnostic(int tid, ref LoadedHistory loaded,
		const UnavailableHistory unavailable)
	{
		import std.datetime : Clock;
		auto translated = host_.makeTaskDiagnosticEventJson("Failed to load session history",
			unavailableHistoryBody(unavailable));
		loaded.history ~= Data(toJson(TaskEventEnvelope(tid, Clock.currStdTime,
			JSONFragment(translated))).representation);
	}

	private LoadedHistory translatedDriverHistory(int tid, string agentName, DriverHistory value)
	{
		LoadedHistory loaded;
		foreach (event; filterTransientStatusEvents(value.events))
		{
			auto translated = host_.injectAgentNameIntoSessionInit(event.translated,
				agentName);
			loaded.history ~= Data(toJson(TaskEventEnvelope(tid,
				event.ts.stdTime, JSONFragment(translated))).representation);
			loaded.rawSource ~= event.raw;
			loaded.sourceLine ~= event.sourceLine;
		}
		return loaded;
	}

	/// Each continuation asks again, so one that follows a reset waits for
	/// the next load instead of running against an unloaded store. An
	/// exception leaves through the event loop once the rest have been served.
	private void publishBufferedHistory(Sequences)(int tid, TaskData* task, HistoryQueue queue, Sequences sequences)
	{
		HistoryReply[Client] replies;
		foreach (ref pending; queue.pending[])
			if (pending.reply !is null && pending.reply.requester !in replies)
				replies[pending.reply.requester] = pending.reply;
		auto excluded = replies.keys;
		bool[Client] subscribed;
		if (host_.isSubscribed !is null)
			foreach (socket; excluded)
				if (host_.isSubscribed(socket, tid))
					subscribed[socket] = true;
		foreach (seq; sequences)
		{
			auto frame = sequencedFrame(task, seq, false);
			foreach (socket, reply; replies)
				if (socket in subscribed)
					reply.buffered ~= frame;
			// The resource install already sent this sequence to subscribers
			// without a queued reply, in order with the rest of the generation.
			if (!task.resource.isVirtual && host_.sendBufferedHistory !is null)
				host_.sendBufferedHistory(tid, frame.data, excluded, task.history.deliveryGeneration,
					() => frame.recordEnqueue(task.history));
		}
	}

	private void retainRewindMarker(int tid, ref LoadedHistory loaded, const ref ClaudeRewindMarker marker,
		ref Nullable!PersistedHistoryBoundary[] boundaries)
	{
		import std.datetime : Clock;

		size_t host = size_t.max;
		size_t insertion = loaded.history.length;
		int latestLine;
		foreach (i, line; loaded.sourceLine)
		{
			if (line > marker.line)
			{
				insertion = i;
				break;
			}
			if (line <= latestLine || line > marker.retainedLine || !loaded.rawSource[i].length)
				continue;
			HistoryBoundaryEvent event;
			loaded.history[i].enter((scope const(ubyte)[] data) {
				event = parseTaskEnvelope!HistoryBoundaryEvent(data.as!(const(char)[])).event;
			});
			if (event.isConversationUser || (event.type == "turn/stop"
				&& !event.is_sidechain && !event.parent_tool_use_id.length))
			{
				host = i;
				latestLine = line;
			}
		}
		if (host != size_t.max)
		{
			auto raw = loaded.rawSource[host];
			auto source = jsonParse!RawHistorySource(raw);
			if (!source.cydo_primary.json.length)
				source.cydo_primary = JSONFragment(raw);
			source.cydo_attached ~= JSONFragment(marker.source);
			loaded.rawSource[host] = toJson(source);
			return;
		}

		auto notice = TaskDiagnosticEvent(severity: TaskDiagnosticSeverity.info,
			subject: "Conversation rewound", body: marker.title);
		auto envelope = toJson(TaskEventEnvelope(tid, Clock.currStdTime, JSONFragment(toJson(notice))));
		typeof(loaded.history) events;
		events ~= loaded.history[][0 .. insertion];
		events ~= Data(envelope.representation);
		events ~= loaded.history[][insertion .. $];
		loaded.history = move(events);
		boundaries = boundaries[0 .. insertion] ~ Nullable!PersistedHistoryBoundary.init ~ boundaries[insertion .. $];
		auto source = toJson(RawHistorySource(cydo_attached: [JSONFragment(marker.source)]));
		loaded.rawSource = loaded.rawSource[0 .. insertion] ~ source ~ loaded.rawSource[insertion .. $];
		loaded.sourceLine = loaded.sourceLine[0 .. insertion] ~ marker.line ~ loaded.sourceLine[insertion .. $];
	}

	private FileHistoryJob fileHistoryJob(TaskData* task, HistoryAccess access, ulong maxBytes,
		bool resource, bool snapshot)
	{
		return FileHistoryJob(access.agent, access, access.path, access.target, maxBytes, access.byteLimit,
			!snapshot && access.target.isSession && task.status != TaskStatus.importable
				&& host_.discoverResources !is null,
			resource, snapshot);
	}

	private bool loadFileHistory(int tid, TaskData* td,
		TaskHistoryResolution resolution, bool reportUnavailable, ResourceLoad resourceLoad = null,
		HistorySnapshot* scratch = null, HistoryAccess scratchAccess = HistoryAccess.init,
		FileLoad fileLoad = null, FileHistoryRead completedRead = null, Exception readFailure = null)
	{
		bool orphan = resolution.kind == TaskHistoryResolutionKind.orphanAgent;
		string jsonlPath;
		Agent ta;
		HistoryAccess access;
		HistoryTarget target;
		ResourceDiscovery[] discoveries;
		bool discoveredResources;
		if (scratch !is null)
		{
			ta = scratchAccess.agent;
			jsonlPath = scratchAccess.path;
			target = scratchAccess.target;
		}
		else if (resolution.kind == TaskHistoryResolutionKind.access)
		{
			access = resolution.requireAccess();
			ta = access.agent;
			jsonlPath = access.path;
			target = access.target;
		}
		else if (resourceLoad is null && resolution.kind == TaskHistoryResolutionKind.unavailable)
		{
			if (reportUnavailable)
			{
				host_.reportUnavailableHistory(tid, resolution);
				assert(td.history.isLoaded, "Unavailable history reporter must install history");
				return true;
			}
			return td.history.load((ulong) => LoadedHistory.init);
		}

		const recoverHistoryRows = ta !is null
			&& unjournaledHistoryRecovery(ta.driver) == UnjournaledHistoryRecovery.historyRows;
		bool hasQueueOps = false;
		int userMsgFromJsonl = 0;
		// Queue rows close the open API message before queue events (Rule E).
		// The enqueue record is the authoritative "user
		// sent this" fact and emits the message immediately (pending
		// presentation, identity enqueue-N). Its outcome, classified up front
		// from the whole file (classifyClaudeQueueRecords), is reported where
		// it is recorded by a user_message/consumed confirmation: the echo of
		// a turn opener is swallowed and re-emitted after its confirmation;
		// steering, legacy removal and withdrawal confirm in place. Entries
		// still queued at EOF stay pending — a killed session's unconsumed
		// steer remains visible.
		ClaudeQueueClassification queueClassification;
		// Outcome line → the enqueue identities whose outcome it records.
		string[][int] queueOutcomeTargets;
		auto stripTransientStatus = (TranslatedEvent[] events) {
			foreach (ref e; events)
				e.translated = host_.injectAgentNameIntoSessionInit(e.translated, td.agentName);
			return filterTransientStatusEvents(events);
		};

		auto installStart = MonoTime.currTime;
		Nullable!PersistedHistoryBoundary[] persistedBoundaries;
		int[int] firstByLastLine;
		string completeClaudeVerdictContent;
		size_t claudeObservedBytes;
		ClaudeCodeAgent.HistoryPromptUuids claudePromptUuids;
		string[] ambiguousClaudePrompts;
		bool readClaudeFile;
		auto replayContent = (string content, string claudeVerdictContent) {
			auto claude = cast(ClaudeCodeAgent) ta;
			bool[string] reentered;
			auto replay = claude !is null && target.kind != TaskResourceKind.claude_subagent
				? claude.createHistoryReplay((int first, int last) {
					if (scratch !is null)
						firstByLastLine[last] = first;
				}, (string id) { reentered[id] = true; })
				: ta.createHistoryReplay(target);
			if (replay.flushHistoryReplay !is null)
			{
				assert(!target.isSession, "Continuing replay requires a resource target");
				auto feed = new ResourceHistoryReplay(replay);
				resourceLoad.replay = feed;
				return loadTaskHistoryContent(tid, content, delegate TranslatedEvent[](string row, int lineNum) {
					feed.lineNum = lineNum;
					feed.recordRow(row);
					return stripTransientStatus(feed.replay.translateHistoryLine(row, lineNum));
				});
			}
			auto inactiveLines = ta.inactiveHistoryLines(content, jsonlPath, target);
			queueClassification = ClaudeQueueClassification.init;
			queueOutcomeTargets = null;
			TranslatedEvent[][int] queueOriginUpdates;
			if (ta.driver == AgentDriver.claude && (readClaudeFile || content.length > 0))
			{
				auto verdictContent = readClaudeFile ? claudeVerdictContent : completeJsonlPrefix(content);
				claudePromptUuids = ClaudeCodeAgent.historyPromptUuids(verdictContent,
					(string uuid) { ambiguousClaudePrompts ~= uuid; });
				completeClaudeVerdictContent = verdictContent;
			}
			if (ta.driver == AgentDriver.claude && content.length > 0)
			{
				queueClassification = classifyClaudeQueueRecords(content, inactiveLines, jsonlPath);
				foreach (enqueueLine, outcome; queueClassification.outcomes)
					if (outcome.kind != ClaudeQueueOutcomeKind.queued)
					{
						auto enqueueUuid = format!"enqueue-%d"(enqueueLine);
						queueOutcomeTargets[outcome.line] ~= enqueueUuid;
						// Claude 2.1.330 sends no live user echo for native task notifications.
						if (outcome.originLine > outcome.line)
							queueOriginUpdates[outcome.originLine] ~= TranslatedEvent(
								toJson(UserMessageOriginEvent(uuid: enqueueUuid, native_uuid: outcome.nativeUuid,
									native_origin: outcome.nativeOrigin)), null, AbsTime.init, outcome.originLine);
					}
			}

			if (scratch !is null)
			{
				scratch.ineligible = inactiveLines.dup;
				foreach (line, _; queueClassification.duplicateRows)
					scratch.ineligible[line] = true;
			}
			auto loaded = loadTaskHistoryContent(tid, content, delegate TranslatedEvent[](string line, int lineNum) {
				if (!replayHistoryRowEligible(line, (lineNum in inactiveLines) !is null,
					(lineNum in queueClassification.duplicateRows) !is null))
					return [];
				auto confirmations = queueConfirmations(queueClassification.outcomes,
					queueOutcomeTargets, lineNum);
				QueueOperationProbe op;
				if (parseQueueOperation(line, op))
				{
					TranslatedEvent[] closed;
					try closed = replay.translateHistoryLine(line, lineNum);
					catch (Exception error)
						throw new ClaudeHistoryError("Failed to translate Claude queue operation: " ~ error.msg,
							lineNum, "timestamp");
					if (op.operation == "enqueue")
					{
						hasQueueOps = true;
						auto enqueueUuid = format!"enqueue-%d"(lineNum);
						auto synEv = buildSyntheticUserEvent(op.content, false, true);
						synEv.uuid = enqueueUuid;
						return stripTransientStatus(closed ~ [TranslatedEvent(
							toJsonWithSyntheticUserMeta(op.content, synEv, tid),
							line, AbsTime.init, lineNum)]);
					}
					return stripTransientStatus(closed ~ confirmations);
				}
				if (confirmations.length > 0)
				{
					// The consumption echo is the canonical message record:
					// emit it exactly as the pre-queue-primary pipeline did
					// (anchors, checkpoints and truncation semantics attach to
					// it), preceded by the confirmation that tells the UI to
					// drop the provisional enqueue-emitted bubble.
					TranslatedEvent[] events;
					try
						events = replay.translateHistoryLine(line, lineNum);
					catch (Exception error)
						throw new ClaudeHistoryError("Failed to translate Claude queue echo: " ~ error.msg, lineNum, "timestamp");
					auto merged = lineNum in queueClassification.mergedSendUuids;
					assert(confirmations.length == 1 + (merged is null ? 0 : (*merged).length),
						"one confirmation is required per consumed send");
					@JSONPartial static struct EchoProbe
					{
						string type;
						@JSONOptional string item_type;
						@JSONOptional string uuid;
					}
					foreach (i, ref event; events)
					{
						auto echo = translatedEventAs!EchoProbe(event.translated);
						if (echo.type != "item/started" || echo.item_type != "user_message")
							continue;
						foreach (ref confirmation; confirmations)
						{
							auto consumed = translatedEventAs!UserMessageConsumedEvent(confirmation.translated);
							assert(consumed.consumed_as == "turn_start",
								"queue echo can only confirm turn starts");
							import cydo.agent.drivers.claude_history_user : isCanonicalClaudeQueueUuid;
							if (isCanonicalClaudeQueueUuid(echo.uuid))
							{
								consumed.native_uuid = echo.uuid;
								confirmation.translated = toJson(consumed);
							}
						}
						// Legacy echoes need the enqueue identity for reload matching,
						// without advertising an editable UUID for the persisted row.
						if (echo.uuid.length == 0)
						{
							assert(confirmations.length == 1);
							auto consumed = translatedEventAs!UserMessageConsumedEvent(confirmations[0].translated);
							event.translated = event.translated[0 .. $ - 1]
								~ `,"native_submission_uuid":` ~ toJson(consumed.uuid) ~ "}";
						}
						return stripTransientStatus(events[0 .. i] ~ confirmations ~ events[i .. $]);
					}
					throw new ClaudeHistoryError("Claude queue echo did not translate to a user message", lineNum, "message.content");
				}
				if (recoverHistoryRows && ta.isHistoryPrompt(line))
					userMsgFromJsonl++;
				return stripTransientStatus(replay.translateHistoryLine(line, lineNum)
					~ queueOriginUpdates.get(lineNum, null));
			}, replay.finishHistoryReplay);
			persistedBoundaries.length = loaded.rawSource.length;
			bool[string] claudeAnchors;
			foreach (i, raw; loaded.rawSource)
			{
				auto line = loaded.sourceLine[i];
				if (raw.length == 0 || line == 0)
					continue;
				auto boundaries = ta.extractPersistedHistoryBoundaries(raw, line - 1);
				if (boundaries.length != 1)
					continue;
				auto boundary = boundaries[0];
				TaskEnvelope!HistoryBoundaryEvent view;
				loaded.history[i].enter((scope const(ubyte)[] bytes) {
					view = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
				});
				if (view.isUnconfirmed)
					continue;
				auto probe = view.event;
				// A turn opener's boundary belongs to its canonical echo; a
				// withdrawn message has left the conversation.
				if (boundary.kind == PersistedHistoryBoundaryKind.provisional_user
					&& boundary.sourceLine in queueClassification.outcomes
					&& (queueClassification.outcomes[boundary.sourceLine].kind == ClaudeQueueOutcomeKind.turnStart
						|| queueClassification.outcomes[boundary.sourceLine].kind == ClaudeQueueOutcomeKind.cancelled))
				{
					tracef("queue replay: suppressing boundary %s", boundary.anchor);
					continue;
				}
				auto isProvisionalUser = probe.type == "item/started"
					&& probe.item_type == "user_message" && probe.pending
					&& !probe.is_meta && !probe.is_synthetic && !probe.is_sidechain
					&& probe.parent_tool_use_id.length == 0
					&& boundary.anchor.startsWith("enqueue-");
				auto isTurn = probe.type == "turn/stop" && !probe.is_sidechain
					&& probe.parent_tool_use_id.length == 0;
				if ((boundary.kind == PersistedHistoryBoundaryKind.user && !probe.isConversationUser)
					|| (boundary.kind == PersistedHistoryBoundaryKind.provisional_user
						&& !isProvisionalUser)
					|| (boundary.kind == PersistedHistoryBoundaryKind.agent_turn && !isTurn))
					continue;
				validateReplayNativeIdentity(ta.driver,
					probe.uuid.length > 0 ? probe.uuid : probe.item_id, boundary);
				if (ta.driver == AgentDriver.claude)
				{
					if (boundary.kind == PersistedHistoryBoundaryKind.user)
					{
						auto ambiguous = claudePromptUuids.ambiguous(boundary.anchor);
						if (scratch !is null)
							scratch.lastUserAnchorAmbiguous = ambiguous;
						if (ambiguous)
						{
							auto rawView = readHistoryEnvelope(loaded.history[i]);
							auto event = markAmbiguousClaudePrompt(rawView.event, probe);
							loaded.history[i] = Data(toJson(TaskEventEnvelope(tid, rawView.ts, event)).representation);
							continue;
						}
					}
					// Reentered messages span other branches and have no sound suffix cut.
					if (boundary.kind == PersistedHistoryBoundaryKind.agent_turn && boundary.anchor in reentered)
						continue;
					if (boundary.anchor in claudeAnchors)
						throw new ClaudeHistoryError("Claude persisted history boundary anchor must be unique",
							line, claudeBoundaryField(boundary.kind));
					claudeAnchors[boundary.anchor] = true;
				}
				persistedBoundaries[i] = boundary;
			}
			return move(loaded);
		};
		JsonlTracker.ClaudePromptSeed seedClaudePromptVerdict;
		if (resourceLoad is null && scratch is null && ta !is null)
			seedClaudePromptVerdict = fileLoad is null ? captureFilePromptSeed(tid, access)
				: fileLoad.seedClaudePromptVerdict;
		auto job = fileHistoryJob(td, scratch is null ? access : scratchAccess,
			0, resourceLoad !is null, scratch !is null);
		auto translate = (FileHistoryRead result) {
			discoveries = result.discoveries;
			discoveredResources = result.discovered;
			claudeObservedBytes = result.claudeObservedBytes;
			readClaudeFile = result.readClaudeFile;
			auto loaded = replayContent(result.content, result.claudeVerdictContent);
			foreach (ref marker; result.markers)
				retainRewindMarker(tid, loaded, marker, persistedBoundaries);
			return move(loaded);
		};
		string historyLoadError;
		auto result = completedRead;
		auto readPrefix = (ulong maxBytes) {
			if (orphan || ta is null)
				return LoadedHistory.init;
			if (result is null)
			{
				job.maxBytes = maxBytes;
				result = scratch is null ? runFileHistoryJob(job) : runFileHistoryJob(job, scratch.content);
				installStart = MonoTime.currTime;
			}
			historyLoadError = result.historyLoadError;
			if (historyLoadError.length > 0)
				return LoadedHistory.init;
			try
				return translate(result);
			catch (ClaudeHistoryError error)
			{
				if (scratch !is null)
					throw error;
				historyLoadError = error.msg;
				return LoadedHistory.init;
			}
		};
		void finishBoundaries(TaskData* anchorSource,
			scope const(Data)* delegate(size_t) entryAt,
			scope void delegate(size_t, long, JSONFragment) replace)
		{
			foreach (i, candidate; persistedBoundaries)
				if (!candidate.isNull)
					replayHistoryBoundary(*entryAt(i), anchorSource, candidate.get, ta.driver,
						(long ts, JSONFragment event) { replace(i, ts, event); });
		}
		void finishReplay()
		{
			scope(exit)
				if (td.history.isLoaded)
					infof("Loaded history for task %d (%d events, %d ms read, %d ms install)",
						tid, td.history.length, result is null ? 0 : result.elapsed.total!"msecs",
						(MonoTime.currTime - installStart).total!"msecs");

			if (historyLoadError.length > 0)
			{
				if (host_.latchClaudeHistoryRejection is null || host_.latchClaudeHistoryRejection(tid))
					appendLoadDiagnostic(tid, "Failed to load session history", historyLoadError);
				rebuildVisibleTurnAnchors(tid);
				return;
			}

			rebuildHistoryIndexes(td);
			finishBoundaries(td, i => &td.history[i],
				(size_t i, long ts, JSONFragment event) {
					td.history.foldBoundaryBeforeDelivery(i, Data(toJson(TaskEventEnvelope(tid, ts, event)).representation));
				});

			if (readClaudeFile && seedClaudePromptVerdict.newerVerdict !is null)
			{
				auto current = seedClaudePromptVerdict.newerVerdict();
				if (!current.isNull)
					foreach (seq; 0 .. td.history.length)
					{
						if (!td.history.factsAt(seq).isConversationUser)
							continue;
						auto view = readHistoryEnvelope(td.history[seq]);
						auto probe = translatedEventAs!HistoryBoundaryEvent(view.event);
						if (current.get.ambiguous(probe.uuid))
						{
							auto event = markAmbiguousClaudePrompt(view.event, probe);
							if (event.json !is null)
								td.history.foldBoundaryBeforeDelivery(seq,
									Data(toJson(TaskEventEnvelope(tid, view.ts, event)).representation));
						}
					}
			}

			if (discoveredResources)
				host_.discoverResources(tid, discoveries);

			// Replay already withheld boundaries for ambiguous rows in its own verdict.
			if (readClaudeFile && seedClaudePromptVerdict.seed !is null)
				seedClaudePromptVerdict.seed(completeClaudeVerdictContent, claudeObservedBytes,
					claudePromptUuids, ambiguousClaudePrompts);

			if (orphan)
				appendLoadDiagnostic(tid, "Failed to load session history",
					buildOrphanAgentBody(td.agentName,
						host_.configuredAgentNames is null ? null : host_.configuredAgentNames()));

			if (scratch is null && recoverHistoryRows && !hasQueueOps && td.pendingSubmissions.length > userMsgFromJsonl)
			{
				import std.datetime : Clock;
				foreach (submission; td.pendingSubmissions[][cast(size_t) userMsgFromJsonl .. $])
				{
					// Claude already assigned an identity before delivery.
					auto uuid = submission.nativeUuid.length > 0
						? submission.nativeUuid : randomUUID().toString();
					auto text = submission.text;
					auto synEv = buildSyntheticUserEvent(text);
					synEv.uuid = uuid;
					auto translated = toJsonWithSyntheticUserMeta(text, synEv, tid);
					auto now = Clock.currStdTime;
					auto seq = td.history.appendLive(Data(toJson(TaskEventEnvelope(tid, now,
						JSONFragment(translated))).representation), null);
					auto probe = translatedEventAs!AnchorProbe(translated);
					registerVisibleTurnAnchor(td, seq, probe, () => RawHistorySource.primary(td.history.rawAt(seq)));
					td.history.contextOrder.establish(
						ContextOrder.target(probe.type, probe.item_type, probe.item_id, probe.uuid));
				}
			}
			publishReadyHistoryContext(td);
			if (scratch !is null)
				collectSnapshotBoundaries(*scratch, td.history, firstByLastLine);
			else if (ta !is null)
				host_.broadcastHistoryOperations(tid);
			return;
		}
		if (resourceLoad !is null)
			return settleResourceLoad(tid, resourceLoad, (ref ResourceOutcome outcome) {
				final switch (resolution.kind)
				{
				case TaskHistoryResolutionKind.access:
					if (readFailure !is null)
						throw readFailure;
					if (result is null)
						result = runFileHistoryJob(job);
					if (result.missing)
					{
						outcome.missing = true;
						break;
					}
					if (result.historyLoadError.length > 0)
						throw new Exception(result.historyLoadError);
					outcome.history = translate(result);
					if (resourceLoad.replay is null)
					{
						auto staged = &outcome.history;
						TaskData anchors;
						foreach (i, ref entry; staged.history)
							entry.enter((scope const(ubyte)[] bytes) {
								auto view = parseTaskEnvelope!AnchorProbe(bytes.as!(const(char)[]));
								if (view.isUnconfirmed)
									return;
								auto probe = view.event;
								registerVisibleTurnAnchor(&anchors, i, probe,
									() => access.target.kind == TaskResourceKind.claude_pre_undo
										? RawHistorySource.primary(staged.rawSource[i]) : staged.rawSource[i]);
							});
						finishBoundaries(&anchors, i => &staged.history[i],
							(size_t i, long ts, JSONFragment event) {
								staged.history[i] = Data(toJson(TaskEventEnvelope(tid, ts, event)).representation);
							});
						outcome.anchors = move(anchors.visibleTurnAnchors);
					}
					break;
				case TaskHistoryResolutionKind.unavailable:
					addUnavailableDiagnostic(tid, outcome.history, resolution.requireUnavailable());
					outcome.diagnostic = true;
					break;
				case TaskHistoryResolutionKind.missingResource:
					break;
				case TaskHistoryResolutionKind.noSession, TaskHistoryResolutionKind.orphanAgent:
					assert(0, "Expected a virtual history resolution");
				}
			});

		if (fileLoad is null)
		{
			if (!td.history.load(readPrefix))
				return false;
		}
		else
		{
			auto loaded = readPrefix(0);
			if (!td.history.completeFileLoad(fileLoad.generation, loaded))
				return false;
		}
		finishReplay();
		return true;
	}

	private void replayHistoryBoundary(TaskData* td, size_t seq,
		const ref PersistedHistoryBoundary candidate, AgentDriver driver)
	{
		replayHistoryBoundary(td.history[seq], td, candidate, driver,
			(long ts, JSONFragment event) {
				td.history.foldBoundaryBeforeDelivery(seq, Data(toJson(TaskEventEnvelope(td.tid, ts, event)).representation));
			});
	}

	private static void replayHistoryBoundary(ref const(Data) entry, TaskData* anchorSource,
		const ref PersistedHistoryBoundary candidate, AgentDriver driver,
		scope void delegate(long ts, JSONFragment event) replace)
	{
		JSONFragment event;
		long ts;
		entry.enter((scope const(ubyte)[] bytes) {
			auto envelope = bytes.as!(const(char)[]);
			auto view = parseRawTaskEnvelope(envelope);
			if (view.isUnconfirmed)
				return;
			auto probe = translatedEventAs!HistoryBoundaryEvent(view.event);
			string checkpointUuid = candidate.checkpointUuid;
			if (driver == AgentDriver.claude
				&& candidate.kind == PersistedHistoryBoundaryKind.user)
				checkpointUuid = anchorSource.visibleTurnAnchors.checkpointUuidForAnchor(candidate.anchor);
			event = validatedHistoryBoundary(view.event, probe, HistoryBoundary(candidate.anchor,
				candidate.kind == PersistedHistoryBoundaryKind.user
					? HistoryBoundaryKind.user
					: candidate.kind == PersistedHistoryBoundaryKind.provisional_user
						? HistoryBoundaryKind.provisional_user : HistoryBoundaryKind.agent_turn,
				checkpointUuid));
			ts = view.ts;
		});
		if (event.json !is null)
			replace(ts, event);
	}

	HistorySnapshot readHistorySnapshot(int tid, HistoryAccess access)
	{
		assert(!access.isDriverServed, "History snapshots require file-backed history");
		return validateHistorySnapshot(tid, access, cast(string) (access.byteLimit.isNull
			? read(access.path) : read(access.path, cast(size_t) access.byteLimit.get)));
	}

	HistorySnapshot validateHistorySnapshot(int tid, HistoryAccess access, string bytes)
	{
		assert(!access.isDriverServed, "History snapshots require file-backed history");
		auto source = host_.getTask(tid);
		assert(source !is null, "History snapshots require an existing task");

		HistorySnapshot result;
		result.content = completeJsonlPrefix(bytes);
		result.hasPartialTail = result.content.length != bytes.length;
		auto scratch = TaskData(tid, source.workspace, source.projectPath);
		scratch.agentSessionId = access.sessionId;
		scratch.agentName = source.agentName;
		scratch.worktreeTid = source.worktreeTid;
		import std.conv : to;
		scratch.history.configureDriver(to!string(access.agent.driver));
		scratch.history.reset(Watermark.atBytes(result.content.length));

		auto snapshotHost = host_;
		snapshotHost.getTask = (int candidateTid) => candidateTid == tid ? &scratch : null;
		snapshotHost.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
		snapshotHost.broadcastHistoryOperations = (int) {};
		snapshotHost.captureClaudePromptSeed = null;
		auto pipeline = new HistoryEventPipeline(snapshotHost);
		pipeline.loadFileHistory(tid, &scratch, TaskHistoryResolution.noSession(), false, null, &result, access);
		return result;
	}

	private static void collectSnapshotBoundaries(ref HistorySnapshot snapshot, ref HistoryStore history,
		const int[int] firstByLastLine = null)
	{
		bool userBefore;
		foreach (i, ref const(Data) entry; history)
		{
			auto facts = history.factsAt(i);
			if (!facts.mayCarryHistoryBoundary)
				continue;
			TaskEnvelope!HistoryBoundaryEvent view;
			entry.enter((scope const(ubyte)[] bytes) {
				view = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
			});
			auto event = view.event;
			if (event.history_boundary.anchor.length > 0)
			{
				auto line = history.sourceLineAt(i);
				snapshot.boundaries ~= HistorySnapshotBoundary(event.history_boundary,
					!userBefore, firstByLastLine.get(line, line), line);
			}
			userBefore |= facts.isConversationUser;
		}
	}

	version (unittest)
	private static HistorySnapshotBoundary[] collectSnapshotBoundariesByParse(ref HistoryStore history,
		const int[int] firstByLastLine)
	{
		HistorySnapshotBoundary[] boundaries;
		bool userBefore;
		foreach (i, ref const(Data) entry; history)
		{
			TaskEnvelope!HistoryBoundaryEvent view;
			entry.enter((scope const(ubyte)[] bytes) {
				view = parseTaskEnvelope!HistoryBoundaryEvent(bytes.as!(const(char)[]));
			});
			if (view.isUnconfirmed)
				continue;
			auto event = view.event;
			if (event.history_boundary.anchor.length > 0)
			{
				auto line = history.sourceLineAt(i);
				boundaries ~= HistorySnapshotBoundary(event.history_boundary,
					!userBefore, firstByLastLine.get(line, line), line);
			}
			userBefore = userBefore || event.isConversationUser;
		}
		return boundaries;
	}

	version (unittest)
	private static void assertSnapshotBoundariesMatchParse(const ref HistorySnapshot snapshot,
		ref HistoryStore history, const int[int] firstByLastLine)
	{
		assert(snapshot.boundaries == collectSnapshotBoundariesByParse(history, firstByLastLine));
	}

	private static string claudeBoundaryField(PersistedHistoryBoundaryKind kind)
	{
		return kind == PersistedHistoryBoundaryKind.agent_turn ? "message.id"
			: kind == PersistedHistoryBoundaryKind.provisional_user ? "operation" : "uuid";
	}

	private static void validateReplayNativeIdentity(AgentDriver driver, string identity,
		PersistedHistoryBoundary boundary)
	{
		import std.algorithm : startsWith;
		auto anchor = boundary.anchor;
		if (identity.length == 0 || anchor.startsWith("line:") || anchor.startsWith("enqueue-"))
			return;
		if (driver == AgentDriver.claude && identity != anchor)
			throw new ClaudeHistoryError("Replayed native history identity does not match its persisted boundary",
				boundary.sourceLine, claudeBoundaryField(boundary.kind));
	}


	void handleRequestHistory(Client ws, int tid,
		size_t maxEvents = 0, size_t startBefore = 0,
		ResolveHistoryPreview resolvePreview = null, Nullable!ResumePoint resume = Nullable!ResumePoint.init)
	{
		auto td = tid >= 0 ? host_.getTask(tid) : null;
		if (td is null)
		{
			rejectHistoryRequest(ws, tid, "Task history is unavailable");
			return;
		}
		const generation = td.history.deliveryGeneration;
		const delivery = host_.lastHistoryDelivery is null
			? Nullable!HistoryReplayDelivery.init : host_.lastHistoryDelivery(ws, tid);
		const olderDelivery = !delivery.isNull && delivery.get.generation != generation;
		const constraint = olderDelivery && startBefore <= delivery.get.length ? 0 : startBefore;
		auto reply = new HistoryReply(ws, host_.sendTo);
		const expireOnReset = !delivery.isNull && !olderDelivery
			&& td.history.isLoaded && startBefore <= td.history.length;
		bool terminal;
		enqueueHistory(tid, () {
			if (!host_.clientConnected(ws))
				return;
			if (!resume.isNull)
			{
				auto current = host_.getTask(tid);
				if (current !is null)
				{
					auto reason = resumeFallback(ws, current, maxEvents, resume.get);
					if (reason is null)
					{
						sendResume(reply, current, resume.get, terminal);
						return;
					}
					infof("History resume fallback for task %d: %s", tid, reason);
				}
			}
			sendHistory(reply, tid, maxEvents, constraint, generation, expireOnReset, terminal);
		}, (string message) {
			warningf(terminal ? "Post-replay history publication failed for task %d: %s"
				: "History request failed for task %d: %s", tid, message);
			if (!terminal && host_.clientConnected(ws))
			{
				sendHistoryRequestError(ws, tid, message);
				publishAfterHistoryError(tid, reply);
			}
		}, resolvePreview, reply);
	}

	void rejectHistoryRequest(Client ws, int tid, string message)
	{
		auto reply = new HistoryReply(ws, host_.sendTo);
		void sendError()
		{
			if (host_.clientConnected(ws))
			{
				sendHistoryRequestError(ws, tid, message);
				publishAfterHistoryError(tid, reply);
			}
		}

		if (auto queue = tid in historyQueues_)
		{
			(*queue).pending ~= PendingHistory(&sendError, null, false, reply,
				message => warningf("History rejection failed for task %d: %s", tid, message));
			drainHistoryQueue(tid, *queue);
		}
		else
			sendError();
	}

	private void publishAfterHistoryError(int tid, HistoryReply reply)
	{
		auto ws = reply.requester;
		// A failed initial reply did not establish the history prefix.
		if (host_.isSubscribed is null || !host_.isSubscribed(ws, tid))
			return;
		auto task = host_.getTask(tid);
		if (!task.history.hasPendingResourceReload || hasResourceGeneration(ws, task))
			reply.publishOmitted(task.history);
	}

	private void sendHistoryRequestError(Client ws, int tid, string message)
	{
		host_.sendTo(ws, Data(toJson(ErrorMessage("error", message, tid, ErrorOperation.request_history)).representation));
	}

	private SequencedFrame sequencedFrame(TaskData* td, size_t seq, bool replay)
	{
		auto stored = td.history.replayFrameAt(seq);
		auto view = readHistoryEnvelope(stored);
		if (view.isUnconfirmed)
			return sequencedFrame(td, seq, view.ts, null, cast(string) stored.toGC());
		auto event = replay ? host_.normalizeKnownSystemMessageMeta(view.event, td.tid) : view.event;
		return sequencedFrame(td, seq, view.ts, event);
	}

	private SequencedFrame sequencedFrame(TaskData* td, size_t seq, long ts, string event, string receipt = null)
	{
		td.history.noteDelivered();
		auto base = td.history.baseAt(seq);
		auto cursor = td.history.deltaLengthAt(seq);
		auto payload = receipt is null
			? Data(toJson(historyFrame(td.tid, seq, ts, JSONFragment(event), base, cursor)).representation)
			: Data(sequencedUserReceipt(receipt, seq, base).representation);
		return SequencedFrame(seq, payload, cursor);
	}

	private string resumeFallback(Client ws, TaskData* td, size_t maxEvents, const ref ResumePoint resume)
	{
		if (resume.epoch != epoch_)
			return "server epoch mismatch";
		if (resume.generation != td.history.deliveryGeneration)
			return "history generation mismatch";
		const len = td.history.length;
		const from = cast(size_t) resume.length;
		if (from > len)
			return "checkpoint length exceeds history length";
		auto deltaLength = from == 0 ? Nullable!ulong.init : td.history.deltaLengthAt(from - 1);
		if (deltaLength.isNull != resume.cursor.isNull
			|| (!resume.cursor.isNull && !td.history.isIssued(from - 1, resume.cursor.get)))
			return "checkpoint cursor does not match an issued history cursor";
		if (maxEvents > 0 && len - from > maxEvents)
			return "history suffix exceeds replay budget";
		if (host_.isSubscribed !is null && host_.isSubscribed(ws, td.tid))
			return "socket is already subscribed";
		if (td.status == TaskStatus.importable)
			return "importable history preview";
		return null;
	}

	private void sendResume(HistoryReply reply, TaskData* td, const ref ResumePoint resume, ref bool terminal)
	{
		const len = td.history.length;
		const from = cast(size_t) resume.length;
		SequencedFrame[] frames;
		if (!resume.cursor.isNull)
		{
			const seq = from - 1;
			const cursor = resume.cursor.get;
			const end = td.history.deltaLengthAt(seq).get;
			if (cursor < end)
			{
				auto stored = td.history.replayFrameAt(seq);
				auto view = readHistoryEnvelope(stored);
				auto span = deltaContentSpan(view.event);
				auto decoded = jsonParse!string(view.event[span.start .. span.end]);
				assert(decoded.length == end);
				auto tail = spliceDeltaContent(view.event, span, decoded[cursor .. end]);
				frames ~= sequencedFrame(td, seq, view.ts, tail);
			}
		}
		foreach (seq; from .. len)
			frames ~= sequencedFrame(td, seq, true);
		auto header = TaskHistoryResumeMessage("task_history_resume", td.tid, epoch_,
			td.history.deliveryGeneration, resume.length, cast(int) len,
			replayOutline(td, resume.window_start));
		sendHistoryBundle(reply, td, len, Data(toJson(header).representation), frames, terminal, null);
	}

	private void sendHistory(HistoryReply reply, int tid, size_t maxEvents,
		size_t startBefore, ulong generation, bool expireOnReset, ref bool terminal)
	{
		auto ws = reply.requester;
		auto td = host_.getTask(tid);
		if (td is null)
		{
			terminal = true;
			sendHistoryRequestError(ws, tid, "Task history is unavailable");
			publishAfterHistoryError(tid, reply);
			return;
		}

		// A queued expansion belongs to the lineage at enqueue time.
		const constraint = expireOnReset && generation != td.history.deliveryGeneration ? 0 : startBefore;
		const len = td.history.length;
		if (constraint > len)
		{
			terminal = true;
			sendHistoryRequestError(ws, tid, "History start_before exceeds history length");
			publishAfterHistoryError(tid, reply);
			return;
		}

		import std.datetime.stopwatch : StopWatch;
		StopWatch selection;
		selection.start();
		auto window = selectReplayWindow(td.history, maxEvents, constraint);
		selection.stop();
		StopWatch outlineBuild;
		outlineBuild.start();
		auto outline = replayOutline(td, window.start);
		outlineBuild.stop();

		const frames = window.context.length + len - window.start;
		SequencedFrame[] replay;

		size_t bytesSent;
		void sendFrame(size_t i)
		{
			auto outgoing = sequencedFrame(td, i, true);
			replay ~= outgoing;
			bytesSent += outgoing.data.length;
		}
		foreach (i; window.context)
			sendFrame(i);
		foreach (i; window.start .. len)
			sendFrame(i);

		infof("Replayed history for task %d (start %d/%d, %d context, %d frames, %d bytes, %d ms selection, %d μs outline)",
			tid, window.start, len, window.context.length, frames, bytesSent,
			selection.peek.total!"msecs", outlineBuild.peek.total!"usecs");

		auto header = TaskHistoryStartMessage("task_history_start", tid,
			cast(int) frames, cast(int) window.start, cast(int) len,
			window.userBeforeWindow, outline, epoch_, td.history.deliveryGeneration);
		sendHistoryBundle(reply, td, len, Data(toJson(header).representation), replay, terminal, &window);
	}

	void handleLocateQuestionEvent(Client ws, int tid, string text)
	{
		import cydo.protocol : LocateQuestionEventRequest, QuestionEventLocationMessage;

		LocateQuestionEventRequest request;
		try
		{
			request = jsonParse!LocateQuestionEventRequest(text);
		}
		catch (Exception)
		{
			// The protocol parser reports decode errors as Exception.
			request = LocateQuestionEventRequest.init;
		}
		if (tid <= 0 || request.tid != tid || request.event.qid <= 0 || !request.correlation_id.length)
		{
			host_.sendTo(ws, Data(toJson(ErrorMessage("error", "Invalid question event request",
				tid, ErrorOperation.locate_question_event)).representation));
			return;
		}
		auto td = host_.getTask(tid);
		if (td is null || !td.history.isLoaded)
		{
			host_.sendTo(ws, Data(toJson(ErrorMessage("error", "Task history is unavailable",
				tid, ErrorOperation.locate_question_event)).representation));
			return;
		}
		auto origin = locateQuestionEvent(td.history, request.event,
			(ref const UserEventInput event) => host_.replayMetaJson(event, tid));
		host_.sendTo(ws, Data(toJson(QuestionEventLocationMessage(tid: tid, event: request.event,
			origin: origin, epoch: epoch_, generation: td.history.deliveryGeneration,
			correlation_id: request.correlation_id, length: cast(int) td.history.length)).representation));
	}

	private HistoryOutlineEntry[] replayOutline(TaskData* td, size_t windowStart)
	{
		return windowStart ? historyOutline(td.history, windowStart,
			(ref const UserEventInput event) => host_.replayMetaJson(event, td.tid)) : null;
	}

	private void sendHistoryBundle(HistoryReply reply, TaskData* td, size_t len,
		Data header, SequencedFrame[] frames, ref bool terminal, ReplayWindow* window)
	{
		const tid = td.tid;
		const generation = td.history.deliveryGeneration;
		auto state = host_.taskState(tid);
		auto resolution = td.resource.isVirtual ? td.history.resourceResolution
			: host_.resolveTaskHistory(tid);
		if (resolution.kind == TaskHistoryResolutionKind.access)
			state.history_operations = host_.historyOperations(tid, resolution.requireAccess().agent);
		auto snapshot = Data(toJson(state).representation);

		if (window is null)
			reply.assertCoveredByResume(len);

		auto ws = reply.requester;
		host_.sendTo(ws, header);
		foreach (ref frame; frames)
			frame.enqueue(ws, td.history, host_.sendTo);
		host_.sendTo(ws, snapshot);
		host_.sendTo(ws, Data(toJson(TaskHistoryEndMessage("task_history_end", tid)).representation));
		terminal = true;
		if (window !is null)
			reply.publishOmitted(td.history, *window, len);
		if (host_.recordHistoryDelivery !is null)
			host_.recordHistoryDelivery(ws, tid, HistoryReplayDelivery(generation, len));
		host_.subscribe(ws, tid, state.history_operations, generation);
	}

	void appendUnconfirmedUserMessage(int tid, const(ContentBlock)[] content,
		const(ContentBlock)[] broadcastContent = null, const(CydoMeta)[] cydoMeta = null,
		string nonce = null, string nativeUuid = null, string browserNonce = null, bool agentAcked = false,
		bool copilot = false)
	{
		import cydo.protocol : ItemStartedEvent;

		auto td = host_.getTask(tid);
		if (td is null)
			return;

		auto uiContent = broadcastContent !is null ? broadcastContent : content;
		ItemStartedEvent ev;
		ev.item_id = "cc-user-msg";
		ev.item_type = "user_message";
		ev.text = extractContentText(uiContent);
		ev.content = uiContent.dup;
		ev.pending = true;
		foreach (ref part; cydoMeta)
		{
			string[string] vars;
			foreach (key, value; part.vars)
				vars[key] = value;
			ev.meta ~= CydoMeta(part.label, vars, part.bodyVar, part.bodyMarkdown, part.severity,
				part.text, part.tid, part.source_event);
		}
		auto userEvent = toJson(ev);
		auto envelope = UnconfirmedUserEventEnvelope(tid, JSONFragment(userEvent), nonce, browserNonce, nativeUuid, agentAcked);
		auto data = Data(toJson(envelope).representation);
		// A driver read only starts. Its replay delivers the buffered receipt.
		const driverResource = td.resource.isVirtual && td.resource.kind != TaskResourceKind.claude_subagent
			&& td.resource.kind != TaskResourceKind.claude_pre_undo;
		if (driverResource || td.history.isDriverServed)
			enqueueHistory(tid, () {}, null);
		else
			ensureHistoryLoaded(tid);
		td = host_.getTask(tid);
		if (td is null)
			return;
		if (nativeUuid.length > 0)
			td.publishNativeSubmissionReceipt(nativeUuid, td.history.generation);
		appendAndPublishReceipt(td, data, null, agentAcked);
		if (!copilot)
			td.pendingSubmissions ~= PendingSubmission(ev.text, nativeUuid);
	}

	void appendHarnessAcknowledgement(int tid, string nativeUuid, string rawLine)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		try
		{
			auto observation = td.observeNativeQueued(nativeUuid, td.history.generation);
			if (!observation.found)
				return;
			enum userEvent = `{"type":"item/started","item_type":"user_message","pending":true}`;
			auto envelope = UnconfirmedUserEventEnvelope(tid, JSONFragment(userEvent),
				observation.correlationId, null, nativeUuid, true);
			appendAndPublishReceipt(td, Data(toJson(envelope).representation), rawLine, false);
		}
		catch (SendOrderingViolation e)
		{
			reportSendOrderingViolation(tid, e);
		}
	}

	void reportSendOrderingViolation(int tid, SendOrderingViolation e)
	{
		errorf("Send ordering violation: %s", e.msg);
		appendTaskDiagnostic(tid, "Send ordering violation", e.msg);
	}

	private void appendAndPublishReceipt(TaskData* td, Data data, string raw, bool acceptedReceipt)
	{
		auto tid = td.tid;
		auto seq = td.history.appendLive(data, raw, acceptedReceipt);
		auto queue = tid in historyQueues_;
		if (seq != cast(size_t) -1 && (!td.history.isDriverServed || queue is null || !(*queue).completingLoad))
		{
			auto frame = sequencedFrame(td, seq, false);
			host_.sendToSubscribed(tid, frame.data, Nullable!ulong(td.history.deliveryGeneration), null);
		}
	}

	void emitTitleGenerationFailure(int tid, string text)
	{
		import cydo.protocol : ProcessStderrEvent;

		ProcessStderrEvent ev;
		ev.text = text;
		appendTaskEvent(tid, TranslatedEvent(toJson(ev), null));
	}

	/// An event CyDo emits about the task outside any session's output.
	/// No durable source reproduces it, so it survives reloads.
	void appendTaskEvent(int tid, TranslatedEvent ev)
	{
		import std.datetime : Clock;

		if (ev.ts == AbsTime.init)
			ev.ts = AbsTime(Clock.currStdTime);
		appendAndBroadcastTaskEvent(tid, ev, retention: HistoryEventRetention.task);
	}

	void appendTaskDiagnostic(int tid, string subject, string body)
	{
		appendDiagnostic(tid, subject, body, HistoryEventRetention.task);
	}

	void retainTaskDiagnostic(int tid, string subject, string body)
	{
		appendDiagnostic(tid, subject, body, HistoryEventRetention.task, false);
	}

	void appendLoadDiagnostic(int tid, string subject, string body)
	{
		appendDiagnostic(tid, subject, body, HistoryEventRetention.generation);
	}

	private void appendDiagnostic(int tid, string subject, string body, HistoryEventRetention retention, bool publish = true)
	{
		import std.datetime : Clock;

		if (host_.getTask(tid) is null)
			return;
		appendAndBroadcastTaskEvent(tid, TranslatedEvent(
			host_.makeTaskDiagnosticEventJson(subject, body), null, AbsTime(Clock.currStdTime)),
			retention: retention, publish: publish);
	}

	private static bool isSessionInit(const(char)[] event)
	{
		return translatedEventAs!HistoryBoundaryEvent(event).type == "session/init";
	}

	private static bool envelopeHasSessionInit(const(char)[] envelope)
	{
		auto view = parseRawTaskEnvelope(envelope);
		return !view.isUnconfirmed && isSessionInit(view.event);
	}

	@JSONPartial private static struct LiveEventProbe
	{
		string type;
		@JSONOptional string item_type, item_id, uuid, parent_tool_use_id, status, delta_type;
		@JSONOptional string correlation_id, permission_mode;
		@JSONOptional bool is_meta, is_steering, pending, is_sidechain, is_replay;
	}

	bool appendResourceRows(int tid, string[] rows)
	{
		auto task = host_.getTask(tid);
		assert(task.resource.isVirtual);
		if (!rows.length)
			return true;
		if (!task.history.resourceTail.holds)
			return false;
		// Rows accepted while a live run holds are the subagent's own live writes; cold loads and diagnostics never reach here.
		host_.resourceFeedActivity(tid);
		if (auto load = tid in resourceLoads_)
		{
			(*load).bufferedFeeds ~= rows;
			return true;
		}
		auto feed = task.history.resourceReplay;
		if (feed is null)
			return true;
		auto generation = task.history.generation;
		translateResourceRows(feed, rows, (TranslatedEvent event) {
			if (task.history.generation != generation)
				return false;
			appendResourceFeedEvent(tid, event);
			return task.history.generation == generation;
		});
		return true;
	}

	private static void translateResourceRows(ResourceHistoryReplay feed, string[] rows,
		scope bool delegate(TranslatedEvent) appendEvent)
	{
		foreach (row; rows)
			if (feed.recordRow(row))
				foreach (event; feed.replay.translateHistoryLine(row, ++feed.lineNum))
					if (!appendEvent(event))
						return;
	}

	struct ResourceRunUpdate
	{
		private ResourceRunTail tail;
		private bool invalidate;
		@property ResourceRunState state() const { return tail.state; }
	}

	ResourceRunUpdate prepareResourceRun(TaskData* task, ResourceDiscovery discovery)
	{
		ResourceRunUpdate update;
		if (task !is null)
			update.tail = task.history.resourceTail;
		assert(!runStateFromOwnerHost(discovery.resource.kind));
		if (discovery.runId.length)
			update.invalidate = update.tail.observe(discovery.runId, discovery.runState).invalidate;
		else
		{
			auto previous = update.tail.state;
			update.tail.observeWithoutRun(discovery.runState);
			update.invalidate = update.tail.state != previous;
		}
		return update;
	}

	void applyResourceRun(int tid, ResourceRunUpdate update)
	{
		auto task = host_.getTask(tid);
		assert(task.resource.isVirtual);
		task.mutateResourceTail((ref ResourceRunTail tail) { tail = update.tail; });
		if (update.invalidate && (task.history.isLoaded || tid in resourceLoads_))
			resolveResource(tid, invalidate: true);
	}

	void resourceRouteAttached(int tid)
	{
		auto task = host_.getTask(tid);
		assert(task.resource.isVirtual);
		if (task.history.needsResourceRecheck || tid in resourceLoads_)
			resolveResource(tid, invalidate: true);
	}

	void resourceHistoryStale(int tid)
	{
		auto task = host_.getTask(tid);
		if (task.history.isLoaded || tid in resourceLoads_)
			resolveResource(tid, invalidate: true);
	}

	void resourceHistoryUndone(int tid, string undoAnchor)
	{
		resolveResource(tid, true, TaskReloadReason.undo, undoAnchor);
	}

	version (unittest)
	void observeResourceRun(int tid, string runId, ResourceRunState state)
	{
		auto task = host_.getTask(tid);
		applyResourceRun(tid, prepareResourceRun(task,
			ResourceDiscovery(resource: task.resource, runId: runId, runState: state)));
	}

	void deliverResourceRun(int tid)
	{
		auto task = host_.getTask(tid);
		assert(task.resource.isVirtual);
		if (task.mutateResourceTail((ref ResourceRunTail tail) => tail.deliver()))
			settleResourceRun(task);
	}

	void releaseResourceRun(int tid)
	{
		auto task = host_.getTask(tid);
		assert(task.resource.isVirtual);
		if (task.mutateResourceTail((ref ResourceRunTail tail) => tail.release()))
			settleResourceRun(task);
	}

	private void settleResourceRun(TaskData* task)
	{
		host_.resourceFeedActivity(task.tid);
		if (task.tid in resourceLoads_)
			return;
		auto feed = task.history.resourceReplay;
		if (feed is null)
			return;
		auto generation = task.history.generation;
		foreach (event; feed.replay.flushHistoryReplay())
		{
			if (task.history.generation != generation)
				return;
			appendResourceFeedEvent(task.tid, event);
		}
	}

	void awaitRouteReceipt(int tid, string correlation, void delegate() accept)
	{
		auto acceptances = &routeReceiptAcceptances_.require(tid);
		assert(correlation !in *acceptances);
		(*acceptances)[correlation] = accept;
	}

	bool takeRouteReceipt(int tid, string correlation)
	{
		auto acceptances = tid in routeReceiptAcceptances_;
		if (acceptances is null || !(*acceptances).remove(correlation))
			return false;
		if ((*acceptances).length == 0)
			routeReceiptAcceptances_.remove(tid);
		return true;
	}

	void appendLive(int tid, TranslatedEvent event)
	{
		appendResourceFeedEvent(tid, event, recordActivity: true);
	}

	private void appendResourceFeedEvent(int tid, TranslatedEvent event, bool recordActivity = false)
	{
		normalizeIngress(tid, event);
		auto probe = translatedEventAs!LiveEventProbe(event.translated);
		const canonicalEcho = probe.type == "item/started" && probe.item_type == "user_message"
			&& !probe.is_meta && !probe.pending && !probe.is_replay && probe.correlation_id.length;
		// Commit before reading the destination generation. Acceptance may
		// resolve the resource again and synchronously reset its history.
		if (auto acceptances = tid in routeReceiptAcceptances_)
			if (auto registered = probe.correlation_id in *acceptances)
			{
				assert(probe.type != "user_message/consumed",
					"Route reported user message consumption before its canonical echo");
				if (canonicalEcho)
				{
					auto accept = *registered;
					takeRouteReceipt(tid, probe.correlation_id);
					accept();
				}
			}

		auto task = host_.getTask(tid);
		assert(task.resource.isVirtual);
		if (task.history.resourceResolution.kind != TaskHistoryResolutionKind.access)
			return;
		if (canonicalEcho && task.history.holdsAcceptedReceipt(probe.correlation_id))
			event.translated = withBrowserNonce(event.translated, probe.correlation_id);
		auto payload = JSONFragment(event.translated);
		auto ts = event.ts.stdTime;
		auto envelope = Data(toJson(TaskEventEnvelope(tid, ts, payload)).representation);
		auto seq = task.history.appendLive(envelope, event.raw);
		publishResourceEvent(task, seq, event);
		if (recordActivity)
			host_.resourceFeedActivity(tid);
		if (event.turnBoundary.anchor.length > 0)
			attachTurnBoundary(tid, task, event.turnBoundary);
		if (event.userBoundary.anchor.length > 0)
			attachUserBoundary(tid, task, event.userBoundary);
	}

	void retainResourceDiagnostic(int tid, Object scopeToken, TranslatedEvent event)
	{
		auto task = host_.getTask(tid);
		assert(task.resource.isVirtual);
		auto envelope = Data(toJson(TaskEventEnvelope(tid, event.ts.stdTime,
			JSONFragment(event.translated))).representation);
		size_t seq;
		if (task.history.retainResourceDiagnostic(scopeToken, envelope, event.raw, seq))
			publishResourceEvent(task, seq, event);
	}

	private bool hasResourceGeneration(Client ws, TaskData* task)
	{
		auto delivery = host_.lastHistoryDelivery(ws, task.tid);
		return !delivery.isNull && delivery.get.generation == task.history.deliveryGeneration;
	}

	private void publishSequenced(TaskData* task, SequencedFrame frame)
	{
		auto generation = task.history.deliveryGeneration;
		if (task.resource.isVirtual && task.history.hasPendingResourceReload)
		{
			Client[] excluded;
			foreach (ws; host_.subscribers(task.tid))
				if (!hasResourceGeneration(ws, task))
					excluded ~= ws;
			host_.sendBufferedHistory(task.tid, frame.data, excluded, generation,
				() { frame.recordEnqueue(task.history); });
		}
		else
			host_.sendToSubscribed(task.tid, frame.data, Nullable!ulong(generation),
				() { frame.recordEnqueue(task.history); });
	}

	private void publishResourceEvent(TaskData* task, size_t seq, TranslatedEvent event)
	{
		if (seq != cast(size_t) -1)
			publishSequenced(task, sequencedFrame(task, seq, event.ts.stdTime, event.translated));
	}

	size_t appendAndBroadcastTaskEvent(int tid, TranslatedEvent ev,
		LocalUserProvenance localUserProvenance = LocalUserProvenance.ordinary,
		HistoryEventRetention retention = HistoryEventRetention.inferred, bool publish = true)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return 0;
		auto event = translatedEventAs!LiveEventProbe(ev.translated);
		if (event.type == "agent/context" && !td.history.contextOrder.accept(ev, td.history.isLoaded))
			return cast(size_t) -1;
		if (event.type == "session/init" && td.history.isDriverServed
			&& td.history.hasSessionInit())
			return cast(size_t) -1;

		if (event.type == "turn/result" || event.type == "process/exit" || event.type == "session/init")
		{
			td.clearLastSessionStatus();
			td.turnWorkingTs = 0;
		}
		if (event.type == "session/init")
			td.livePermissionMode = null;

		if (event.type == "session/status" || event.type == "turn/working")
		{
			if (event.type == "session/status")
			{
				cacheSessionStatus(td, event.status, ev.translated, ev.ts.stdTime);
				if (event.permission_mode.length)
					td.livePermissionMode = event.permission_mode;
			}
			else
				td.turnWorkingTs = ev.ts.stdTime;
			host_.sendToSubscribed(tid, Data(
				toJson(TaskEventEnvelope(tid, ev.ts.stdTime,
					JSONFragment(ev.translated))).representation), Nullable!ulong.init, null);
			return cast(size_t) -1;
		}

		auto historyData = Data(toJson(TaskEventEnvelope(tid, ev.ts.stdTime,
			JSONFragment(ev.translated))).representation);
		bool emptyIncomingDelta;
		auto merged = event.type == "item/delta" && historyData.length <= maxStreamingDeltaBytes
			&& mergeStreamingDelta(*td, event.item_id, event.delta_type, ev.translated, emptyIncomingDelta);
		auto generation = td.history.generation;
		auto seq = merged
			? (td.history.isLoaded ? td.history.length - 1 : cast(size_t) -1)
			: td.history.appendLive(historyData, ev.raw,
				retained: retention == HistoryEventRetention.task
					|| (retention == HistoryEventRetention.inferred && event.type == "cydo/task_diagnostic"));

		if (seq != cast(size_t) -1)
		{
			if (event.type == "agent/context")
				td.history.contextOrder.notePublished(event.uuid);
			if (!merged)
				registerVisibleTurnAnchor(td, seq, event, () => ev.raw);
			auto queue = tid in historyQueues_;
			if (publish && (!merged || !emptyIncomingDelta)
				&& (!td.history.isDriverServed || queue is null || !(*queue).completingLoad))
			{
				auto frame = sequencedFrame(td, seq, ev.ts.stdTime, ev.translated);
				host_.sendToSubscribed(tid, frame.data, Nullable!ulong(td.history.deliveryGeneration),
					() => frame.recordEnqueue(td.history));
			}
			if (!merged && host_.noteLiveBoundaryCandidate !is null)
				host_.noteLiveBoundaryCandidate(tid, seq, ev.translated, ev.raw, ev.sourceLine,
					localUserProvenance);
		}
		if (ev.turnBoundary.anchor.length > 0)
			attachTurnBoundary(tid, td, ev.turnBoundary);
		if (ev.userBoundary.anchor.length > 0)
			attachUserBoundary(tid, td, ev.userBoundary);

		// appendLive also appends to the pending buffer when the store is deferred.
		if (!merged)
		{
			if (event.type == "item/started" && event.item_type == "tool_use" && host_.liveToolStarted)
				host_.liveToolStarted(tid, event.item_id, generation);
			if (event.type == "turn/result" && !event.is_sidechain
				&& event.parent_tool_use_id.length == 0 && host_.liveTurnEnded)
				host_.liveTurnEnded(tid);
		}
		if (generation == td.history.generation)
		{
			td.history.contextOrder.establish(
				ContextOrder.target(event.type, event.item_type, event.item_id, event.uuid));
			if (td.history.isLoaded)
				foreach (ready; td.history.contextOrder.takeReady())
					appendAndBroadcastTaskEvent(tid, ready);
		}
		return seq;
	}

	private enum TurnEvent { other, stop, result }

	private static TurnEvent turnEventOf(const ref HistoryBoundaryEvent probe)
	{
		if (probe.is_sidechain || probe.parent_tool_use_id.length > 0)
			return TurnEvent.other;
		return probe.type == "turn/stop" ? TurnEvent.stop
			: probe.type == "turn/result" ? TurnEvent.result : TurnEvent.other;
	}

	/// An agent that knows where a turn ends says so with the turn/result,
	/// which has just been appended. The boundary belongs on the last
	/// turn/stop of that turn; a turn that produced none has no boundary.
	private void attachTurnBoundary(int tid, TaskData* td, HistoryBoundary boundary)
	{
		assert(boundary.kind == HistoryBoundaryKind.agent_turn);
		if (!td.history.isLoaded)
		{
			bool newest = true;
			TurnEvent matched;
			td.history.amendPending((ref Data event) {
				if (newest)
				{
					// The turn/result that carried the boundary.
					newest = false;
					return false;
				}
				auto view = readHistoryEnvelope(event);
				if (view.isUnconfirmed)
					return false;
				auto probe = translatedEventAs!HistoryBoundaryEvent(view.event);
				matched = turnEventOf(probe);
				if (matched == TurnEvent.stop)
				{
					auto replacement = validatedHistoryBoundary(view.event, probe, boundary);
					if (replacement.json !is null)
						event = Data(toJson(TaskEventEnvelope(tid, view.ts, replacement)).representation);
				}
				return matched != TurnEvent.other;
			});
			if (matched == TurnEvent.other && td.history.isDriverServed)
				td.history.deferTurnBoundary(boundary);
			return;
		}
		foreach_reverse (seq; 0 .. td.history.length - 1)
		{
			TurnEvent kind;
			JSONFragment event;
			long ts;
			td.history[seq].enter((scope const(ubyte)[] bytes) {
				auto envelope = bytes.as!(const(char)[]);
				auto view = parseRawTaskEnvelope(envelope);
				if (view.isUnconfirmed)
					return;
				auto probe = translatedEventAs!HistoryBoundaryEvent(view.event);
				kind = turnEventOf(probe);
				if (kind == TurnEvent.stop)
				{
					event = validatedHistoryBoundary(view.event, probe, boundary);
					ts = view.ts;
				}
			});
			if (event.json !is null)
				patchBoundary(td, seq, ts, event);
			if (kind != TurnEvent.other)
				return;
		}
	}

	private static void resolveDeferredTurnBoundary(TaskData* task, ref LoadedHistory prefix)
	{
		auto boundary = task.history.takeDeferredTurnBoundary();
		if (!boundary.anchor.length)
			return;
		foreach_reverse (ref row; prefix.history)
		{
			auto view = readHistoryEnvelope(row);
			if (view.isUnconfirmed)
				continue;
			auto probe = translatedEventAs!HistoryBoundaryEvent(view.event);
			auto kind = turnEventOf(probe);
			if (kind == TurnEvent.other)
				continue;
			if (kind == TurnEvent.stop)
			{
				auto replacement = validatedHistoryBoundary(view.event, probe, boundary);
				if (replacement.json !is null)
					row = Data(toJson(TaskEventEnvelope(task.tid, view.ts, replacement)).representation);
			}
			return;
		}
		// Full replay also leaves the terminal unanchored if its turn has no stop.
	}

	private void attachUserBoundary(int tid, TaskData* td, HistoryBoundary boundary)
	{
		assert(boundary.kind == HistoryBoundaryKind.user);
		bool matchTarget(RawTaskEnvelope view, out JSONFragment replacement)
		{
			if (view.isUnconfirmed)
				return false;
			auto probe = translatedEventAs!HistoryBoundaryEvent(view.event);
			if (probe.uuid != boundary.anchor || probe.type == "user_message/consumed")
				return false;
			replacement = validatedHistoryBoundary(view.event, probe, boundary);
			return true;
		}

		if (!td.history.isLoaded)
		{
			td.history.amendPending((ref Data entry) {
				auto view = readHistoryEnvelope(entry);
				JSONFragment event;
				if (!matchTarget(view, event))
					return false;
				if (event.json !is null)
					entry = Data(toJson(TaskEventEnvelope(tid, view.ts, event)).representation);
				return true;
			});
			return;
		}

		foreach_reverse (seq; 0 .. td.history.length - 1)
		{
			auto view = readHistoryEnvelope(td.history[seq]);
			JSONFragment event;
			if (!matchTarget(view, event))
				continue;
			if (event.json !is null)
				patchBoundary(td, seq, view.ts, event);
			return;
		}
	}

	private static RawTaskEnvelope readHistoryEnvelope(ref const Data data)
	{
		RawTaskEnvelope view;
		data.enter((scope const(ubyte)[] bytes) {
			view = parseRawTaskEnvelope(bytes.as!(const(char)[]));
		});
		return view;
	}

	private static JSONFragment withHistoryBoundary(scope const(char)[] event,
		HistoryBoundary boundary)
	{
		import std.exception : assumeUnique;
		return JSONFragment(assumeUnique(event[0 .. $ - 1] ~
			`,"history_boundary":` ~ toJson(boundary) ~ `}`));
	}

	private void normalizeIngress(int tid, ref TranslatedEvent event)
	{
		event.translated = host_.normalizeKnownSystemMessageMeta(event.translated, tid);
	}

	void broadcastTask(int tid, TranslatedEvent ev)
	{
		import std.datetime : Clock;

		if (ev.ts == AbsTime.init)
			ev.ts = AbsTime(Clock.currStdTime);

		normalizeIngress(tid, ev);

		auto plan = host_.planBroadcast(tid, ev);
		foreach (synthetic; plan.prependedEvents)
			appendAndBroadcastTaskEvent(tid, synthetic);
		if (plan.consumeCurrent)
			return;

		appendAndBroadcastTaskEvent(tid, plan.currentEvent,
			plan.localUserProvenance);
	}

	void resolveHistoryBoundary(int tid, size_t seq, HistoryBoundary boundary, ulong generation)
	{
		auto td = host_.getTask(tid);
		if (td is null || td.history.generation != generation)
			return;
		backfillHistoryBoundary(tid, seq, boundary);
	}

	void enrichLiveUserEvent(int tid, size_t seq, string persistedEvent, string row, ulong generation)
	{
		import cydo.agent.drivers.claude_history_user : mergePersistedUserMessage;

		auto td = host_.getTask(tid);
		if (td is null || td.history.generation != generation)
			return;
		assert(td.history.isLoaded && seq < td.history.length);
		auto view = readHistoryEnvelope(td.history[seq]);
		assert(!view.isUnconfirmed);
		auto enriched = mergePersistedUserMessage(view.event, persistedEvent);
		if (!enriched.length)
			return;
		auto event = JSONFragment(enriched);
		auto raw = toJson(RawHistorySource(cydo_primary: JSONFragment(td.history.rawAt(seq)),
			cydo_attached: [JSONFragment(row)]));
		td.history.enrichUserAt(seq, Data(toJson(TaskEventEnvelope(tid, view.ts, event)).representation), raw);
		patchEvent(td, seq, event);
	}

	void backfillHistoryBoundary(int tid, size_t seq, HistoryBoundary boundary)
	{
		auto td = host_.getTask(tid);
		assert(td !is null, "history boundary resolved for missing task");
		assert(seq < td.history.length, "history boundary sequence is out of range");
		auto view = readHistoryEnvelope(td.history[seq]);
		if (view.isUnconfirmed)
			assert(false, "history boundary target is an unconfirmed user event");
		auto probe = translatedEventAs!HistoryBoundaryEvent(view.event);
		auto event = validatedHistoryBoundary(view.event, probe, boundary);
		if (event.json !is null)
			patchBoundary(td, seq, view.ts, event);
	}

	void withholdClaudePromptBoundary(int tid, size_t seq)
	{
		auto td = host_.getTask(tid);
		auto view = readHistoryEnvelope(td.history[seq]);
		auto probe = translatedEventAs!HistoryBoundaryEvent(view.event);
		auto event = markAmbiguousClaudePrompt(view.event, probe);
		if (event.json !is null)
			patchBoundary(td, seq, view.ts, event);
	}

	void withholdAmbiguousClaudePrompts(int tid, const(string)[] newlyAmbiguous)
	{
		auto td = host_.getTask(tid);
		if (!td.history.isLoaded)
			return;
		foreach (seq; 0 .. td.history.length)
		{
			if (!td.history.factsAt(seq).isConversationUser)
				continue;
			auto view = readHistoryEnvelope(td.history[seq]);
			auto probe = translatedEventAs!HistoryBoundaryEvent(view.event);
			if (!newlyAmbiguous.canFind(probe.history_boundary.anchor))
				continue;
			auto event = markAmbiguousClaudePrompt(view.event, probe);
			if (event.json !is null)
				patchBoundary(td, seq, view.ts, event);
		}
	}

	private static JSONFragment markAmbiguousClaudePrompt(string event, const ref HistoryBoundaryEvent probe)
	{
		assert(probe.isConversationUser, "An ambiguous Claude prompt must be a conversation user event");
		if (probe.native_uuid_ambiguous && probe.history_boundary.anchor.length == 0)
			return JSONFragment.init;
		auto fields = jsonParse!(JSONFragment[string])(event);
		fields.remove("history_boundary");
		fields["native_uuid_ambiguous"] = JSONFragment("true");
		return JSONFragment(toJson(fields));
	}

	private static JSONFragment validatedHistoryBoundary(scope const(char)[] event,
		const ref HistoryBoundaryEvent probe, HistoryBoundary boundary)
	{
		assert(boundary.anchor.length > 0, "history boundary anchor must be non-empty");
		bool isUser = boundary.kind == HistoryBoundaryKind.user && probe.isConversationUser;
		bool isProvisionalUser = boundary.kind == HistoryBoundaryKind.provisional_user
			&& boundary.anchor.startsWith("enqueue-")
			&& probe.type == "item/started" && probe.item_type == "user_message"
			&& probe.pending && !probe.is_meta && !probe.is_synthetic && !probe.is_sidechain
			&& probe.parent_tool_use_id.length == 0;
		bool isTurn = boundary.kind == HistoryBoundaryKind.agent_turn && probe.type == "turn/stop"
			&& !probe.is_sidechain && probe.parent_tool_use_id.length == 0;
		assert(isUser || isProvisionalUser || isTurn,
			"history boundary target is ineligible");
		if (probe.history_boundary.anchor.length > 0)
		{
			assert(toJson(probe.history_boundary) == toJson(boundary),
				"history boundary resolution conflicts with canonical event");
			if (!probe.native_uuid_ambiguous)
				return JSONFragment.init;
		}
		if (probe.native_uuid_ambiguous)
		{
			auto fields = jsonParse!(JSONFragment[string])(event);
			fields.remove("native_uuid_ambiguous");
			fields["history_boundary"] = JSONFragment(toJson(boundary));
			return JSONFragment(toJson(fields));
		}
		return withHistoryBoundary(event, boundary);
	}

	private void patchBoundary(TaskData* td, size_t seq, long ts, JSONFragment event)
	{
		td.history.foldBoundary(seq, Data(toJson(TaskEventEnvelope(td.tid, ts, event)).representation));
		patchEvent(td, seq, event);
		host_.broadcastHistoryOperations(td.tid);
	}

	private void patchEvent(TaskData* td, size_t seq, JSONFragment event)
	{
		import std.typecons : nullable;
		import std.datetime : Clock;

		auto folded = translatedEventAs!HistoryBoundaryEvent(event.json);
		EventPatchEvent patch;
		if (folded.history_boundary.anchor.length)
			patch.boundary = nullable(folded.history_boundary);
		patch.native_uuid_ambiguous = folded.native_uuid_ambiguous;
		if (folded.type == "item/started" && folded.item_type == "user_message")
			patch.isCompactSummary = folded.isCompactSummary;
		auto now = Clock.currStdTime;
		auto payload = toJson(patch);
		auto data = Data(toJson(TaskEventEnvelope(td.tid, now, JSONFragment(payload))).representation);
		auto patchSeq = td.history.appendEventPatch(data, seq);
		publishSequenced(td, sequencedFrame(td, patchSeq, now, payload));
	}

private:
	static string buildOrphanAgentBody(string agentName, string[] configuredAgentNames)
	{
		import std.algorithm : map;
		import std.array : join;
		auto knownNames = configuredAgentNames.map!(name => "`" ~ name ~ "`").join(", ");
		return "This task uses agent `" ~ agentName ~ "`, which is not configured.\n\n"
			~ "The currently available agents are: " ~ knownNames ~ ".";
	}

	@JSONPartial
	private static struct AnchorProbe
	{
		string type;
		@JSONOptional string item_type;
		@JSONOptional bool is_meta;
		@JSONOptional bool is_steering;
		@JSONOptional bool pending;
		@JSONOptional string uuid;
		@JSONOptional string item_id;
	}

	private static void registerVisibleTurnAnchor(P)(TaskData* td, size_t seq,
		const ref P probe, scope const(char)[] delegate() readRawLine)
	{
		if (probe.type == "item/started" && probe.item_type == "user_message")
		{
			if (probe.is_meta || probe.pending)
				return;

			auto uuid = probe.uuid.idup;
			auto isEnqueue = uuid.length > "enqueue-".length && uuid.startsWith("enqueue-");
			string checkpointUuid;
			if (!isEnqueue && uuid.length > 0)
				checkpointUuid = uuid;
			else
			{
				auto rawLine = readRawLine();
				if (rawLine.length > 0)
				{
					@JSONPartial static struct RawUserUuidProbe
					{
						string type;
						@JSONOptional string uuid;
					}
					try
					{
						auto rawProbe = jsonParse!RawUserUuidProbe(rawLine);
						if (rawProbe.type == "user" && rawProbe.uuid.length > 0)
							checkpointUuid = rawProbe.uuid.idup;
					}
					catch (Exception)
					{
					}
				}
			}
			auto shouldPend = probe.is_steering && uuid.length == 0;
			auto anchor = shouldPend ? null : uuid;
			if (!shouldPend && anchor.length == 0)
				return;

			td.visibleTurnAnchors.registerVisibleTurnAnchor(seq, true, probe.is_steering,
				anchor, checkpointUuid, shouldPend);
			return;
		}

		if ((probe.type == "turn/stop" || probe.type == "turn/delta") && probe.uuid.length > 0)
		{
			auto uuid = probe.uuid.idup;
			td.visibleTurnAnchors.registerVisibleTurnAnchor(seq, false, false, uuid, uuid, false);
		}
	}

	void rebuildVisibleTurnAnchors(int tid)
	{
		auto td = host_.getTask(tid);
		if (td is null)
			return;
		rebuildHistoryIndexes(td);
		publishReadyHistoryContext(td);
	}

	private static bool mayAffectHistoryIndexes(EventKind kind)
	{
		switch (kind)
		{
		case EventKind.userStart:
		case EventKind.toolStart:
		case EventKind.turnStop:
		case EventKind.turnDelta:
		// Includes agent/context, session/compacted, agent/notice and agent/command_output.
		case EventKind.other:
			return true;
		default:
			return false;
		}
	}

	private void rebuildHistoryIndexes(TaskData* td)
	{
		td.visibleTurnAnchors.reset();
		foreach (i, ref const(Data) entry; td.history)
		{
			if (!mayAffectHistoryIndexes(td.history.factsAt(i).kind))
				continue;
			entry.enter((scope const(ubyte)[] bytes) {
				auto view = parseTaskEnvelope!AnchorProbe(bytes.as!(const(char)[]));
				if (view.isUnconfirmed)
					return;
				auto probe = view.event;
				registerVisibleTurnAnchor(td, i, probe, () => RawHistorySource.primary(td.history.rawAt(i)));
				if (probe.type == "agent/context")
					td.history.contextOrder.notePublished(probe.uuid);
				else
					td.history.contextOrder.establish(
						ContextOrder.target(probe.type, probe.item_type, probe.item_id, probe.uuid));
			});
		}
	}

	private void publishReadyHistoryContext(TaskData* td)
	{
		foreach (event; td.history.contextOrder.takeReady())
			appendAndBroadcastTaskEvent(td.tid, event);
	}

	private void cacheSessionStatus(TaskData* td, string status, string translated, long ts)
	{
		import std.string : strip;
		if (status.strip.length == 0)
		{
			td.clearLastSessionStatus();
			return;
		}
		td.setLastSessionStatus(translated, ts);
	}

	static TranslatedEvent[] filterTransientStatusEvents(TranslatedEvent[] events)
	{
		if (events.length == 0)
			return events;

		TranslatedEvent[] filtered;
		foreach (ev; events)
		{
			auto type = translatedEventAs!HistoryBoundaryEvent(ev.translated).type;
			if (type != "session/status" && type != "turn/working")
				filtered ~= ev;
		}
		return filtered;
	}

	private static string jsonString(string content)
	{
		return content.length ? toJson(content) : `""`;
	}

	@JSONPartial private static struct DeltaHead
	{
		string type;
		@JSONOptional string item_id, delta_type;
	}

	private alias DeltaContentSpan = Tuple!(size_t, "start", size_t, "end");

	private static DeltaContentSpan deltaContentSpan(string event)
	{
		auto parser = JsonParser(event, 0);
		parser.skipWhitespace();
		parser.expect('{');
		parser.skipWhitespace();
		DeltaContentSpan span;
		if (parser.peek() != '}')
			while (true)
			{
				auto keyStart = parser.mark();
				enforce(parser.peek() == '"', "Expected an event field name");
				parser.skipValue();
				auto key = jsonParse!string(parser.slice(keyStart, parser.mark()));
				parser.skipWhitespace();
				parser.expect(':');
				parser.skipWhitespace();
				auto start = parser.mark();
				parser.skipValue();
				if (key == "content")
				{
					enforce(span.end == 0, "Duplicate streaming delta content");
					span = DeltaContentSpan(start, parser.mark());
				}
				parser.skipWhitespace();
				if (parser.peek() == '}')
					break;
				parser.expect(',');
				parser.skipWhitespace();
			}
		parser.expect('}');
		parser.skipWhitespace();
		enforce(parser.eof, "Unexpected input after streaming delta");
		enforce(span.end != 0, "Missing streaming delta content");
		enforce(event[span.start] == '"', "Streaming delta content must be a string");
		return span;
	}

	private static string spliceDeltaContent(string event, DeltaContentSpan span, string decoded)
	{
		return event[0 .. span.start] ~ jsonString(decoded) ~ event[span.end .. $];
	}

	private bool mergeStreamingDelta(ref TaskData td, string itemId, string deltaType, string incoming,
		out bool emptyIncoming)
	{
		auto lastEntry = td.history.lastEventContents();
		if (lastEntry.length == 0 || lastEntry.length > maxStreamingDeltaBytes)
			return false;

		auto previous = parseRawTaskEnvelope(lastEntry);
		if (previous.isUnconfirmed)
			return false;
		auto event = previous.event;
		auto head = jsonParse!DeltaHead(event);
		if (head.type != "item/delta" || itemId.length == 0 || head.item_id != itemId || head.delta_type != deltaType)
			return false;

		auto span = deltaContentSpan(event);
		auto incomingSpan = deltaContentSpan(incoming);
		auto incomingContent = incoming[incomingSpan.start .. incomingSpan.end];
		emptyIncoming = incomingContent == `""`;
		string decoded;
		try
			decoded = jsonParse!string(event[span.start .. span.end])
				~ jsonParse!string(incomingContent);
		catch (Exception e)
			assert(false, "Invalid translated event: " ~ e.msg);

		auto envelope = toJson(TaskEventEnvelope(previous.tid, previous.ts, JSONFragment(spliceDeltaContent(event, span, decoded))));
		if (envelope.length > maxStreamingDeltaBytes)
			return false;
		td.history.replaceLastEvent(Data(envelope.representation), Nullable!ulong(decoded.length));
		return true;
	}

	string toJsonWithSyntheticUserMeta(string text, ItemStartedEvent ev, int tid = -1)
	{
		auto translated = toJson(ev);
		return host_.normalizeKnownSystemMessageMeta(translated, tid);
	}

}

unittest
{
	auto body = HistoryEventPipeline.buildOrphanAgentBody("missing-agent",
		["work-claude", "codex", "copilot", "pi"]);
	assert(body.canFind("`missing-agent`"));
	assert(body.canFind("`work-claude`"));
	assert(body.canFind("`codex`"));
	assert(body.canFind("`copilot`"));
	assert(!body.canFind("`claude`"),
		"orphan message must list configured names, not implicit driver names");
}

// Regression test: a task history where a queue dequeue is immediately followed
// by a tool_result line (the turn was interrupted mid-tool-use, so the next
// type:"user" line is NOT the steering echo) must not crash history loading.
// The deferred-dequeue branch used to parse that line strictly as an
// ItemStartedEvent; the translated item/result carries a tool_result field that
// ItemStartedEvent doesn't declare, so the strict parse threw an uncaught
// "Unknown field tool_result" and the task could never open.
unittest
{
	import std.exception : assertThrown;
	import core.exception : AssertError;
	import cydo.foundation.json : JSONFragment, toJson;
	import cydo.domain.tasks.model : Watermark;
	import cydo.protocol : HistoryBoundary, HistoryBoundaryKind;
	// pending is absent here: queue-emitted user messages are pending until
	// confirmed and remain boundary-eligible (removed/unconsumed messages
	// must stay undoable).
	foreach (suffix; [
		`"is_meta":true`, `"is_synthetic":true`,
		`"is_sidechain":true`, `"parent_tool_use_id":"tool"`])
	{
		TaskData td = TaskData(1, "", "");
		td.history.reset(Watermark.none());
		td.history.appendLive(Data(toJson(TaskEventEnvelope(1, 1,
			JSONFragment(`{"type":"item/started","item_id":"u","item_type":"user_message",` ~ suffix ~ `}`))).representation), null);
		HistoryEventPipelineHost host;
		host.getTask = (int tid) => tid == 1 ? &td : null;
		host.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
		host.broadcastHistoryOperations = (int) {};
		auto pipeline = new HistoryEventPipeline(host);
		assertThrown!AssertError(pipeline.backfillHistoryBoundary(1, 0,
			HistoryBoundary("a", HistoryBoundaryKind.user, null)));
	}
}

unittest
{
	import cydo.foundation.json : JSONFragment, toJson;
	import cydo.domain.tasks.model : Watermark;
	import cydo.protocol : HistoryBoundary, HistoryBoundaryKind, TurnStopEvent;
	import std.exception : assertThrown;
	import core.exception : AssertError;

	TaskData td = TaskData(1, "", "");
	td.history.reset(Watermark.none());
	TurnStopEvent turn;
	turn.uuid = "turn";
	td.history.appendLive(Data(toJson(TaskEventEnvelope(1, 7,
		JSONFragment(toJson(turn)))).representation), null);
	HistoryEventPipelineHost host;
	host.getTask = (int tid) => tid == 1 ? &td : null;
	host.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	host.broadcastHistoryOperations = (int) {};
	auto pipeline = new HistoryEventPipeline(host);
	pipeline.backfillHistoryBoundary(1, 0,
		HistoryBoundary("agent-anchor", HistoryBoundaryKind.agent_turn, null));
	assert((cast(string) td.history[0].toGC()).canFind(`"history_boundary":{"anchor":"agent-anchor","kind":"agent_turn"}`));

	td.history.reset(Watermark.none());
	TurnStopEvent nested;
	nested.parent_tool_use_id = "tool";
	nested.uuid = "nested";
	td.history.appendLive(Data(toJson(TaskEventEnvelope(1, 8,
		JSONFragment(toJson(nested)))).representation), null);
	assertThrown!AssertError(pipeline.backfillHistoryBoundary(1, 0,
		HistoryBoundary("nested-anchor", HistoryBoundaryKind.agent_turn, null)));
}

unittest
{
	import cydo.foundation.json : JSONFragment, toJson;
	import cydo.domain.tasks.model : Watermark;
	import cydo.protocol : HistoryBoundary, HistoryBoundaryKind, ItemStartedEvent;

	TaskData td = TaskData(1, "", "");
	td.history.reset(Watermark.none());
	auto original = toJson(TaskEventEnvelope(1, 123,
		JSONFragment(`{"type":"item/started","item_id":"u","item_type":"user_message","meta":[{"codex":true}]}`)));
	td.history.appendLive(Data(original.representation), null);
	string[] published;
	string[] publicationOrder;
	HistoryEventPipelineHost host;
	host.getTask = (int tid) => tid == 1 ? &td : null;
	host.sendToSubscribed = (int, Data data, Nullable!ulong generation, scope void delegate() onEnqueued) {
		published ~= cast(string) data.toGC();
		publicationOrder ~= "replacement";
	};
	host.broadcastHistoryOperations = (int tid) {
		assert(tid == 1);
		publicationOrder ~= "operations";
	};
	auto pipeline = new HistoryEventPipeline(host);
	auto boundary = HistoryBoundary("anchor", HistoryBoundaryKind.user, null);
	pipeline.backfillHistoryBoundary(1, 0, boundary);
	assert(published.length == 1);
	assert(publicationOrder == ["replacement", "operations"]);
	auto frame = jsonParse!TaskEventSeqEnvelope(published[0]);
	assert(frame.tid == 1 && frame.seq == 1 && jsonParse!int(frame.base.json) == 0);
	auto patch = jsonParse!EventPatchEvent(frame.event.json);
	assert(patch.type == "cydo/event_patch" && patch.boundary.get == boundary
		&& !patch.native_uuid_ambiguous);
	assert(td.history.length == 2 && td.history.baseAt(1).primary == 0);
	@JSONPartial static struct FoldedPrompt
	{
		HistoryBoundary history_boundary;
		struct Meta { bool codex; }
		Meta[] meta;
	}
	auto stored = jsonParse!FoldedPrompt(HistoryEventPipeline.readHistoryEnvelope(td.history[0]).event);
	assert(stored.meta[0].codex && stored.history_boundary == boundary);
	pipeline.backfillHistoryBoundary(1, 0, boundary);
	assert(published.length == 1);
	import std.exception : assertThrown;
	import core.exception : AssertError;
	assertThrown!AssertError(pipeline.backfillHistoryBoundary(1, 0,
		HistoryBoundary("other", HistoryBoundaryKind.user, null)));
}

// Replay reconciliation enriches the canonical event before serialization, but
// does not emit a live replacement frame for a client that has just reset.
unittest
{
	import cydo.foundation.json : JSONFragment, toJson;
	import cydo.domain.tasks.model : Watermark;
	import cydo.protocol : HistoryBoundary, HistoryBoundaryKind;

	TaskData td = TaskData(1, "", "");
	td.history.reset(Watermark.none());
	td.history.appendLive(Data(toJson(TaskEventEnvelope(1, 123,
		JSONFragment(`{"type":"item/started","item_id":"u","item_type":"user_message"}`))).representation), null);
	string[] published;
	HistoryEventPipelineHost host;
	host.getTask = (int tid) => tid == 1 ? &td : null;
	host.sendToSubscribed = (int, Data data, Nullable!ulong generation, scope void delegate() onEnqueued) { published ~= cast(string) data.toGC(); };
	host.broadcastHistoryOperations = (int) {};
	auto pipeline = new HistoryEventPipeline(host);
	auto boundary = PersistedHistoryBoundary("replay-anchor", PersistedHistoryBoundaryKind.user);
	pipeline.replayHistoryBoundary(&td, 0, boundary, AgentDriver.codex);
	assert(td.history.length == 1);
	assert(published.length == 0);
	auto stored = HistoryEventPipeline.readHistoryEnvelope(td.history[0]);
	assert(stored.ts == 123);
	auto prompt = jsonParse!HistoryBoundaryEvent(stored.event);
	assert(prompt.history_boundary == HistoryBoundary("replay-anchor", HistoryBoundaryKind.user));
}

unittest
{
	import std.algorithm : canFind;
	import std.array : join;
	import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath, dirName;
	import std.process : environment;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.domain.tasks.model : Watermark;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("hp");
	auto dir = buildPath(scratch.path, "cydo-history-tool-result-after-dequeue");
	mkdirRecurse(dir);
	scope(exit) rmdirRecurse(dir);

	auto projectPath = buildPath(dir, "project");
	mkdirRecurse(projectPath);

	// Keep any Claude profile resolution inside the temp location.
	auto env = ScopedEnv(["CLAUDE_CONFIG_DIR": buildPath(dir, "claude")]);

	enum tid = 1;
	auto td = TaskData(tid, "local", projectPath);
	td.agentName = "claude";
	td.agentSessionId = "S";
	td.worktreeTid = 0;

	Agent agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, buildPath(dir, "claude"));

	// enqueue, dequeue, then a type:"user" line carrying a tool_result. The
	// toolUseResult sidecar makes the translated item/result include a
	// tool_result field — exactly the field the old strict parse choked on.
	auto jsonlPath = buildPath(profile.root, "projects", "project",
		td.agentSessionId ~ ".jsonl");
	mkdirRecurse(dirName(jsonlPath));
	auto jsonl = [
		`{"type":"queue-operation","operation":"enqueue","timestamp":"2026-06-11T06:00:00Z","sessionId":"S","content":"are you under control?"}`,
		`{"type":"queue-operation","operation":"dequeue","timestamp":"2026-06-11T06:00:01Z","sessionId":"S"}`,
		`{"parentUuid":"p","isSidechain":false,"type":"user","toolUseResult":{"stdout":"ok"},"message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"ok"}]}}`,
	].join("\n") ~ "\n";
	write(jsonlPath, jsonl);

	td.history.reset(Watermark.atBytes(getSize(jsonlPath)));

	// Minimal host: ensureHistoryLoaded receives its explicit history access.
	// remaining delegates are stubbed no-ops so a stray call can't null-deref.
	HistoryEventPipelineHost host;
	host.getTask = (int t) => t == tid ? &td : null;
	host.resolveTaskHistory = (int t) => TaskHistoryResolution.access(
		HistoryAccess(agent, profile, td.agentSessionId, jsonlPath));
	host.injectAgentNameIntoSessionInit = (string translated, string agentName) => translated;
	host.normalizeKnownSystemMessageMeta = (string translated, int t) => translated;
	host.makeTaskDiagnosticEventJson = (string subject, string body) => "";
	host.sendToSubscribed = (int t, Data d, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	host.subscribe = (Client ws, int t, Nullable!HistoryOperations, ulong generation) {};
	host.historyOperations = (int t, Agent agent) => HistoryOperations.init;
	host.broadcastHistoryOperations = (int t) {};
	host.taskState = (int tid) => TaskStateMessage(tid: tid);
	host.planBroadcast = (int t, TranslatedEvent ev) => HistoryBroadcastPlan.init;

	auto pipeline = new HistoryEventPipeline(host);

	// Before the fix this throws object.Exception "Unknown field tool_result".
	bool completed;
	pipeline.whenHistoryLoaded(tid, () {
		assert(td.history.isLoaded, "history must load without throwing");
		completed = true;
	});
	assert(completed, "file-backed history must complete inline");

	// The tool_result must survive translation as an item/result event rather
	// than being dropped by the (mis)parse as a steering echo.
	bool sawToolResult = false;
	foreach (i, ref const(Data) ev; td.history)
	{
		auto s = cast(string) ev.toGC();
		if (s.canFind(`"item/result"`) && s.canFind("tool_result"))
		{
			sawToolResult = true;
			assert(!s.canFind(`"history_boundary"`),
				"a tool-result-only outer user record must not open a user boundary");
		}
	}
	assert(sawToolResult, "tool_result event missing from loaded history");

	import cydo.domain.tasks.history_operations : HistoryOperation, NativeSessionState;
	import cydo.protocol : HistoryOperationMechanism;
	import cydo.workflow.history.operations : operationMechanism, selectHistoryOperations;

	write(jsonlPath,
		`{"type":"user","isMeta":true,"uuid":"context","message":{"role":"user","content":"context"}}` ~ "\n"
		~ `{"type":"user","uuid":"first","message":{"role":"user","content":"first prompt"}}` ~ "\n"
		~ `{"type":"user","uuid":"later","message":{"role":"user","content":"later prompt"}}` ~ "\n");
	auto access = HistoryAccess(agent, profile, td.agentSessionId, jsonlPath);
	auto operations = selectHistoryOperations(AgentDriver.claude, NativeSessionState.dead, 0);
	HistorySnapshotBoundary entry;
	auto snapshot = pipeline.readHistorySnapshot(tid, access);
	assert(!snapshot.find("context", entry));
	assert(snapshot.find("first", entry));
	assert(entry.opensConversation);
	assert(operationMechanism(entry.boundary, entry.opensConversation, operations, HistoryOperation.undo)
		== HistoryOperationMechanism.jsonl);
	assert(operationMechanism(entry.boundary, entry.opensConversation, operations, HistoryOperation.fork)
		== HistoryOperationMechanism.jsonl);
	assert(snapshot.find("later", entry));
	assert(!entry.opensConversation);
	assert(operationMechanism(entry.boundary, entry.opensConversation, operations, HistoryOperation.undo)
		== HistoryOperationMechanism.jsonl);
}

@("Claude file history replays a queued prompt inside a legacy assistant message")
unittest
{
	import std.array : join;
	import std.file : write;
	import std.path : buildPath;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum tid = 1;
	auto scratch = TestDir("hp");
	auto path = buildPath(scratch.path, "legacy.jsonl");
	auto content = [
		`{"type":"assistant","uuid":"head","message":{"id":"X","content":[{"type":"text","text":"first"}]}}`,
		`{"type":"queue-operation","operation":"enqueue","content":"queued"}`,
		`{"type":"assistant","uuid":"tool","parentUuid":"head","message":{"id":"X","content":[{"type":"tool_use","id":"tool-1","name":"Bash","input":{}}]}}`,
		`{"type":"queue-operation","operation":"remove"}`,
		`{"type":"user","uuid":"result","parentUuid":"tool","message":{"content":[{"type":"tool_result","tool_use_id":"tool-1","content":"ok"}]}}`,
	].join("\n") ~ "\n";
	write(path, content);

	auto task = TaskData(tid, "local", scratch.path);
	task.agentName = "claude";
	task.agentSessionId = "legacy";
	task.history.reset(Watermark.atBytes(content.length));

	auto agent = new ClaudeCodeAgent();
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path), task.agentSessionId, path);
	auto host = HistoryEventPipelineHost(
		getTask: (int id) => id == tid ? &task : null,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		injectAgentNameIntoSessionInit: (string event, string) => event,
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		broadcastHistoryOperations: (int) {},
		makeTaskDiagnosticEventJson: delegate string(string subject, string body) {
			assert(0, subject ~ " " ~ body);
		},
	);
	auto pipeline = new HistoryEventPipeline(host);
	pipeline.ensureHistoryLoaded(tid);
	assert(task.history.isLoaded);

	@JSONPartial static struct Event
	{
		string type;
		@JSONOptional string item_type;
		@JSONOptional string uuid;
	}
	string[] order;
	int assistantRow = -1;
	foreach (i, ref const(Data) entry; task.history)
	{
		auto json = parseRawTaskEnvelope(cast(string) entry.toGC()).event;
		auto event = jsonParse!Event(json);
		if (event.type == "item/started" && event.item_type == "text")
		{
			assistantRow = cast(int) i;
			order ~= "text";
		}
		if (event.type == "item/started" && event.uuid == "enqueue-2")
		{
			assert(jsonParse!ItemStartedEvent(json).pending);
			assert(assistantRow >= 0 && task.history.rowBaseAt(i) == assistantRow);
			order ~= "enqueue";
		}
		if (event.type == "item/started" && event.item_type == "tool_use")
			order ~= "tool";
		if (event.type == "user_message/consumed")
		{
			auto confirmation = jsonParse!UserMessageConsumedEvent(json);
			assert(confirmation.uuid == "enqueue-2" && confirmation.consumed_as == "removed");
			order ~= "removed";
		}
		if (event.type == "item/result")
			order ~= "result";
		if (event.type == "turn/stop" && event.uuid == "X")
			order ~= "stop";
	}
	assert(order == ["text", "enqueue", "tool", "removed", "result", "stop"]);

	HistorySnapshotBoundary message;
	auto snapshot = pipeline.readHistorySnapshot(tid, access);
	assert(snapshot.find("X", message));
	assert(message.firstLine == 1 && message.lastLine == 3);
}

@("Claude replay preserves source lines and stops before the next prompt")
unittest
{
	import std.algorithm : canFind;
	import std.array : join;
	import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath, dirName;
	import std.process : environment;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.domain.tasks.model : Watermark;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("hp");
	auto dir = buildPath(scratch.path, "cydo-history-steering-source-line");
	mkdirRecurse(dir);
	scope(exit) rmdirRecurse(dir);

	auto projectPath = buildPath(dir, "project");
	mkdirRecurse(projectPath);

	auto env = ScopedEnv(["CLAUDE_CONFIG_DIR": buildPath(dir, "claude")]);

	enum tid = 1;
	auto td = TaskData(tid, "local", projectPath);
	td.agentName = "claude";
	td.agentSessionId = "S";
	td.worktreeTid = 0;

	Agent agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, buildPath(dir, "claude"));
	auto jsonlPath = buildPath(profile.root, "projects", "project",
		td.agentSessionId ~ ".jsonl");
	mkdirRecurse(dirName(jsonlPath));

	auto enqueueLine = `{"type":"queue-operation","operation":"enqueue","timestamp":"2026-06-11T06:00:00Z","sessionId":"S","content":"queued steering"}`;
	auto assistantLine =
		`{"type":"assistant","uuid":"record-1","apiBlockIndex":0,"message":{"id":"msg-1","content":[{"type":"tool_use","id":"tool-1","name":"Bash","input":{"command":"true"}}],"model":"claude-3-5-sonnet-20241022","usage":{"input_tokens":1,"output_tokens":1}}}`;
	auto toolResultLine = `{"type":"user","uuid":"result-1","message":{"content":[{"type":"tool_result","tool_use_id":"tool-1","content":"ok"}]}}`;
	auto lastAssistantLine = `{"type":"assistant","uuid":"record-2","apiBlockIndex":1,"message":{"id":"msg-1","content":[{"type":"tool_use","id":"tool-2","name":"Write","input":{"type":"queue-operation","nested":{"type":"user"}}}],"model":"claude-3-5-sonnet-20241022","usage":{"input_tokens":1,"output_tokens":1}}}`;
	string[] replayMismatches;
	auto extracted = agent.extractPersistedHistoryBoundaries(lastAssistantLine, 4);
	if (extracted.length != 1 || extracted[0].kind != PersistedHistoryBoundaryKind.agent_turn
		|| extracted[0].sourceLine != 5)
		replayMismatches ~= "final grouped assistant member must extract as an agent turn at line 5";
	auto jsonl = [
		enqueueLine,
		`{"type":"queue-operation","operation":"dequeue","timestamp":"2026-06-11T06:00:01Z","sessionId":"S"}`,
		assistantLine,
		toolResultLine,
		lastAssistantLine,
	].join("\n") ~ "\n";
	write(jsonlPath, jsonl ~ `{"type":"assistant","message":`);

	td.history.reset(Watermark.atBytes(getSize(jsonlPath)));

	HistoryEventPipelineHost host;
	host.getTask = (int t) => t == tid ? &td : null;
	host.resolveTaskHistory = (int t) => TaskHistoryResolution.access(
		HistoryAccess(agent, profile, td.agentSessionId, jsonlPath));
	host.injectAgentNameIntoSessionInit = (string translated, string agentName) => translated;
	host.normalizeKnownSystemMessageMeta = (string translated, int t) => translated;
	host.makeTaskDiagnosticEventJson = (string subject, string body) => "";
	host.sendToSubscribed = (int t, Data d, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	host.subscribe = (Client ws, int t, Nullable!HistoryOperations, ulong generation) {};
	host.historyOperations = (int t, Agent agent) => HistoryOperations.init;
	host.broadcastHistoryOperations = (int t) {};
	host.taskState = (int tid) => TaskStateMessage(tid: tid);
	host.planBroadcast = (int t, TranslatedEvent ev) => HistoryBroadcastPlan.init;

	auto pipeline = new HistoryEventPipeline(host);
	pipeline.ensureHistoryLoaded(tid);

	bool sawQueuedSteering = false;
	foreach (i, ref const(Data) ev; td.history)
	{
		auto s = cast(string) ev.toGC();
		if (!s.canFind(`"user_message"`) || !s.canFind("queued steering"))
			continue;
		sawQueuedSteering = true;
		assert(td.history.rawAt(i) == enqueueLine,
			"queued steering event must keep the enqueue raw line");
		assert(td.history.sourceLineAt(i) == 1,
			"queued steering event must keep the enqueue physical line");
	}
	assert(sawQueuedSteering, "queued steering replay event missing from loaded history");
	int assistantBoundaries;
	foreach (i, ref const(Data) ev; td.history)
	{
		auto s = cast(string) ev.toGC();
		assert(td.history.sourceLineAt(i) <= 5, "partial row reached replay");
		if (s.canFind(`"type":"turn/stop"`) && s.canFind(`"history_boundary"`))
		{
			assistantBoundaries++;
			assert(td.history.rawAt(i) == lastAssistantLine);
			assert(td.history.sourceLineAt(i) == 5);
			assert(s.canFind(`"uuid":"msg-1"`));
			assert(s.canFind(`"anchor":"msg-1"`));
		}
	}
	assert(assistantBoundaries == 1,
		"multi-content assistant replay enriches only its final top-level turn");
	// Both the ordinary prompt and the canonical queue echo close reply 1
	// at the same point, including when the snapshot ends with that prompt.
	enum firstPrompt = `{"type":"user","uuid":"prompt-1","message":{"content":"first prompt"}}`;
	enum secondPromptUuid = "10000000-0000-4000-8000-000000000020";
	enum secondPrompt = `{"type":"user","uuid":"` ~ secondPromptUuid ~ `","message":{"content":"second prompt"}}`;
	enum secondReply = `{"type":"assistant","uuid":"record-3","apiBlockIndex":0,"message":{"id":"msg-2","content":[{"type":"text","text":"second reply"}]}}`;
	foreach (queued; [false, true])
	{
		auto rows = [firstPrompt, assistantLine, toolResultLine, lastAssistantLine];
		if (queued)
			rows ~= [
				`{"type":"queue-operation","operation":"enqueue","content":"second prompt"}`,
				`{"type":"queue-operation","operation":"dequeue"}`,
			];
		rows ~= secondPrompt;
		auto prefix = rows.join("\n") ~ "\n";
		write(jsonlPath, prefix ~ secondReply ~ "\n");
		foreach (bounded; [false, true])
		{
			td.history.reset(Watermark.atBytes(bounded ? prefix.length : getSize(jsonlPath)));
			pipeline.ensureHistoryLoaded(tid);

			@JSONPartial static struct ReplayEvent
			{
				string type;
				@JSONOptional string uuid;
				@JSONOptional string native_uuid;
				@JSONOptional HistoryBoundary history_boundary;
			}
			string[] order;
			foreach (i, ref const(Data) entry; td.history)
			{
				auto envelope = cast(string) entry.toGC();
				auto event = jsonParse!ReplayEvent(parseRawTaskEnvelope(envelope).event);
				switch (event.type)
				{
					case "turn/stop":
						assert(event.history_boundary.kind == HistoryBoundaryKind.agent_turn);
						assert(event.history_boundary.anchor == event.uuid);
						goto case "item/started";
					case "item/started", "item/completed", "item/result":
						order ~= event.type ~ ":" ~ event.uuid ~ ":" ~ format!"%d"(td.history.sourceLineAt(i));
						break;
					case "user_message/consumed":
						order ~= event.type ~ ":" ~ event.uuid ~ ":" ~ event.native_uuid;
						break;
					default: break;
				}
			}
			string[] expected = [
				"item/started:prompt-1:1",
				"item/started::2", "item/completed::2", "item/result::3",
				"item/started::4", "item/completed::4",
			];
			expected ~= "turn/stop:msg-1:4";
			if (queued)
				expected ~= "item/started:enqueue-5:5";
			if (queued)
				expected ~= "user_message/consumed:enqueue-5:" ~ secondPromptUuid;
			expected ~= "item/started:" ~ secondPromptUuid ~ (queued ? ":7" : ":5");
			if (!bounded)
				expected ~= queued
					? ["item/started::8", "item/completed::8", "turn/stop:msg-2:8"]
					: ["item/started::6", "item/completed::6", "turn/stop:msg-2:6"];
			if (order != expected)
				replayMismatches ~= format!"queued=%s bounded=%s: %s, expected %s"(queued, bounded, order, expected);
		}
	}
	// A prompt queued during the tool follows the completed API message.
	// A prompt queued during streaming precedes both persisted members.
	enum toolMember = `{"type":"assistant","uuid":"record-1","apiBlockIndex":0,"message":{"id":"msg-1","stop_reason":"tool_use","content":[{"type":"tool_use","id":"tool-1","name":"Bash","input":{}}]}}`;
	enum text0 = `{"type":"assistant","uuid":"text-0","apiBlockIndex":0,"message":{"id":"msg-1","content":[{"type":"text","text":"first block"}]}}`;
	enum text1 = `{"type":"assistant","uuid":"text-1","apiBlockIndex":1,"message":{"id":"msg-1","content":[{"type":"text","text":"second block"}]}}`;
	enum queuedPrompt = `{"type":"queue-operation","operation":"enqueue","content":"queued"}`;
	foreach (duringTool; [false, true])
	{
		auto rows = duringTool
			? [toolMember, queuedPrompt, toolResultLine,
				`{"type":"queue-operation","operation":"remove"}`,
				`{"type":"attachment","attachment":{"type":"queued_command","prompt":"queued"}}`,
				secondReply, secondPrompt]
			: [queuedPrompt, text0, text1];
		write(jsonlPath, rows.join("\n") ~ "\n");
		td.history.reset(Watermark.atBytes(getSize(jsonlPath)));
		pipeline.ensureHistoryLoaded(tid);

		@JSONPartial static struct Event
		{
			string type;
			@JSONOptional string item_type;
			@JSONOptional string uuid;
		}
		string[] order;
		foreach (i, ref const(Data) entry; td.history)
		{
			auto event = jsonParse!Event(parseRawTaskEnvelope(cast(string) entry.toGC()).event);
			if (event.type == "turn/stop" && event.uuid == "msg-1")
				order ~= "stop";
			if (event.type == "item/started" && event.item_type == "user_message"
				&& event.uuid == (duringTool ? "enqueue-2" : "enqueue-1"))
				order ~= "queued";
			if (!duringTool && event.type == "item/started" && event.item_type == "text"
				&& td.history.sourceLineAt(i) == 2)
				order ~= "first block";
		}
		auto expected = duringTool ? ["stop", "queued"] : ["queued", "first block", "stop"];
		if (order != expected)
			replayMismatches ~= format!"queued during %s: got %s, expected %s"(
				duringTool ? "tool" : "stream", order, expected);
	}
	// A confirmed enqueue uses its canonical echo, while an unconsumed
	// enqueue still resolves by its provisional anchor.
	foreach (queueType; ["queue-operation", "queue/operation"])
	{
		auto rows = [
			format!`{"type":"%s","operation":"enqueue","content":"second prompt"}`(queueType),
			format!`{"type":"%s","operation":"dequeue"}`(queueType),
			secondPrompt,
			format!`{"type":"%s","operation":"enqueue","content":"still queued"}`(queueType),
		];
		write(jsonlPath, rows.join("\n") ~ "\n");
		td.history.reset(Watermark.atBytes(getSize(jsonlPath)));
		pipeline.ensureHistoryLoaded(tid);

		bool confirmed;
		foreach (ref const(Data) entry; td.history)
		{
			auto event = parseRawTaskEnvelope(cast(string) entry.toGC()).event;
			confirmed |= event.canFind(`"type":"user_message/consumed"`)
				&& event.canFind(`"uuid":"enqueue-1"`)
				&& event.canFind(`"native_uuid":"` ~ secondPromptUuid ~ `"`)
				&& event.canFind(`"turn_start"`);
		}
		if (!confirmed)
			replayMismatches ~= queueType ~ ": missing turn-start confirmation tied to the canonical echo";

		auto access = HistoryAccess(agent, profile, td.agentSessionId, jsonlPath);
		HistorySnapshotBoundary pending;
		if (!pipeline.readHistorySnapshot(tid, access).find("enqueue-4", pending)
			|| pending.boundary.kind != HistoryBoundaryKind.provisional_user || pending.opensConversation)
			replayMismatches ~= queueType ~ ": pending enqueue must resolve after the canonical echo";
		if (!agent.forkIdMatchesLine(rows[3], 4, "enqueue-4"))
			replayMismatches ~= queueType ~ ": provisional anchor must match its physical enqueue row";
	}
	assert(replayMismatches.length == 0, replayMismatches.join("\n"));
}

unittest
{
	import cydo.agent.contract : PersistedHistoryBoundaryKind;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto agent = new ClaudeCodeAgent();
	auto boundaries = agent.extractPersistedHistoryBoundaries(
		`{"type":"queue-operation","operation":"enqueue"}` ~ "\n" ~
		`{"type":"user","uuid":"user-checkpoint","message":{"role":"user","content":"canonical prompt"}}` ~ "\n" ~
		`{"type":"assistant","uuid":"agent-checkpoint","message":{"id":"agent-msg"}}`);

	assert(boundaries.length == 3);
	assert(boundaries[0].anchor == "enqueue-1");
	assert(boundaries[0].kind == PersistedHistoryBoundaryKind.provisional_user);
	assert(boundaries[0].checkpointUuid.length == 0);
	assert(boundaries[1].anchor == "user-checkpoint");
	assert(boundaries[1].kind == PersistedHistoryBoundaryKind.user);
	assert(boundaries[1].checkpointUuid.length == 0);
	assert(boundaries[2].anchor == "agent-msg");
	assert(boundaries[2].kind == PersistedHistoryBoundaryKind.agent_turn);
	assert(boundaries[2].checkpointUuid.length == 0);
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto agent = new ClaudeCodeAgent();
	auto boundaries = agent.extractPersistedHistoryBoundaries(
		`{"type":"user","uuid":"string","message":{"role":"user","content":"prompt"}}` ~ "\n" ~
		`{"type":"user","uuid":"tool-only","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tool","content":"result"}]}}` ~ "\n" ~
		`{"type":"user","uuid":"text","message":{"role":"user","content":[{"type":"text","text":"prompt"}]}}` ~ "\n" ~
		`{"type":"user","uuid":"image","message":{"role":"user","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AA=="}}]}}` ~ "\n" ~
		`{"type":"user","uuid":"mixed","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tool","content":"result"},{"type":"text","text":"prompt"}]}}`);

	assert(boundaries.length == 4);
	assert(boundaries[0].anchor == "string");
	assert(boundaries[1].anchor == "text");
	assert(boundaries[2].anchor == "image");
	assert(boundaries[3].anchor == "mixed");
	foreach (boundary; boundaries)
		assert(boundary.kind == PersistedHistoryBoundaryKind.user);
}

unittest
{
	import std.exception : assertThrown;
	import cydo.runtime.config : AgentDriver;
import cydo.protocol.context_order : ContextOrder;

	assertThrown!ClaudeHistoryError(HistoryEventPipeline.validateReplayNativeIdentity(
		AgentDriver.claude, "canonical-uuid", PersistedHistoryBoundary("persisted-uuid")));
	HistoryEventPipeline.validateReplayNativeIdentity(
		AgentDriver.claude, "same-uuid", PersistedHistoryBoundary("same-uuid"));
	HistoryEventPipeline.validateReplayNativeIdentity(
		AgentDriver.claude, "", PersistedHistoryBoundary("line:2"));
}

// The enqueue record is the authoritative user-message fact: it emits the
// message immediately with the pending presentation; the dequeue + echo pair
// swallows the echo and yields a user_message/consumed confirmation carrying
// the CLI's steering classification; a remove yields "removed"; an enqueue
// with no confirmation at EOF (session killed with the message still queued)
// leaves the pending message visible.
unittest
{
	import std.algorithm : canFind;
	import std.array : join;
	import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath, dirName;
	import std.process : environment;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.domain.tasks.model : Watermark;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("hp");
	auto dir = buildPath(scratch.path, "cydo-history-enqueue-primary");
	mkdirRecurse(dir);
	scope(exit) rmdirRecurse(dir);

	auto projectPath = buildPath(dir, "project");
	mkdirRecurse(projectPath);

	auto env = ScopedEnv(["CLAUDE_CONFIG_DIR": buildPath(dir, "claude")]);

	enum tid = 1;
	auto td = TaskData(tid, "local", projectPath);
	td.agentName = "claude";
	td.agentSessionId = "S";
	td.worktreeTid = 0;

	Agent agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, buildPath(dir, "claude"));
	auto jsonlPath = buildPath(profile.root, "projects", "project",
		td.agentSessionId ~ ".jsonl");
	mkdirRecurse(dirName(jsonlPath));

	auto jsonl = [
		// consumed as a turn opener: enqueue(1), dequeue(2), echo(3)
		`{"type":"queue-operation","operation":"enqueue","timestamp":"2026-08-02T06:00:00Z","sessionId":"S","content":"turn opener"}`,
		`{"type":"queue-operation","operation":"dequeue","timestamp":"2026-08-02T06:00:01Z","sessionId":"S"}`,
		`{"type":"user","uuid":"not-a-uuid","message":{"role":"user","content":"turn opener"}}`,
		// consumed mid-turn with no echo before assistant output: enqueue(4),
		// dequeue(5), assistant(6) — classified as steering
		`{"type":"queue-operation","operation":"enqueue","timestamp":"2026-08-02T06:00:02Z","sessionId":"S","content":"steer text"}`,
		`{"type":"queue-operation","operation":"dequeue","timestamp":"2026-08-02T06:00:03Z","sessionId":"S"}`,
		`{"type":"assistant","uuid":"asst-1","message":{"id":"asst-1","content":[{"type":"text","text":"after steer"}],"model":"m","usage":{"input_tokens":1,"output_tokens":1}}}`,
		// removed without consumption: enqueue(7), remove(8)
		`{"type":"queue-operation","operation":"enqueue","timestamp":"2026-08-02T06:00:04Z","sessionId":"S","content":"withdrawn text"}`,
		`{"type":"queue-operation","operation":"remove","timestamp":"2026-08-02T06:00:05Z","sessionId":"S"}`,
		// killed with the message still queued: enqueue(9), nothing after
		`{"type":"queue-operation","operation":"enqueue","timestamp":"2026-08-02T06:00:06Z","sessionId":"S","content":"still queued"}`,
		// Claude ≥2.1.250 shapes, after a row naming the CLI version (10):
		// absorbed mid-turn: enqueue(11), remove(14) with its reason; and
		// withdrawn by CyDo: enqueue(12), anonymous dequeue(13) with no echo
		`{"type":"assistant","version":"2.1.319","uuid":"asst-2","message":{"id":"asst-2","content":[{"type":"text","text":"later"}],"model":"m","usage":{"input_tokens":1,"output_tokens":1}}}`,
		`{"type":"queue-operation","operation":"enqueue","timestamp":"2026-08-02T06:00:07Z","sessionId":"S","content":"absorbed steer"}`,
		`{"type":"queue-operation","operation":"enqueue","timestamp":"2026-08-02T06:00:08Z","sessionId":"S","content":"withdrawn steer"}`,
		`{"type":"queue-operation","operation":"dequeue","timestamp":"2026-08-02T06:00:09Z","sessionId":"S"}`,
		`{"type":"queue-operation","operation":"remove","timestamp":"2026-08-02T06:00:10Z","sessionId":"S","content":"absorbed steer","reason":"absorbed_mid_turn","commandUuid":"10000000-0000-4000-8000-000000000010"}`,
	].join("\n") ~ "\n";
	write(jsonlPath, jsonl);

	td.history.reset(Watermark.atBytes(getSize(jsonlPath)));

	HistoryEventPipelineHost host;
	host.getTask = (int t) => t == tid ? &td : null;
	host.resolveTaskHistory = (int t) => TaskHistoryResolution.access(
		HistoryAccess(agent, profile, td.agentSessionId, jsonlPath));
	host.injectAgentNameIntoSessionInit = (string translated, string agentName) => translated;
	host.normalizeKnownSystemMessageMeta = (string translated, int t) => translated;
	host.makeTaskDiagnosticEventJson = (string subject, string body) => "";
	host.sendToSubscribed = (int t, Data d, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	host.subscribe = (Client ws, int t, Nullable!HistoryOperations, ulong generation) {};
	host.historyOperations = (int t, Agent agent) => HistoryOperations.init;
	host.broadcastHistoryOperations = (int t) {};
	host.taskState = (int tid) => TaskStateMessage(tid: tid);
	host.planBroadcast = (int t, TranslatedEvent ev) => HistoryBroadcastPlan.init;

	auto pipeline = new HistoryEventPipeline(host);
	pipeline.ensureHistoryLoaded(tid);
	assert(td.history.isLoaded);

	string[] events;
	foreach (i, ref const(Data) ev; td.history)
		events ~= cast(string) ev.toGC();

	import std.algorithm : any;

	@JSONPartial static struct EventType { string type; }
	ItemStartedEvent[] users;
	UserMessageConsumedEvent[] confirmations;
	foreach (s; events)
	{
		auto envelope = jsonParse!TaskEventEnvelope(s);
		switch (jsonParse!EventType(envelope.event.json).type)
		{
		case "item/started":
			auto item = jsonParse!ItemStartedEvent(envelope.event.json);
			if (item.item_type == "user_message")
				users ~= item;
			break;
		case "user_message/consumed":
			confirmations ~= jsonParse!UserMessageConsumedEvent(envelope.event.json);
			break;
		default:
			break;
		}
	}

	// Echo-less queue messages retain their provisional enqueue boundaries.
	foreach (needle; ["steer text", "withdrawn text", "still queued", "absorbed steer"])
		assert(users.any!(item => extractContentText(item.content) == needle && item.pending
			&& item.uuid.startsWith("enqueue-") && item.history_boundary.anchor == item.uuid
			&& item.history_boundary.kind == HistoryBoundaryKind.provisional_user),
			"missing provisional queue user boundary: " ~ needle);

	// An ordinary singleton echo retains its recorded identity for display.
	assert(users.any!(item => item.uuid == "not-a-uuid" && !item.pending
		&& extractContentText(item.content) == "turn opener"
		&& item.history_boundary.anchor == item.uuid
		&& item.history_boundary.kind == HistoryBoundaryKind.user),
		"singleton echo must retain its recorded UUID and user boundary");

	// Confirmations: turn_start for the opener, steering for the steer,
	// removed for the withdrawn message, and none for the still-queued one.
	bool sawTurnStart, sawSteering, sawRemoved, sawAbsorbed, sawCancelled;
	foreach (confirmation; confirmations)
	{
		if (confirmation.uuid == "enqueue-1" && confirmation.consumed_as == "turn_start")
		{
			assert(confirmation.native_uuid is null, "invalid echo UUID must be omitted from the confirmation");
			sawTurnStart = true;
		}
		if (confirmation.uuid == "enqueue-4" && confirmation.consumed_as == "steering")
			sawSteering = true;
		if (confirmation.uuid == "enqueue-7" && confirmation.consumed_as == "removed")
			sawRemoved = true;
		if (confirmation.uuid == "enqueue-11" && confirmation.consumed_as == "steering")
		{
			assert(confirmation.native_uuid == "10000000-0000-4000-8000-000000000010",
				"absorbed steering confirmation must carry the command UUID");
			sawAbsorbed = true;
		}
		if (confirmation.uuid == "enqueue-12" && confirmation.consumed_as == "cancelled")
			sawCancelled = true;
		assert(confirmation.uuid != "enqueue-9", "still-queued enqueue must have no confirmation");
	}
	assert(sawTurnStart, "turn_start confirmation missing");
	assert(sawSteering, "steering confirmation missing");
	assert(sawRemoved, "removed confirmation missing");
	assert(sawAbsorbed, "absorbed steering must confirm as steering, not removed");
	assert(sawCancelled, "withdrawn message must confirm as cancelled");

	write(jsonlPath, `{"type":"queue-operation","operation":"enqueue","content":"legacy prompt"}` ~ "\n"
		~ `{"type":"queue-operation","operation":"dequeue"}` ~ "\n"
		~ `{"type":"user","message":{"role":"user","content":"legacy prompt"}}` ~ "\n");
	foreach (_; 0 .. 2)
	{
		td.history.reset(Watermark.atBytes(getSize(jsonlPath)));
		pipeline.ensureHistoryLoaded(tid);
		bool sawLegacy, sawLegacyConfirmation;
		foreach (i, ref const(Data) frame; td.history)
		{
			auto event = parseRawTaskEnvelope(cast(string) frame.toGC()).event;
			auto type = jsonParse!EventType(event).type;
			if (type == "user_message/consumed")
			{
				auto confirmation = jsonParse!UserMessageConsumedEvent(event);
				assert(confirmation.uuid == "enqueue-1" && confirmation.consumed_as == "turn_start");
				assert(confirmation.native_uuid is null);
				sawLegacyConfirmation = true;
			}
			if (type != "item/started")
				continue;
			auto item = jsonParse!ItemStartedEvent(event);
			if (item.item_type == "user_message" && !item.pending)
			{
				assert(item.uuid.length == 0 && item.native_submission_uuid == "enqueue-1");
				sawLegacy = true;
			}
		}
		assert(sawLegacy && sawLegacyConfirmation);
	}
	// 38725 was replayed as an enqueue and an in-place steering confirmation.
	import std.string : replace;

	enum notificationUuid = "ec1f1aec-f9be-4802-bcb6-364e37ba79f9";
	enum humanUuid = "00000000-0000-4000-8000-000000000002";
	enum notification = "<task-notification>Build passed</task-notification>";
	enum notifyEnqueue = `{"type":"queue-operation","operation":"enqueue","version":"2.1.330","content":"` ~ notification ~ `"}`;
	enum humanEnqueue = `{"type":"queue-operation","operation":"enqueue","content":"Human steer"}`;
	enum notifyRemove = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","commandUuid":"`
		~ notificationUuid ~ `","content":"` ~ notification ~ `"}`;
	enum humanRemove = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","commandUuid":"`
		~ humanUuid ~ `","content":"Human steer"}`;
	enum notifyAttachment = `{"type":"attachment","uuid":"notification-attachment","parentUuid":"root","timestamp":"2026-11-29T19:59:39Z","attachment":{"type":"queued_command","commandMode":"task-notification","source_uuid":"`
		~ notificationUuid ~ `","prompt":"` ~ notification ~ `","origin":{"kind":"task-notification","producer":"session-task"}}}`;
	enum humanAttachment = `{"type":"attachment","uuid":"human-attachment","parentUuid":"root","timestamp":"2026-11-29T19:59:39Z","attachment":{"type":"queued_command","source_uuid":"`
		~ humanUuid ~ `","prompt":"Human steer","origin":{"kind":"human"}}}`;

	string[] loadSteering(string[] suffix)
	{
		auto prefix = new string[1502];
		prefix[0] = `{"type":"user","uuid":"root","message":{"role":"user","content":"Start"}}`;
		write(jsonlPath, (prefix ~ [notifyEnqueue, humanEnqueue] ~ suffix).join("\n") ~ "\n");
		td.history.reset(Watermark.atBytes(getSize(jsonlPath)));
		pipeline.ensureHistoryLoaded(tid);
		assert(td.history.isLoaded);
		string[] frames;
		foreach (ref const(Data) frame; td.history)
			frames ~= cast(string) frame.toGC();
		return frames;
	}

	foreach (late; [false, true])
	{
		auto rows = late
			? [notifyRemove, humanAttachment, humanRemove, notifyAttachment]
			: [notifyAttachment, humanAttachment, notifyRemove, humanRemove];
		auto frames = loadSteering(rows);
		string[] queueEvents;
		foreach (frame; frames)
		{
			auto event = parseRawTaskEnvelope(frame).event;
			auto type = jsonParse!EventType(event).type;
			if (type == "user_message/consumed" || type == "user_message/origin")
				queueEvents ~= event;
		}
		auto notificationConfirmation = UserMessageConsumedEvent(uuid: "enqueue-1503", consumed_as: "steering",
			native_uuid: notificationUuid, native_origin: late ? null : "task-notification");
		auto humanConfirmation = UserMessageConsumedEvent(uuid: "enqueue-1504", consumed_as: "steering",
			native_uuid: humanUuid);
		assert(queueEvents.length == (late ? 3 : 2), queueEvents.join("\n"));
		assert(jsonParse!UserMessageConsumedEvent(queueEvents[0]) == notificationConfirmation, queueEvents[0]);
		assert(jsonParse!UserMessageConsumedEvent(queueEvents[1]) == humanConfirmation, queueEvents[1]);
		if (late)
			assert(jsonParse!UserMessageOriginEvent(queueEvents[2]) == UserMessageOriginEvent(
				uuid: "enqueue-1503", native_uuid: notificationUuid, native_origin: "task-notification"));
	}

	auto conflictingAttachment = notifyAttachment.replace("notification-attachment", "peer-attachment")
		.replace(`"kind":"task-notification","producer":"session-task"`, `"kind":"peer"`);
	auto conflictingRows = [notifyAttachment, humanAttachment, notifyRemove, humanRemove, conflictingAttachment];
	auto conflictingFrames = loadSteering(conflictingRows);
	bool sawNotification;
	foreach (frame; conflictingFrames)
	{
		auto event = parseRawTaskEnvelope(frame).event;
		auto type = jsonParse!EventType(event).type;
		assert(type != "user_message/origin", event);
		if (type != "user_message/consumed")
			continue;
		auto confirmation = jsonParse!UserMessageConsumedEvent(event);
		if (confirmation.uuid == "enqueue-1503")
		{
			assert(confirmation.native_uuid == notificationUuid && confirmation.native_origin is null, event);
			sawNotification = true;
		}
	}
	assert(sawNotification);

	// A withdrawn message has left the conversation: no undo boundary.
	foreach (item; users)
		if (extractContentText(item.content) == "withdrawn steer")
			assert(item.history_boundary.anchor.length == 0,
				"withdrawn message must not keep a provisional boundary");
}

@("Claude history reload does not resurrect a cut prompt as pending")
unittest
{
	import std.algorithm : any;
	import std.array : join;
	import std.file : getSize, mkdir, rmdirRecurse, tempDir, write, readText;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.claude_branches : claudeLegacyQueueRewindRows, claudeQueueCutRows, claudeQueueRewindRows;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_store : truncateJsonl;

	auto scratch = TestDir("hp");
	auto dir = buildPath(scratch.path, "cydo-queue-cut-replay");
	mkdir(dir);
	scope(exit) rmdirRecurse(dir);
	auto path = buildPath(dir, "S.jsonl");

	enum tid = 1;
	auto td = TaskData(tid, "local", dir);
	td.agentName = "claude";
	td.agentSessionId = "S";

	auto agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, dir);
	HistoryEventPipelineHost host;
	host.getTask = (int t) => t == tid ? &td : null;
	host.resolveTaskHistory = (int t) => TaskHistoryResolution.access(
		HistoryAccess(agent, profile, td.agentSessionId, path));
	host.injectAgentNameIntoSessionInit = (string translated, string agentName) => translated;
	host.normalizeKnownSystemMessageMeta = (string translated, int t) => translated;
	host.makeTaskDiagnosticEventJson = (string subject, string body) => "";
	host.broadcastHistoryOperations = (int t) {};
	auto pipeline = new HistoryEventPipeline(host);

	string[] replayMismatches;
	void checkReload(string mechanism, bool expectPendingY)
	{
		td.history.reset(Watermark.atBytes(getSize(path)));
		pipeline.ensureHistoryLoaded(tid);
		assert(td.history.isLoaded, mechanism);

		@JSONPartial static struct ReplayItem
		{
			string type;
			@JSONOptional string item_type;
			@JSONOptional string text;
			@JSONOptional ContentBlock[] content;
			@JSONOptional bool pending;
		}

		bool sawRetainedReply, sawPendingY;
		foreach (i, ref const(Data) entry; td.history)
		{
			auto event = jsonParse!ReplayItem(parseRawTaskEnvelope(cast(string) entry.toGC()).event);
			if (event.type == "user_message/consumed")
				replayMismatches ~= mechanism ~ " replay confirmed a removed prompt or consumed pending Y";
			if (event.type != "item/started")
				continue;
			if (event.item_type == "user_message")
			{
				if (event.content.any!(block => block.type == "text" && block.text == "X"))
					replayMismatches ~= mechanism ~ " replay emitted the undone prompt X";
				if (event.content.any!(block => block.type == "text" && block.text == "steer abandoned turn"))
					replayMismatches ~= mechanism ~ " replay emitted the abandoned steer";
				if (event.pending && event.content.any!(block => block.type == "text" && block.text == "Y"))
					sawPendingY = true;
			}
			if (event.item_type == "text" && event.text == "prior reply")
				sawRetainedReply = true;
		}
		if (sawPendingY != expectPendingY)
			replayMismatches ~= mechanism ~ " replay has the wrong pending state for Y";
		assert(sawRetainedReply, mechanism ~ " replay must retain the previous assistant reply");
	}

	write(path, claudeQueueCutRows.join("\n") ~ "\n");
	assert(truncateJsonl(path, readText(path), 7, &agent.historyLinesDependentOn) >= 0);
	checkReload("JSONL truncation", false);

	write(path, claudeQueueRewindRows.join("\n") ~ "\n");
	checkReload("native rewind with absorbed steering", true);
	write(path, claudeLegacyQueueRewindRows.join("\n") ~ "\n");
	checkReload("native rewind with legacy dequeue steering", true);
	assert(replayMismatches.length == 0, replayMismatches.join("\n"));
}

version (unittest) private final class DeferredFileHistoryJobs
{
	HistoryLoaded[] completions;

	void dispatch(FileHistoryRead delegate() job, FileHistoryDone done)
	{
		FileHistoryRead result;
		Exception failure;
		try result = job();
		catch (Exception error) failure = error;
		completions ~= () { done(result, failure); };
	}

	void release()
	{
		assert(completions.length > 0);
		auto done = completions[0];
		completions = completions[1 .. $];
		done();
	}
}

version (unittest) private final class FileHistoryPipelineFixture
{
	import cydo.agent.contract : TaskResource;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : mkdir, mkdirRecurse, remove, write;

	enum owner = 1, child = 2;
	enum original = "original transcript prompt";
	enum replacement = "replacement transcript prompt";
	enum live = `{"type":"process/stderr","text":"live history row"}`;

	TaskData session;
	TaskData* resource;
	HistoryAccess sessionAccess, resourceAccess;
	DeferredFileHistoryJobs jobs;
	HistoryEventPipeline pipeline;
	TestClient client;
	bool deleted;
	string[] calls;
	ResourceDiscovery[] discoveries;
	string[] publications;

	this(string root, FileHistoryRunner runner = null)
	{
		session = TaskData(owner, "local", root);
		session.agentSessionId = "session";
		auto agent = new ClaudeCodeAgent;
		auto profile = NativeHistoryProfile(agent.driver, root);
		sessionAccess = HistoryAccess(agent, profile, session.agentSessionId, buildPath(root, "session.jsonl"));
		writeSession(original);
		client = new TestClient;
		jobs = new DeferredFileHistoryJobs;
		pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: &getTask,
			resolveTaskHistory: &resolve,
			runFileHistoryJob: runner is null ? &jobs.dispatch : runner,
			injectAgentNameIntoSessionInit: (string event, string) => event,
			normalizeKnownSystemMessageMeta: (string event, int) => event,
			historyOperations: (int, Agent) => HistoryOperations.init,
			taskState: (int id) => TaskStateMessage(tid: id),
			subscribe: (Client, int, Nullable!HistoryOperations, ulong) {},
			subscribers: (int) => cast(Client[]) null,
			sendToSubscribed: (int, Data frame, Nullable!ulong, scope void delegate()) {
				publications ~= cast(string) frame.toGC();
			},
			discoverResources: (int id, ResourceDiscovery[] found) {
				assert(id == owner);
				discoveries = found;
				calls ~= "discover";
			},
			broadcastHistoryOperations: (int id) {
				assert(id == owner);
				calls ~= "broadcast";
			},
			publishTaskSnapshot: (int id) { assert(id == child); },
			resourceHistoryInvalidated: (int id, Client[], TaskReloadReason, string) { assert(id == child); },
		));
	}

	TaskData* getTask(int id)
	{
		if (id == owner)
			return deleted ? null : &session;
		assert(id == child && resource.tid == child);
		return resource;
	}

	TaskHistoryResolution resolve(int id)
	{
		assert(id == owner || id == child);
		return TaskHistoryResolution.access(id == owner ? sessionAccess : resourceAccess);
	}

	static string transcript(string prompt)
	{
		return `{"type":"user","uuid":"prompt","parentUuid":null,"message":{"role":"user","content":"`
			~ prompt ~ `"}}` ~ "\n";
	}

	void writeSession(string prompt)
	{
		auto content = transcript(prompt);
		write(sessionAccess.path, content);
		session.history.reload(Watermark.atBytes(content.length));
	}

	HistoryAccess accessAt(string path, HistoryTarget target = HistoryTarget.init)
	{
		return HistoryAccess(sessionAccess.agent, sessionAccess.profile, sessionAccess.sessionId, path, target);
	}

	// Resolve while the path is readable, then make the actual read fail.
	TaskHistoryResolution replaceResolvedFileWithDirectory(string path)
	{
		write(path, transcript(original));
		auto resolution = TaskHistoryResolution.access(accessAt(path));
		remove(path);
		mkdir(path);
		return resolution;
	}

	void addResource(TaskResourceKind kind, string path)
	{
		resource = new TaskData(child, "local", sessionAccess.profile.root);
		resource.parentTid = owner;
		resource.resource = TaskResource(kind, "child");
		resourceAccess = accessAt(path, HistoryTarget(kind, "child"));
	}

	void addSidecar(string root)
	{
		auto directory = buildPath(root, "session", "subagents");
		mkdirRecurse(directory);
		write(buildPath(directory, "agent-child.meta.json"),
			`{"agentType":"Explore","toolUseId":"launch-child"}`);
		write(buildPath(directory, "agent-child.jsonl"), transcript("child transcript prompt"));
	}

	void request(int id = owner) { pipeline.handleRequestHistory(client, id); }

	string[] assertReply(int id = owner, size_t offset = 0)
	{
		auto task = getTask(id);
		assert(task.history.isLoaded);
		auto frames = client.sent[offset .. $];
		assert(frames.length == task.history.length + 3);
		auto start = jsonParse!TaskHistoryStartMessage(frames[0]);
		assert(start.type == "task_history_start" && start.tid == id);
		auto end = jsonParse!TaskHistoryEndMessage(frames[$ - 1]);
		assert(end.type == "task_history_end" && end.tid == id);
		string[] events;
		foreach (seq, frame; frames[1 .. $ - 2])
		{
			auto row = jsonParse!TaskEventSeqEnvelope(frame);
			assert(row.tid == id && row.seq == seq);
			events ~= row.event.json.idup;
		}
		return events;
	}

	string assertError(int id = owner)
	{
		assert(client.sent.length == 1);
		auto error = jsonParse!ErrorMessage(client.sent[0]);
		assert(error.type == "error" && error.tid == id && error.operation == "request_history");
		return error.message;
	}
}

@("Opening file history waits for the read and replays buffered live events last")
unittest
{
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);

	f.request();
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);
	f.pipeline.appendAndBroadcastTaskEvent(f.owner, TranslatedEvent(f.live, null));
	assert(f.client.sent.length == 0 && f.publications.length == 0);

	f.jobs.release();
	auto events = f.assertReply();
	assert(events.length > 1 && events[$ - 1] == f.live);
	assert(events[0 .. $ - 1].any!(event => event.canFind(f.original)));
	assert(f.publications.length == 0);
}

@("Reloading file history drops an in-flight read and dispatches the new watermark")
unittest
{
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	f.request();
	f.writeSession(f.replacement);

	f.jobs.release();
	assert(!f.session.history.isLoaded && f.client.sent.length == 0 && f.calls.length == 0);
	drainNextTicks();
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);

	f.jobs.release();
	auto events = f.assertReply();
	assert(events.any!(event => event.canFind(f.replacement)));
	assert(!events.any!(event => event.canFind(f.original)));
}

@("A synchronous load supersedes a worker held across a loaded reset and a deferred reset")
unittest
{
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);

	f.request();
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);
	f.session.history.reset(Watermark.none());
	drainNextTicks();
	assert(f.assertReply().length == 0);

	const offset = f.client.sent.length;
	f.writeSession(f.replacement);
	assert(!f.session.history.isLoaded && !f.session.history.isLoading);
	f.pipeline.ensureHistoryLoaded(f.owner);
	assert(f.session.history.isLoaded && f.jobs.completions.length == 1);
	auto calls = f.calls.dup;

	f.jobs.release();
	assert(f.client.sent.length == offset && f.calls == calls);
	f.request();
	auto events = f.assertReply(f.owner, offset);
	assert(events.any!(event => event.canFind(f.replacement)));
	assert(!events.any!(event => event.canFind(f.original)));
}

@("Deleting a task settles its queued continuation and drops the stale file read")
unittest
{
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	int settled;
	f.pipeline.whenHistoryLoaded(f.owner, () {
		assert(f.getTask(f.owner) is null);
		settled++;
	});
	assert(settled == 0 && f.jobs.completions.length == 1);
	f.deleted = true;
	f.pipeline.taskDeleted(f.owner);
	assert(settled == 1);

	f.jobs.release();
	assert(settled == 1 && f.client.sent.length == 0 && f.publications.length == 0);
	assert(f.calls.length == 0 && f.jobs.completions.length == 0);
}

@("Synchronous file history preemption delivers the queued replay immediately")
unittest
{
	import std.file : write;
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	f.request();
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);
	// Change the on-disk read without changing the generation.
	write(f.sessionAccess.path, f.transcript("updated transcript prompt "));
	f.pipeline.ensureHistoryLoaded(f.owner);

	auto events = f.assertReply();
	assert(events.any!(event => event.canFind("updated transcript prompt")));
	assert(f.calls == ["discover", "broadcast"]);
	f.jobs.release();
	assert(f.assertReply() == events && f.calls == ["discover", "broadcast"]);
}

@("A file read failure replies once and advances the history queue")
unittest
{
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	auto directory = buildPath(scratch.path, "directory.jsonl");
	auto staleResolution = f.replaceResolvedFileWithDirectory(directory);
	f.pipeline.host_.resolveTaskHistory = (int) => staleResolution;
	f.request();
	f.request();
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);

	f.pipeline.host_.resolveTaskHistory = (int id) {
		assert(!f.session.history.isLoading && !f.session.history.isLoaded);
		f.pipeline.host_.resolveTaskHistory = &f.resolve;
		return f.resolve(id);
	};
	f.jobs.release();
	assert(f.assertError().canFind(directory));
	assert(f.jobs.completions.length == 1);
	f.jobs.release();
	assert(f.assertReply(f.owner, 1).any!(event => event.canFind(f.original)));
}

@("A failed synchronous file preemption fails the head and retries the remaining request")
unittest
{
	import std.file : FileException;

	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	f.request();
	f.request();
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);

	auto directory = buildPath(scratch.path, "directory.jsonl");
	auto staleResolution = f.replaceResolvedFileWithDirectory(directory);
	f.pipeline.host_.resolveTaskHistory = (int id) {
		assert(f.session.history.isLoading);
		f.pipeline.host_.resolveTaskHistory = (int nextId) {
			assert(!f.session.history.isLoading && !f.session.history.isLoaded);
			f.pipeline.host_.resolveTaskHistory = &f.resolve;
			return f.resolve(nextId);
		};
		return staleResolution;
	};
	Exception failure;
	try f.pipeline.ensureHistoryLoaded(f.owner);
	catch (FileException error) failure = error;
	assert(failure !is null && f.assertError() == failure.msg);
	assert(f.jobs.completions.length == 2 && f.session.history.isLoading);

	f.jobs.release(); // The job superseded by the synchronous call.
	assert(f.assertError() == failure.msg && f.calls.length == 0);
	assert(!f.session.history.isLoaded && f.jobs.completions.length == 1);
	f.jobs.release();
	assert(f.assertReply(f.owner, 1).any!(event => event.canFind(f.original)));
}

@("File-backed submission acceptance throws when inline preemption cannot read history")
unittest
{
	import std.file : FileException;

	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	f.request();
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);

	auto directory = buildPath(scratch.path, "directory.jsonl");
	auto unreadable = f.replaceResolvedFileWithDirectory(directory);
	f.pipeline.host_.resolveTaskHistory = (int) => unreadable;
	FileException failure;
	try f.pipeline.appendUnconfirmedUserMessage(f.owner, [ContentBlock("text", "accepted prompt")]);
	catch (FileException error) failure = error;
	assert(failure !is null && failure.msg.canFind(directory));
	assert(f.assertError() == failure.msg);
	assert(!f.session.history.isLoaded && !f.session.history.isLoading);
	assert(f.publications.length == 0);

	f.jobs.release();
	assert(f.assertError() == failure.msg);
	assert(!f.session.history.isLoaded && f.calls.length == 0 && f.publications.length == 0);
}

version (unittest) private void assertFileRunnerFailureRetries(bool virtualHistory)
{
	import std.file : write;
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	const id = virtualHistory ? f.child : f.owner;
	if (virtualHistory)
	{
		auto path = buildPath(scratch.path, "child.jsonl");
		write(path, f.transcript(f.original));
		f.addResource(TaskResourceKind.claude_subagent, path);
	}
	enum message = "Could not schedule history read";
	f.pipeline.host_.runFileHistoryJob = (FileHistoryRead delegate() job, FileHistoryDone done) {
		throw new Exception(message);
	};

	f.request(id);
	assert(f.assertError(id) == message);
	assert(f.jobs.completions.length == 0);
	f.pipeline.host_.runFileHistoryJob = &f.jobs.dispatch;

	f.request(id);
	assert(f.jobs.completions.length == 1 && f.assertError(id) == message);
	f.jobs.release();
	assert(f.assertReply(id, 1).any!(event => event.canFind(f.original)));
}

@("A whole-file runner that throws before scheduling leaves history retryable")
unittest
{
	assertFileRunnerFailureRetries(false);
}

@("A virtual-file runner that throws before scheduling leaves history retryable")
unittest
{
	assertFileRunnerFailureRetries(true);
}

version (unittest) private void assertFileInstallCallbackFailure(bool virtualHistory, bool preempt)
{
	import std.file : write;
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	const id = virtualHistory ? f.child : f.owner;
	enum message = "Could not publish installed history";
	int callbacks;
	void failAfterInstall(int installedId)
	{
		assert(installedId == id && f.getTask(id).history.isLoaded);
		callbacks++;
		throw new Exception(message);
	}
	if (virtualHistory)
	{
		auto path = buildPath(scratch.path, "child.jsonl");
		write(path, f.transcript(f.original));
		f.addResource(TaskResourceKind.claude_subagent, path);
		f.pipeline.host_.subscribers = (int installedId) {
			failAfterInstall(installedId);
			return cast(Client[]) null;
		};
	}
	else
		f.pipeline.host_.broadcastHistoryOperations = &failAfterInstall;

	f.request(id);
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);
	if (preempt)
	{
		auto path = virtualHistory ? f.resourceAccess.path : f.sessionAccess.path;
		write(path, f.transcript("updated transcript prompt "));
		Exception failure;
		try f.pipeline.ensureHistoryLoaded(id);
		catch (Exception error) failure = error;
		assert(failure !is null && failure.msg == message);
	}
	else
		f.jobs.release();

	assert(callbacks == 1 && f.assertError(id) == message);
	f.request(id);
	auto events = f.assertReply(id, 1);
	const expected = preempt ? "updated transcript prompt" : f.original;
	assert(events.any!(event => event.canFind(expected)));
	if (preempt)
	{
		f.jobs.release();
		assert(f.assertReply(id, 1) == events);
	}
	assert(callbacks == 1 && f.jobs.completions.length == 0);
}

@("Deferred whole-file installation reports a throwing callback once")
unittest
{
	assertFileInstallCallbackFailure(false, false);
}

@("Deferred virtual-file installation reports a throwing callback once")
unittest
{
	assertFileInstallCallbackFailure(true, false);
}

@("Synchronous whole-file preemption reports a throwing callback and drops the stale read")
unittest
{
	assertFileInstallCallbackFailure(false, true);
}

@("Synchronous virtual-file preemption reports a throwing callback and drops the stale read")
unittest
{
	assertFileInstallCallbackFailure(true, true);
}

version (unittest) private void assertDeferredClaudePromptVerdict(bool sameSize, bool discoveryDiagnostic = false)
{
	import cydo.agent.contract : LiveHistoryContext, LiveHistoryWatchResolution, LiveHistoryWatchTarget;
	import cydo.workflow.history.jsonl_tracker : ClaudeLaunchBaseline;
	import std.algorithm : filter;
	import std.array : array, replace;
	import std.file : write;

	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	auto path = f.sessionAccess.path;
	auto unique = f.transcript("another transcript prompt").replace(`"uuid":"prompt"`, `"uuid":"unique"`);
	auto duplicate = unique.replace(`"uuid":"unique"`, `"uuid":"prompt"`);
	auto original = f.transcript(f.original) ~ (sameSize ? unique : "");
	auto rewritten = f.transcript(f.original) ~ duplicate;
	assert(sameSize ? original.length == rewritten.length : original.length < rewritten.length);
	write(path, original);
	f.session.history.reload(Watermark.atBytes(original.length));

	JsonlTracker tracker;
	tracker.getTask = &f.getTask;
	tracker.resolveTaskHistory = &f.resolve;
	tracker.historyGeneration = (int id) => f.getTask(id).history.generation;
	auto context = LiveHistoryContext(f.sessionAccess.agent, f.sessionAccess.profile, f.sessionAccess.sessionId);
	tracker.resolveLiveHistoryWatch = (int) =>
		LiveHistoryWatchResolution.target(LiveHistoryWatchTarget(context, path));
	tracker.startClaudeFeed(f.owner, ClaudeLaunchBaseline.read(path));
	f.pipeline.host_.captureClaudePromptSeed = &tracker.captureClaudePromptSeed;
	assert(!tracker.persistedClaudeUserUuids(f.owner).ambiguous("prompt"));
	auto observeNewerVerdict = tracker.captureClaudePromptSeed(f.owner, path);

	enum subject = "Claude subagent discovery failed";
	if (discoveryDiagnostic)
	{
		f.addSidecar(scratch.path);
		f.pipeline.host_.makeTaskDiagnosticEventJson = (string title, string body) =>
			`{"type":"cydo/task_diagnostic","subject":` ~ cast(string) toJson(title).representation ~ "}";
		f.pipeline.host_.discoverResources = (int tid, ResourceDiscovery[] discoveries) {
			assert(tid == f.owner && discoveries.any!(entry => entry.resource.id == "child"));
			f.pipeline.appendTaskDiagnostic(tid, subject, "Missing ancestor");
		};
	}

	f.request();
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);
	write(path, rewritten);
	assert(tracker.persistedClaudeUserUuids(f.owner).ambiguous("prompt"));
	f.jobs.release();

	auto events = f.assertReply();
	auto prompts = events.filter!(event => event.canFind(f.original)).array;
	assert(prompts.length == 1);
	auto prompt = jsonParse!HistoryBoundaryEvent(prompts[0]);
	assert(prompt.native_uuid_ambiguous && prompt.history_boundary.anchor.length == 0);
	if (discoveryDiagnostic)
	{
		assert(events.filter!(event => event.canFind(subject)).array.length == 1);
		assert(f.publications.length == 1 && f.publications[0].canFind(subject));
	}
	auto retained = observeNewerVerdict.newerVerdict();
	assert(!retained.isNull && retained.get.ambiguous("prompt"));
}

@("Deferred Claude replay withholds a prompt boundary after the transcript grows")
unittest
{
	assertDeferredClaudePromptVerdict(false);
}

@("Deferred Claude replay withholds a prompt boundary after a same-size transcript rewrite")
unittest
{
	assertDeferredClaudePromptVerdict(true);
}

@("Deferred Claude replay folds a newer verdict before discovery publishes an owner diagnostic")
unittest
{
	assertDeferredClaudePromptVerdict(true, true);
}

@("A background Claude rewind grammar rejection installs one latched diagnostic")
unittest
{
	import std.file : write;
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	enum malformed = `{"type":"last-prompt","rewound":true,"cutUuid":"cut"}` ~ "\n";
	bool latched;
	f.pipeline.host_.latchClaudeHistoryRejection = (int id) {
		assert(id == f.owner);
		auto first = !latched;
		latched = true;
		return first;
	};
	f.pipeline.host_.makeTaskDiagnosticEventJson = (string subject, string body) {
		assert(body.canFind("missing required field [line 1, field leafUuid]"));
		return `{"type":"cydo/task_diagnostic","subject":` ~ cast(string) toJson(subject).representation ~ "}";
	};
	write(f.sessionAccess.path, malformed);
	auto watermark = Watermark.atBytes(malformed.length);
	f.session.history.reload(watermark);
	f.request();
	assert(!latched && f.client.sent.length == 0);
	f.jobs.release();
	auto events = f.assertReply();
	assert(latched && events.length == 1 && events[0].canFind("Failed to load session history"));

	f.client.sent = null;
	f.session.history.reload(watermark);
	f.request();
	f.jobs.release();
	assert(f.assertReply().length == 0);
	assert(f.publications.length == 1);
}

@("Changing a virtual file resolution drops the in-flight resource read")
unittest
{
	import std.file : write;
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	auto path = buildPath(scratch.path, "child.jsonl");
	write(path, f.transcript(f.original));
	f.addResource(TaskResourceKind.claude_subagent, path);
	f.request(f.child);

	f.resourceAccess = f.accessAt(buildPath(scratch.path, "replacement.jsonl"), f.resourceAccess.target);
	write(f.resourceAccess.path, f.transcript(f.replacement));
	f.pipeline.resolveResource(f.child, invalidate: true);
	f.jobs.release();
	assert(f.client.sent.length == 0 && !f.resource.history.isLoaded);
	drainNextTicks();
	assert(f.jobs.completions.length == 1);
	f.jobs.release();
	auto events = f.assertReply(f.child);
	assert(events.any!(event => event.canFind(f.replacement)));
	assert(!events.any!(event => event.canFind(f.original)));
}

@("A missing virtual file becomes an empty missing history after release")
unittest
{
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	f.addResource(TaskResourceKind.claude_subagent, buildPath(scratch.path, "absent.jsonl"));
	f.request(f.child);
	assert(!f.resource.resourceMissing && f.client.sent.length == 0);

	f.jobs.release();
	assert(f.resource.resourceMissing && f.assertReply(f.child).length == 0);
}

@("Synchronous virtual file loading supersedes the pending read")
unittest
{
	import std.file : write;
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	auto path = buildPath(scratch.path, "child.jsonl");
	write(path, f.transcript(f.original));
	f.addResource(TaskResourceKind.claude_subagent, path);
	f.request(f.child);
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);

	write(path, f.transcript(f.replacement));
	f.pipeline.ensureHistoryLoaded(f.child);
	auto events = f.assertReply(f.child);
	assert(events.any!(event => event.canFind(f.replacement)));

	f.jobs.release();
	assert(f.assertReply(f.child) == events);
	assert(historyEvent(f.resource.history[0]).canFind(f.replacement));
}

@("A pre-undo history request waits for the owner and its discovery")
unittest
{
	import std.file : write;
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	auto path = buildPath(scratch.path, "pre-undo.jsonl");
	f.addResource(TaskResourceKind.claude_pre_undo, path);
	f.pipeline.host_.discoverResources = (int id, ResourceDiscovery[]) {
		assert(id == f.owner && f.session.history.isLoaded);
		assert(f.client.sent.length == 0 && f.jobs.completions.length == 0);
		write(path, f.transcript(f.original));
		f.calls ~= "discover";
	};

	f.request(f.child);
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);
	assert(!f.session.history.isLoaded && !f.resource.history.isLoaded);
	f.jobs.release();
	assert(f.calls == ["discover", "broadcast"]);
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);
	f.jobs.release();
	assert(f.assertReply(f.child).any!(event => event.canFind(f.original)));
}

@("An owner read failure forwards one pre-undo request error and the next view retries")
unittest
{
	import std.file : write;
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	auto directory = buildPath(scratch.path, "directory.jsonl");
	auto path = buildPath(scratch.path, "pre-undo.jsonl");
	auto staleResolution = f.replaceResolvedFileWithDirectory(directory);
	write(path, f.transcript(f.original));
	f.addResource(TaskResourceKind.claude_pre_undo, path);
	f.pipeline.host_.resolveTaskHistory = (int id) =>
		id == f.owner ? staleResolution : f.resolve(id);
	f.request(f.child);
	f.request(f.child);
	assert(f.jobs.completions.length == 1 && f.client.sent.length == 0);

	f.pipeline.host_.resolveTaskHistory = &f.resolve;
	f.jobs.release();
	assert(f.assertError(f.child).canFind(directory));
	assert(f.jobs.completions.length == 1 && f.session.history.isLoading);
	f.jobs.release();
	assert(f.client.sent.length == 1 && f.jobs.completions.length == 1);
	f.jobs.release();
	assert(f.assertReply(f.child, 1).any!(event => event.canFind(f.original)));
}

@("Claude file completion installs history before discovery, verdict and operations")
unittest
{
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	f.addSidecar(scratch.path);
	f.pipeline.host_.discoverResources = (int id, ResourceDiscovery[] found) {
		assert(id == f.owner && f.session.history.isLoaded);
		assert(historyEvent(f.session.history[0]).canFind(f.original));
		assert(found.length == 1 && found[0].resource.id == "child" && found[0].toolUseId == "launch-child");
		f.calls ~= "discover";
	};
	f.pipeline.host_.captureClaudePromptSeed = (int id, string path) {
		assert(id == f.owner);
		return JsonlTracker.ClaudePromptSeed(
			() => Nullable!(ClaudeCodeAgent.HistoryPromptUuids).init,
			(string content, size_t bytes, ClaudeCodeAgent.HistoryPromptUuids uuids, const(string)[] ambiguous) {
				f.calls ~= "seed";
			});
	};

	f.request();
	assert(f.calls.length == 0);
	f.jobs.release();
	f.assertReply();
	assert(f.calls == ["discover", "seed", "broadcast"]);
}

@("Threaded Claude file history matches inline replay and sidecar discovery")
unittest
{
	import core.thread : Thread;
	auto scratch = TestDir("hp");
	auto inlineReplay = new FileHistoryPipelineFixture(scratch.path,
		(job, done) { HistoryEventPipeline.runInlineFileHistoryJob(job, done); });
	inlineReplay.addSidecar(scratch.path);
	inlineReplay.request();
	auto expected = inlineReplay.assertReply();
	assert(expected.length > 0 && inlineReplay.discoveries.length == 1);

	auto loopThread = Thread.getThis();
	auto threaded = new FileHistoryPipelineFixture(scratch.path, (job, done) {
		HistoryEventPipeline.runThreadedFileHistoryJob(() {
			assert(Thread.getThis() !is loopThread);
			return job();
		}, (result, failure) {
			assert(Thread.getThis() is loopThread);
			done(result, failure);
		});
	});
	threaded.request();
	assert(!threaded.session.history.isLoaded && threaded.client.sent.length == 0);
	socketManager.loop();
	assert(threaded.assertReply() == expected);
	assert(threaded.calls == inlineReplay.calls && threaded.discoveries == inlineReplay.discoveries);
	foreach (i; 0 .. expected.length)
	{
		assert(threaded.session.history.rawAt(i) == inlineReplay.session.history.rawAt(i));
		assert(threaded.session.history.sourceLineAt(i) == inlineReplay.session.history.sourceLineAt(i));
	}
}

@("A replay normalization failure replies once and advances the history queue")
unittest
{
	auto scratch = TestDir("hp");
	auto f = new FileHistoryPipelineFixture(scratch.path);
	auto pipeline = f.pipeline;
	auto ws = f.client;
	auto task = &f.session;
	enum tid = FileHistoryPipelineFixture.owner;
	// Keep this test focused on the reply failure after loading.
	task.history.reload(Watermark.atBytes(0));
	pipeline.ensureHistoryLoaded(tid);

	task.history.appendLive(Data(toJson(TaskEventEnvelope(tid, 1,
		JSONFragment(`{"type":"process/stderr","text":"replay row"}`))).representation), null);
	pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int id) {
		pipeline.host_.normalizeKnownSystemMessageMeta = (string next, int nextId) => next;
		pipeline.handleRequestHistory(ws, tid);
		assert(ws.sent.length == 0);
		throw new Exception("replay normalization failed");
	};

	pipeline.handleRequestHistory(ws, tid);

	assert(ws.sent.length == 5);
	auto error = jsonParse!ErrorMessage(ws.sent[0]);
	assert(error.tid == tid && error.operation == "request_history");
	assert(error.message == "replay normalization failed");
	assert(jsonParse!TaskHistoryStartMessage(ws.sent[1]).type == "task_history_start");
	assert(jsonParse!TaskHistoryEndMessage(ws.sent[4]).type == "task_history_end");
}

@("Question event lookup rejects missing and empty correlation IDs")
unittest
{
	import ae.net.asockets : DisconnectType;

	auto ws = new TestClient;
	scope(exit) ws.disconnect("test complete", DisconnectType.requested);
	auto f = new DriverHistoryPipelineFixture;
	f.pipeline.host_.sendTo = (Client, Data data) { f.sent ~= cast(string) data.toGC(); };
	foreach (correlation; ["", `,"correlation_id":""`])
	{
		f.pipeline.handleLocateQuestionEvent(ws, f.tid,
			`{"type":"locate_question_event","tid":1,"event":{"qid":1,"event":"question_received"}` ~ correlation ~ "}");
		auto error = jsonParse!ErrorMessage(f.sent[$ - 1]);
		assert(error.tid == f.tid && error.operation == ErrorOperation.locate_question_event);
		assert(error.message == "Invalid question event request");
	}
	assert(f.sent.length == 2);
}

@("A Copilot SDK read error reports driverRead through the served history pipeline")
unittest
{
	import ae.utils.jsonrpc : JsonRpcError, JsonRpcErrorCode, JsonRpcResponse;
	import cydo.agent.contract : DriverHistoryLaunch;
	import cydo.agent.drivers.copilot : CopilotAgent, TestCopilotEchoOrder;
	import cydo.foundation.testing : drainNextTicksAndDueTimers;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto test = new TestCopilotEchoOrder(false);
	auto agent = new CopilotAgent;
	const profile = NativeHistoryProfile(AgentDriver.copilot, "/profile");
	auto access = HistoryAccess.driverServed(agent, profile, "echo-order");
	auto fixture = new DriverHistoryPipelineFixture;
	fixture.task.agentName = "copilot";
	fixture.task.agentSessionId = access.sessionId;
	fixture.resolution = TaskHistoryResolution.access(access);
	fixture.pipeline.host_.loadDriverHistory = (int, HistoryAccess resolved) =>
		resolved.historyDriver.loadHistory(resolved.sessionId, profile, () => test.session,
			delegate const(bool[string])() => null,
			delegate DriverHistoryLaunch() { assert(false, "Expected the live SDK host"); });

	bool loaded;
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () { loaded = true; });
	drainNextTicksAndDueTimers();
	auto request = test.connection.takeRequest("sessions.readPersistedEvents");
	JsonRpcResponse response;
	enum rpcError = "Journal unreadable: timestamp must be an ISO 8601 date-time string.";
	response.error = JsonRpcError.fromCode(JsonRpcErrorCode.invalidRequest, rpcError);
	test.connection.respond(request, response);
	drainNextTicksAndDueTimers();
	assert(loaded && fixture.reports.length == 1);
	auto report = fixture.reports[0];
	assert(report.kind == UnavailableHistoryKind.driverRead);
	assert(report.sessionId == access.sessionId && report.detail == rpcError, report.detail);
	test.confirmedExit(0);
	drainNextTicksAndDueTimers();
}

version (unittest) private void assertPiJournalPrompts(string journal, string[] accepted, string[] expected)
{
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : write;

	auto dir = TestDir("pipeline");
	auto path = buildPath(dir.path, "pi-session.jsonl");
	write(path, journal);
	auto agent = new PiAgent;
	enum tid = 1;
	auto task = TaskData(tid, "local", dir.path);
	task.agentSessionId = "01a24823-2ab5-7261-9524-d163e12d615c";
	foreach (text; accepted)
		task.pendingSubmissions ~= PendingSubmission(text, null);
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, dir.path),
		task.agentSessionId, path);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int id) => &task,
		resolveTaskHistory: (int id) => TaskHistoryResolution.access(access),
		broadcastHistoryOperations: (int id) {},
		injectAgentNameIntoSessionInit: (string event, string agentName) => event,
		normalizeKnownSystemMessageMeta: (string event, int id) => event,
	));

	void checkPrompts()
	{
		bool loaded;
		pipeline.whenHistoryLoaded(tid, () { loaded = true; });
		assert(loaded && task.history.isLoaded);
		string[] prompts;
		foreach (seq; 0 .. task.history.length)
		{
			auto frame = jsonParse!TaskEventEnvelope(cast(string) task.history[seq].toGC());
			auto probe = jsonParse!HistoryBoundaryEvent(frame.event.json);
			if (probe.type != "item/started" || probe.item_type != "user_message")
				continue;
			auto prompt = jsonParse!ItemStartedEvent(frame.event.json);
			assert(prompt.content.length == 1 && prompt.content[0].type == "text");
			prompts ~= prompt.content[0].text;
		}
		assert(prompts == expected, toJson(prompts));
	}

	auto watermark = Watermark.atBytes(journal.length);
	task.history.reset(watermark);
	checkPrompts();
	task.history.reload(watermark);
	checkPrompts();
}

@("Pi loads and reloads delivered prompts in journal order")
unittest
{
	assertPiJournalPrompts(import("pi/rpc-retained-fresh-abort.session.jsonl"),
		["run", "A", "B", "C"], ["run", "C", "A"]);
}

@("Pi omits an accepted steer when the journal has only the run prompt")
unittest
{
	import std.array : join;
	import std.range : take;
	import std.string : lineSplitter;

	enum capture = import("pi/rpc-retained-fresh-abort.session.jsonl");
	// Stop the capture after the first aborted response, before C and A arrive.
	auto journal = capture.lineSplitter.take(6).join("\n") ~ "\n";
	assertPiJournalPrompts(journal, ["run", "A"], ["run"]);
}

version (unittest) package(cydo) final class DriverHistoryPipelineFixture
{
	enum tid = 1;
	enum sessionId = "driver-session";
	TaskData task;
	HistoryEventPipeline pipeline;
	TaskHistoryResolution resolution;
	Promise!DriverHistory[] reads;
	UnavailableHistory[] reports;
	string[] sent;

	this(bool resource = false)
	{
		import cydo.runtime.launch.types : NativeHistoryProfile;
		import cydo.workflow.history.native_history : DriverHistoryTestAgent;

		auto agent = new DriverHistoryTestAgent();
		auto profile = NativeHistoryProfile(agent.driver, "/unused-profile");
		auto access = HistoryAccess.driverServed(agent, profile, sessionId);
		task = TaskData(tid, "local", "/tmp");
		task.agentName = "driver";
		task.agentSessionId = sessionId;
		if (resource)
		{
			import cydo.agent.contract : TaskResource;
			import cydo.protocol : TaskResourceKind;
			task.agentSessionId = null;
			task.resource = TaskResource(TaskResourceKind.codex_thread, "child");
			access.target = HistoryTarget(task.resource.kind, task.resource.id);
		}
		else
			task.history.reset(Watermark.driverServed());

		HistoryEventPipelineHost host;
		host.getTask = (int t) => t == tid ? &task : null;
		resolution = TaskHistoryResolution.access(access);
		host.resolveTaskHistory = (int t) => resolution;
		host.sendToSubscribed = (int t, Data data, Nullable!ulong generation, scope void delegate() onEnqueued) { sent ~= cast(string) data.toGC(); };
		host.loadDriverHistory = (int t, HistoryAccess resolved) {
			assert(t == tid && resolved.sessionId == sessionId);
			auto pending = new Promise!DriverHistory;
			reads ~= pending;
			return pending;
		};
		host.injectAgentNameIntoSessionInit = (string translated, string agentName) => translated;
		host.broadcastHistoryOperations = (int t) {};
		host.normalizeKnownSystemMessageMeta = (string event, int) => event;
		host.reportUnavailableHistory = (int t, const ref TaskHistoryResolution resolution) {
			assert(t == tid);
			auto unavailable = resolution.requireUnavailable();
			reports ~= unavailable;
			if (unavailable.kind != UnavailableHistoryKind.driverRead)
			{
				task.history.reset(Watermark.unreadable());
				task.history.load((ulong) => LoadedHistory.init);
			}
		};
		host.subscribers = (int) => cast(Client[]) null;
		pipeline = new HistoryEventPipeline(host);
	}
}

version (unittest) private import cydo.foundation.testing : drainNextTicks;

@("A missing driver-served virtual resource publishes an empty history")
unittest
{
	auto f = new DriverHistoryPipelineFixture(true);
	int[] published;
	f.pipeline.host_.publishTaskSnapshot = (int tid) {
		assert(f.task.resourceMissing);
		assert(f.task.history.isLoaded && f.task.history.length == 0);
		published ~= tid;
	};

	bool loaded;
	f.pipeline.whenHistoryLoaded(f.tid, () { loaded = true; });
	assert(f.reads.length == 1 && !loaded);
	f.reads[0].fulfill(DriverHistory(missingResource: true));
	drainNextTicks();

	assert(loaded);
	assert(published == [f.tid]);
}

@("Two queued reads observe the same missing driver-served generation")
unittest
{
	auto f = new DriverHistoryPipelineFixture(true);
	bool[] publications;
	bool[] invalidations;
	bool[] continuations;
	f.pipeline.host_.publishTaskSnapshot = (int) {
		publications ~= f.task.resourceMissing;
	};
	f.pipeline.host_.resourceHistoryInvalidated = (int, Client[], TaskReloadReason, string) {
		invalidations ~= f.task.resourceMissing;
	};

	f.pipeline.whenHistoryLoaded(f.tid, () { continuations ~= f.task.resourceMissing; });
	f.pipeline.whenHistoryLoaded(f.tid, () { continuations ~= f.task.resourceMissing; });
	assert(f.reads.length == 1 && continuations.length == 0);
	f.reads[0].fulfill(DriverHistory(missingResource: true));
	drainNextTicks();

	import std.conv : text;
	assert(f.reads.length == 1 && continuations == [true, true] && publications == [true]
		&& invalidations.length == 0 && f.task.resourceMissing && f.task.history.isLoaded,
		text("reads=", f.reads.length, " continuations=", continuations, " publications=", publications,
			" invalidations=", invalidations, " missing=", f.task.resourceMissing,
			" loaded=", f.task.history.isLoaded));
}

@("A missing driver result is retried after owner lineage changes or explicit invalidation")
unittest
{
	auto f = new DriverHistoryPipelineFixture(true);
	bool[] publications;
	f.pipeline.host_.publishTaskSnapshot = (int) { publications ~= f.task.resourceMissing; };
	f.pipeline.host_.resourceHistoryInvalidated = (int, Client[], TaskReloadReason, string) {};

	int replies;
	f.pipeline.whenHistoryLoaded(f.tid, () { replies++; });
	f.reads[0].fulfill(DriverHistory(missingResource: true));
	drainNextTicks();
	assert(replies == 1 && f.task.resourceMissing && f.task.history.length == 0);

	f.pipeline.whenHistoryLoaded(f.tid, () { replies++; });
	assert(replies == 2 && f.reads.length == 1 && publications == [true]);

	f.resolution.resourceOwnerHistoryLineage++;
	f.pipeline.whenHistoryLoaded(f.tid, () { replies++; });
	assert(f.reads.length == 2 && replies == 2 && !f.task.resourceMissing);
	f.reads[1].fulfill(DriverHistory(missingResource: true));
	drainNextTicks();
	assert(replies == 3 && f.task.resourceMissing && f.task.history.length == 0);

	f.pipeline.resourceHistoryStale(f.tid);
	f.pipeline.whenHistoryLoaded(f.tid, () { replies++; });
	assert(f.reads.length == 3 && replies == 3 && !f.task.resourceMissing);
	f.reads[2].fulfill(DriverHistory([TranslatedEvent(
		`{"type":"turn/stop","uuid":"restored"}`, "restored prefix")]));
	drainNextTicks();
	assert(replies == 4 && !f.task.resourceMissing && f.task.history.length == 1);
	assert(f.task.history.rawAt(0) == "restored prefix");
}

@("A whole-session driver read cannot report a missing resource")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto f = new DriverHistoryPipelineFixture;
	f.pipeline.whenHistoryLoaded(f.tid, () {});
	assert(f.reads.length == 1);
	f.reads[0].fulfill(DriverHistory(missingResource: true));
	assertThrown!AssertError(drainNextTicks());
}

@("Antigravity diagnostics and their raw records survive a driver history reload")
unittest
{
	auto f = new DriverHistoryPipelineFixture;
	f.pipeline.whenHistoryLoaded(f.tid, () {});
	f.reads[$ - 1].fulfill(DriverHistory.init);
	drainNextTicks();

	enum raw = `{"sessionUpdate":"agent_message_chunk"}`;
	enum diagnostic = `{"type":"cydo/task_diagnostic","severity":"error","subject":"Antigravity session failed","body":"Unexpected turn output"}`;
	f.pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(`{"type":"process/stderr","text":"old output"}`, null));
	f.pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(diagnostic, raw, AbsTime(4243)));

	f.task.history.reload(Watermark.driverServed());
	f.task.history.reload(Watermark.driverServed());
	auto generation = f.task.history.beginDriverLoad();
	f.task.history.completeDriverLoad(generation, LoadedHistory.init, 0);
	assert(f.task.history.length == 1);
	assert(f.task.history.rawAt(0) == raw);
	auto restored = jsonParse!TaskEventEnvelope(cast(string) f.task.history[0].toGC());
	assert(restored.ts == 4243 && restored.event.json == diagnostic);

	f.task.history.reset(Watermark.none());
	assert(f.task.history.length == 0);
}

@("Buffered acceptance survives a superseding history reset")
unittest
{
	import ae.net.asockets : DisconnectType;
	import std.algorithm : countUntil;
	import std.json : parseJSON;

	foreach (queuedOrigin; [false, true])
	foreach (replacement; [Watermark.driverServed(), Watermark.none(), Watermark.unreadable()])
	{
		auto fixture = new DriverHistoryPipelineFixture;
		auto pipeline = fixture.pipeline;
		enum tid = DriverHistoryPipelineFixture.tid;
		auto origin = new TestClient;
		scope (exit) origin.disconnect("test complete", DisconnectType.requested);
		auto requester = queuedOrigin ? origin : new TestClient;
		scope (exit)
			if (requester !is origin)
				requester.disconnect("test complete", DisconnectType.requested);
		pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int) => event;
		pipeline.host_.historyOperations = (int, Agent) => HistoryOperations.init;
		pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid);
		pipeline.host_.subscribe = (Client, int, Nullable!HistoryOperations, ulong generation) {};
		pipeline.host_.isSubscribed = (Client socket, int) => socket is origin;
		pipeline.host_.sendBufferedHistory = (int, Data data, scope Client[] excluded, ulong, scope void delegate()) {
			assert(fixture.task.history.isLoaded && fixture.task.history.length == 1);
			if (!excluded.canFind(origin))
				origin.sendForTest(data);
		};

		pipeline.handleRequestHistory(requester, tid);
		enum nonce = "00000000-0000-4000-8000-000000000001";
		pipeline.appendUnconfirmedUserMessage(tid, [ContentBlock("text", "accepted")],
			null, null, nonce, null, nonce, true);
		assert(fixture.reads.length == 1 && origin.sent.length == 0);

		fixture.task.history.reset(Watermark.none());
		fixture.task.history.reload(replacement);
		if (replacement.isDeferred && !replacement.isDriverServed)
			fixture.resolution = TaskHistoryResolution.unavailable(UnavailableHistory(
				UnavailableHistoryKind.context, fixture.task.agentName,
				fixture.task.agentSessionId, "Replacement history is unavailable"));
		else if (!replacement.isDeferred)
			fixture.resolution = TaskHistoryResolution.noSession();
		fixture.reads[0].fulfill(DriverHistory.init);
		drainNextTicks();
		if (replacement.isDriverServed)
		{
			assert(fixture.reads.length == 2 && origin.sent.length == 0);
			fixture.reads[1].fulfill(DriverHistory.init);
			drainNextTicks();
		}
		assert(fixture.task.history.isLoaded && fixture.task.history.length == 1);
		assert(origin.sent.countUntil!(frame => frame.canFind("unconfirmedUserEvent")) == (queuedOrigin ? 1 : 0));
		size_t received;
		foreach (frame; origin.sent)
			if (frame.canFind("unconfirmedUserEvent"))
			{
				auto receipt = jsonParse!UnconfirmedUserEventEnvelope(frame);
				assert(parseJSON(frame)["seq"].integer == 0);
				assert(receipt.agent_acked && receipt.browser_nonce == nonce);
				++received;
			}
		assert(received == 1);
		assert(jsonParse!TaskHistoryEndMessage(requester.sent[$ - 1]).type == "task_history_end");
	}
}

@("A buffered acknowledgement follows a successful replay or a subscribed window error")
unittest
{
	import std.json : parseJSON;
	import ae.net.asockets : DisconnectType;

	foreach (invalidBound; [false, true])
	foreach (readFails; [false, true])
	foreach (subscribed; [false, true])
	{
		auto fixture = new DriverHistoryPipelineFixture;
		auto pipeline = fixture.pipeline;
		enum tid = DriverHistoryPipelineFixture.tid;
		auto origin = new TestClient;
		scope(exit) origin.disconnect("test complete", DisconnectType.requested);
		pipeline.host_.isSubscribed = (Client ws, int) => subscribed && ws is origin;
		pipeline.host_.historyOperations = (int, Agent) => HistoryOperations.init;
		pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid);
		pipeline.host_.subscribe = (Client, int, Nullable!HistoryOperations, ulong generation) {};
		pipeline.host_.sendBufferedHistory = (int, Data data, scope Client[] excluded, ulong, scope void delegate()) {
			if (subscribed && !excluded.canFind(origin))
				origin.sendForTest(data);
		};

		pipeline.handleRequestHistory(origin, tid, 1, invalidBound ? 100 : 0);
		assert(fixture.reads.length == 1 && fixture.task.history.isLoading);
		enum nonce = "00000000-0000-4000-8000-000000000001";
		pipeline.appendUnconfirmedUserMessage(tid, [ContentBlock("text", "prompt")],
			null, null, nonce, null, nonce, true);
		drainNextTicks();
		assert(origin.sent.length == 0, "Receipt arrived before history replay");

		if (readFails)
			fixture.reads[0].reject(new Exception("driver read failed"));
		else
			fixture.reads[0].fulfill(DriverHistory.init);
		drainNextTicks();
		if (invalidBound)
		{
			assert(origin.sent.length == (subscribed ? 2 : 1));
			assert(jsonParse!ErrorMessage(origin.sent[0]).operation == "request_history");
		}
		else
		{
			assert(origin.sent.length >= 3);
			assert(jsonParse!TaskHistoryStartMessage(origin.sent[0]).type == "task_history_start");
			assert(jsonParse!TaskHistoryEndMessage(origin.sent[$ - 1]).type == "task_history_end");
		}
		size_t receipts;
		foreach (frame; origin.sent[1 .. $])
		{
			if ("unconfirmedUserEvent" !in parseJSON(frame))
				continue;
			++receipts;
			auto receipt = jsonParse!UnconfirmedUserEventEnvelope(frame);
			assert(receipt.tid == tid && receipt.correlation_id == nonce && receipt.agent_acked);
			assert(fixture.task.history.length == 1 && parseJSON(frame)["seq"].integer == 0);
		}
		assert(receipts == (invalidBound && !subscribed ? 0 : 1));
	}
}

@("A resolver failure on a resource waiter reprobe closes every reply")
unittest
{
	import ae.net.asockets : DisconnectType;
	import std.algorithm : canFind;
	import cydo.protocol : TaskDiagnosticEvent;

	@JSONPartial static struct Frame { @JSONOptional string type; @JSONOptional JSONFragment event; }
	auto f = new DriverHistoryPipelineFixture(true);
	auto pipeline = f.pipeline;
	bool failResolution;
	bool failDelivery = true;
	pipeline.host_.resolveTaskHistory = (int) {
		if (failResolution)
			throw new Exception("Target adapter failed");
		return f.resolution;
	};
	pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int) {
		if (failDelivery)
		{
			failDelivery = false;
			throw new Exception("Reply normalization failed");
		}
		return event;
	};
	pipeline.host_.resourceHistoryInvalidated = (int, Client[], TaskReloadReason, string) {};
	pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid);
	pipeline.host_.subscribe = (Client, int, Nullable!HistoryOperations, ulong generation) {};
	pipeline.host_.makeTaskDiagnosticEventJson = (string subject, string body) {
		TaskDiagnosticEvent diagnostic;
		diagnostic.subject = subject;
		diagnostic.body = body;
		return toJson(diagnostic);
	};

	auto first = new TestClient;
	scope (exit) first.disconnect("test complete", DisconnectType.requested);
	auto second = new TestClient;
	scope (exit) second.disconnect("test complete", DisconnectType.requested);
	pipeline.handleRequestHistory(first, f.tid);
	pipeline.handleRequestHistory(second, f.tid);
	assert(f.reads.length == 1);
	failResolution = true;
	f.reads[0].fulfill(DriverHistory([TranslatedEvent(`{"type":"turn/stop","uuid":"obsolete"}`, "obsolete")], 0));
	drainNextTicks();
	assert(first.sent.length == 1);
	auto error = jsonParse!ErrorMessage(first.sent[0]);
	assert(error.type == "error" && error.tid == f.tid && error.operation == "request_history");
	assert(second.sent.length == 4);
	assert(jsonParse!Frame(second.sent[0]).type == "task_history_start");
	auto diagnostic = jsonParse!TaskDiagnosticEvent(jsonParse!Frame(second.sent[1]).event.json);
	assert(diagnostic.subject == "Failed to load session history");
	assert(diagnostic.body.canFind("Target adapter failed"));
	assert(jsonParse!Frame(second.sent[2]).type == "task_state");
	assert(jsonParse!Frame(second.sent[3]).type == "task_history_end");
	assert(f.task.history.length == 1 && f.task.history.rawAt(0) is null);
	assert(f.task.history.resourceResolution.kind == TaskHistoryResolutionKind.unavailable);
}

@("Resource reset restarts a queued driver reply without another request")
unittest
{
	import ae.net.asockets : DisconnectType;
	import std.algorithm : count;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	@JSONPartial static struct Frame { @JSONOptional string type; @JSONOptional JSONFragment event; }
	@JSONPartial static struct Row { string uuid; }

	auto f = new DriverHistoryPipelineFixture(true);
	auto pipeline = f.pipeline;
	pipeline.host_.resourceHistoryInvalidated = (int, Client[], TaskReloadReason, string) {};
	pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int) => event;
	pipeline.host_.historyOperations = (int, Agent) => HistoryOperations.init;
	pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid);
	pipeline.host_.subscribe = (Client, int, Nullable!HistoryOperations, ulong generation) {};

	auto initial = new TestClient;
	scope (exit) initial.disconnect("test complete", DisconnectType.requested);
	auto waiting = new TestClient;
	scope (exit) waiting.disconnect("test complete", DisconnectType.requested);
	pipeline.handleRequestHistory(initial, f.tid);
	f.reads[0].fulfill(DriverHistory([TranslatedEvent(`{"type":"turn/stop","uuid":"initial"}`, "initial")], 0));
	drainNextTicks();
	assert(f.task.history.isLoaded);

	auto access = f.resolution.requireAccess();
	access.profile = NativeHistoryProfile(access.agent.driver, "/intermediate-profile");
	f.resolution = TaskHistoryResolution.access(access);
	pipeline.handleRequestHistory(waiting, f.tid);
	assert(f.reads.length == 2 && waiting.sent.length == 0);

	access.profile = NativeHistoryProfile(access.agent.driver, "/replacement-profile");
	f.resolution = TaskHistoryResolution.access(access);
	pipeline.resolveResource(f.tid);
	drainNextTicks();
	assert(f.reads.length == 3 && waiting.sent.length == 0);

	f.reads[2].fulfill(DriverHistory([TranslatedEvent(`{"type":"turn/stop","uuid":"new"}`, "new")], 0));
	drainNextTicks();
	assert(waiting.sent.count!(frame => jsonParse!Frame(frame).type == "task_history_end") == 1);
	string[] uuids;
	foreach (frame; waiting.sent)
	{
		auto event = jsonParse!Frame(frame).event;
		if (event.json.length)
			uuids ~= jsonParse!Row(event.json).uuid;
	}
	assert(uuids == ["new"]);
	f.reads[1].fulfill(DriverHistory.init);
	drainNextTicks();
}

@("codex-queued-resume-keeps-live-turns")
unittest
{
	import cydo.agent.contract : SessionConfig;
	import cydo.agent.drivers.codex : CodexSession, makeUnattachedCodexSessionForTest;
	import cydo.agent.drivers.codex.rpc : Sourced, ThreadMetadata, Turn;
	import cydo.agent.drivers.codex.thread_items : translateThreadHistory;

	auto fixture = new DriverHistoryPipelineFixture;
	enum tid = DriverHistoryPipelineFixture.tid;
	fixture.pipeline.whenHistoryLoaded(tid, () {});
	auto generation = fixture.task.history.generation;
	void delegate(int) confirmedExit;

	CodexSession owner;
	void publishTurn(string id)
	{
		owner.noteLiveTurn(id);
		fixture.pipeline.appendAndBroadcastTaskEvent(tid,
			TranslatedEvent(`{"type":"turn/result","end_reason":"completed"}`, id));
	}

	owner = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
	owner.onLiveTurn = &fixture.task.history.noteLiveNativeTurn;
	publishTurn("turn-1");
	owner = null;
	owner = makeUnattachedCodexSessionForTest(tid, SessionConfig.init, confirmedExit);
	owner.onLiveTurn = &fixture.task.history.noteLiveNativeTurn;
	publishTurn("turn-2");
	assert(fixture.task.history.generation == generation);

	ThreadMetadata thread;
	thread.id = fixture.sessionId;
	Turn first;
	first.id = "turn-1";
	first.status = "completed";
	Turn second;
	second.id = "turn-2";
	second.status = "inProgress";
	auto events = translateThreadHistory(jsonParse!(Sourced!ThreadMetadata)(toJson(thread)),
		[jsonParse!(Sourced!Turn)(toJson(first)), jsonParse!(Sourced!Turn)(toJson(second))], [], "SYSTEM",
		fixture.task.history.liveNativeTurnIds);
	fixture.reads[0].fulfill(DriverHistory(events, 1));
	drainNextTicks();

	assert(fixture.reports.length == 0);
	assert(fixture.task.history.length == 3);
	assert(fixture.task.history.rawAt(1) == "turn-1");
	assert(fixture.task.history.rawAt(2) == "turn-2");
}

unittest
{
	auto fixture = new DriverHistoryPipelineFixture;
	size_t[] called;
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () {
		assert(fixture.task.history.isLoaded);
		assert(fixture.task.history.rawAt(0) == "driver raw");
		called ~= 1;
	});
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () {
		assert(fixture.task.history.isLoaded);
		called ~= 2;
	});
	assert(called.length == 0 && fixture.reads.length == 1);
	fixture.reads[0].fulfill(DriverHistory(
		[TranslatedEvent(`{"type":"turn/stop"}`, "driver raw")], 2));
	assert(called.length == 0, "driver callbacks run on the next event-loop tick");
	drainNextTicks();
	assert(called == [1, 2]);
	assert(fixture.reads.length == 1 && fixture.reports.length == 0);

	fixture.pipeline.whenHistoryLoaded(fixture.tid, () { called ~= 3; });
	assert(called == [1, 2, 3]);
	assert(fixture.reads.length == 1);
}

unittest
{
	auto fixture = new DriverHistoryPipelineFixture;
	enum detail = "driver read failed";
	size_t[] called;
	void observeFailure(size_t waiter)
	{
		assert(fixture.task.history.isLoaded);
		assert(fixture.reports.length == 1);
		auto unavailable = fixture.reports[0];
		assert(unavailable.detail == detail);
		assert(unavailable.sessionId == fixture.sessionId);
		called ~= waiter;
	}
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () => observeFailure(1));
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () => observeFailure(2));
	assert(called.length == 0 && fixture.reports.length == 0 && fixture.reads.length == 1);
	fixture.reads[0].reject(new Exception(detail));
	drainNextTicks();
	assert(called == [1, 2]);
	assert(fixture.reports.length == 1);
}

unittest
{
	auto fixture = new DriverHistoryPipelineFixture;
	size_t[] called;
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () { called ~= 1; });
	assert(fixture.reads.length == 1);
	fixture.task.history.reset(Watermark.driverServed());
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () { called ~= 2; });

	fixture.reads[0].fulfill(DriverHistory(
		[TranslatedEvent(`{"type":"turn/stop"}`, "stale")], 1));
	drainNextTicks();
	assert(fixture.reads.length == 2 && called.length == 0);
	assert(!fixture.task.history.isLoaded);
	fixture.reads[1].fulfill(DriverHistory(
		[TranslatedEvent(`{"type":"turn/stop"}`, "fresh")], 2));
	drainNextTicks();
	assert(called == [1, 2]);
	assert(fixture.task.history.length == 1);
	assert(fixture.task.history.rawAt(0) == "fresh");
	assert(fixture.task.history.historyMode == 2);
}

unittest
{
	import ae.net.asockets : DisconnectType;

	auto fixture = new DriverHistoryPipelineFixture;
	auto ws = new TestClient;
	scope (exit) ws.disconnect("test complete", DisconnectType.requested);
	fixture.pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int) => event;
	fixture.pipeline.host_.historyOperations = (int, Agent) => HistoryOperations.init;
	fixture.pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid);
	fixture.pipeline.host_.subscribe = (Client, int, Nullable!HistoryOperations, ulong generation) {};
	fixture.pipeline.handleRequestHistory(ws, fixture.tid);

	fixture.task.history.reset(Watermark.driverServed());
	drainNextTicks();
	assert(fixture.reads.length == 2 && ws.sent.length == 0);
	fixture.reads[1].fulfill(DriverHistory(
		[TranslatedEvent(`{"type":"turn/stop"}`, "fresh")], 1));
	drainNextTicks();
	assert(ws.sent.length == 4);
	assert(jsonParse!TaskHistoryStartMessage(ws.sent[0]).total == 1);
	assert(jsonParse!TaskHistoryEndMessage(ws.sent[$ - 1]).type == "task_history_end");

	fixture.reads[0].fulfill(DriverHistory(
		[TranslatedEvent(`{"type":"turn/stop"}`, "stale")], 1));
	drainNextTicks();
	assert(ws.sent.length == 4 && fixture.task.history.rawAt(0) == "fresh");
}

// A continuation that resets the store leaves the next one waiting for the
// next load.
unittest
{
	auto fixture = new DriverHistoryPipelineFixture;
	size_t[] called;
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () {
		called ~= 1;
		fixture.task.history.reset(Watermark.driverServed());
	});
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () {
		assert(fixture.task.history.isLoaded);
		assert(fixture.task.history.rawAt(0) == "fresh");
		called ~= 2;
	});
	fixture.reads[0].fulfill(DriverHistory(
		[TranslatedEvent(`{"type":"turn/stop"}`, "first")], 1));
	drainNextTicks();
	assert(called == [1] && fixture.reads.length == 2);
	fixture.reads[1].fulfill(DriverHistory(
		[TranslatedEvent(`{"type":"turn/stop"}`, "fresh")], 1));
	drainNextTicks();
	assert(called == [1, 2] && fixture.reads.length == 2);
}

// A file-backed reset serves queued work inline in request order.
unittest
{
	auto fixture = new DriverHistoryPipelineFixture;
	size_t[] called;
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () { called ~= 1; });
	fixture.task.history.reset(Watermark.atBytes(0));
	fixture.resolution = TaskHistoryResolution.noSession();
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () {
		assert(fixture.task.history.isLoaded);
		called ~= 2;
	});
	assert(called == [1, 2]);

	fixture.task.history.reset(Watermark.atBytes(0));
	fixture.pipeline.ensureHistoryLoaded(fixture.tid);
	assert(fixture.task.history.isLoaded);

	fixture.reads[0].fulfill(DriverHistory(
		[TranslatedEvent(`{"type":"turn/stop"}`, "stale")], 1));
	drainNextTicks();
	assert(called == [1, 2]);
	assert(fixture.reads.length == 1 && fixture.task.history.length == 0);
}

// A reset-scheduled replacement file read throws directly from the next tick.
unittest
{
	import std.exception : assertThrown;
	import std.file : FileException, mkdir, remove, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto fixture = new DriverHistoryPipelineFixture;
	bool called;
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () { called = true; });
	auto agent = new ClaudeCodeAgent();
	auto directory = buildPath(tempDir(), "cydo-replacement-read-" ~ randomUUID().toString());
	mkdir(directory);
	scope (exit) rmdirRecurse(directory);
	auto path = buildPath(directory, "history.jsonl");
	write(path, "{}\n");
	fixture.resolution = TaskHistoryResolution.access(HistoryAccess(agent,
		NativeHistoryProfile(agent.driver, directory), fixture.sessionId, path));
	remove(path);
	mkdir(path);
	fixture.task.history.reset(Watermark.atBytes(1));

	assertThrown!FileException(drainNextTicks());
	assert(!called && !fixture.task.history.isLoaded);
}

// An exception escaping a continuation leaves through the event loop, after
// the other continuations have run.
unittest
{
	import std.exception : collectExceptionMsg;

	auto fixture = new DriverHistoryPipelineFixture;
	size_t[] called;
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () {
		throw new Exception("consumer error");
	});
	fixture.pipeline.whenHistoryLoaded(fixture.tid, () { called ~= 2; });
	fixture.reads[0].fulfill(DriverHistory.init);
	assert(collectExceptionMsg(drainNextTicks()) == "consumer error");
	assert(called == [2]);
}

// A message accepted while history is being read keeps its place among the
// live events, and goes with them when the store is reset.
unittest
{
	auto fixture = new DriverHistoryPipelineFixture;
	fixture.pipeline.appendUnconfirmedUserMessage(fixture.tid,
		[ContentBlock("text", "provisional")], null, null, "nonce");
	assert(fixture.reads.length == 1 && fixture.sent.length == 0);
	assert(fixture.task.pendingSubmissions[] == [PendingSubmission("provisional")]);
	fixture.pipeline.appendAndBroadcastTaskEvent(fixture.tid,
		TranslatedEvent(`{"type":"turn/stop"}`, "agent raw"));
	fixture.reads[0].fulfill(DriverHistory(
		[TranslatedEvent(`{"type":"turn/stop"}`, "driver raw")], 1));
	drainNextTicks();
	assert(fixture.task.history.length == 3);
	assert(fixture.task.history.rawAt(0) == "driver raw");
	assert((cast(string) fixture.task.history[1].toGC()).canFind("provisional"));
	assert(fixture.task.history.rawAt(2) == "agent raw");

	fixture = new DriverHistoryPipelineFixture;
	fixture.pipeline.appendUnconfirmedUserMessage(fixture.tid,
		[ContentBlock("text", "provisional")], null, null, "nonce");
	fixture.task.history.reset(Watermark.driverServed());
	fixture.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();
	assert(fixture.reads.length == 2);
	fixture.reads[1].fulfill(DriverHistory.init);
	drainNextTicks();
	assert(fixture.task.history.length == 0 && fixture.sent.length == 0);
}

// The end of a turn, which an agent reports with the turn/result, goes on the
// turn's last turn/stop: at once in a loaded history, where clients are told,
// and in the events waiting for a load.
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	enum stop = `{"type":"turn/stop"}`;
	TranslatedEvent result(string turnId)
	{
		auto event = TranslatedEvent(`{"type":"turn/result","subtype":"success"}`, null);
		event.turnBoundary = HistoryBoundary("through:" ~ turnId, HistoryBoundaryKind.agent_turn);
		return event;
	}
	string[] boundaries(ref TaskData task)
	{
		string[] found;
		foreach (ref entry; task.history)
		{
			auto row = HistoryEventPipeline.readHistoryEnvelope(entry);
			found ~= jsonParse!HistoryBoundaryEvent(row.event).history_boundary.anchor;
		}
		return found;
	}

	auto fixture = new DriverHistoryPipelineFixture;
	fixture.pipeline.host_.normalizeKnownSystemMessageMeta = (string translated, int) => translated;
	fixture.pipeline.host_.planBroadcast = (int, TranslatedEvent event) {
		HistoryBroadcastPlan plan;
		plan.currentEvent = event;
		return plan;
	};
	auto pipeline = fixture.pipeline;
	enum tid = DriverHistoryPipelineFixture.tid;

	// Before the load: the live events are buffered.
	foreach (event; [TranslatedEvent(stop, null), TranslatedEvent(stop, null), result("t1"),
		// a turn that stopped nowhere has no end to cut at
		result("t2")])
		pipeline.broadcastTask(tid, event);
	assert(fixture.sent.length == 0);
	pipeline.whenHistoryLoaded(tid, () {});
	fixture.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();
	assert(boundaries(fixture.task) == ["", "through:t1", "", ""]);

	// In a loaded history the boundary is published as a patch.
	fixture.sent = null;
	pipeline.broadcastTask(tid, TranslatedEvent(stop, null));
	pipeline.broadcastTask(tid, TranslatedEvent(`{"type":"item/started","item_id":"i"}`, null));
	pipeline.broadcastTask(tid, result("t2"));
	assert(boundaries(fixture.task) == ["", "through:t1", "", "", "through:t2", "", "", ""]);
	assert(fixture.sent.length == 4);
	auto frame = jsonParse!TaskEventSeqEnvelope(fixture.sent[3]);
	assert(frame.tid == tid && frame.seq == 7 && jsonParse!int(frame.base.json) == 4);
	auto patch = jsonParse!EventPatchEvent(frame.event.json);
	assert(patch.type == "cydo/event_patch" && !patch.native_uuid_ambiguous
		&& patch.boundary.get == HistoryBoundary("through:t2", HistoryBoundaryKind.agent_turn));
	pipeline.broadcastTask(tid, result("t2"));
	assert(boundaries(fixture.task) == ["", "through:t1", "", "", "through:t2", "", "", "", ""]);
}


version (unittest)
{
	package(cydo) enum enrichmentTestStart = `{"type":"item/started","item_type":"tool_use","item_id":"x","input":{"type":"turn/result"}}`;
	package(cydo) enum enrichmentTestStop = `{"type":"turn/stop"}`;
	package(cydo) enum enrichmentTestResult = `{"type":"turn/result","subtype":"success"}`;

	package(cydo) const(char)[] historyEvent(const ref Data entry)
	{
		return jsonParse!TaskEventEnvelope(cast(string) entry.toGC()).event.json;
	}

	package(cydo) void finishEnrichmentHistoryRead(DriverHistoryPipelineFixture f, string[] events)
	{
		TranslatedEvent[] nativeEvents;
		foreach (event; events)
			nativeEvents ~= TranslatedEvent(event, null);
		f.reads[$ - 1].fulfill(DriverHistory(nativeEvents, 1));
		drainNextTicks();
		assert(f.task.history.isLoaded);
	}
}

// A tool start is reported after the event is visible in the store or buffer.
unittest
{
	foreach (pending; [false, true])
	{
		auto f = new DriverHistoryPipelineFixture;
		f.pipeline.whenHistoryLoaded(f.tid, () {});
		if (!pending)
			finishEnrichmentHistoryRead(f, []);
		auto generation = f.task.history.generation;
		int starts;
		f.pipeline.host_.liveToolStarted = (int tid, string itemId, ulong reportedGeneration) {
			assert(tid == f.tid && itemId == "x" && reportedGeneration == generation);
			if (pending)
			{
				bool appended;
				f.task.history.amendPending((ref Data entry) {
					appended = historyEvent(entry) == enrichmentTestStart;
					return true;
				});
				assert(appended);
			}
			else
			{
				auto entry = f.task.history[f.task.history.length - 1];
				assert(historyEvent(entry) == enrichmentTestStart);
			}
			starts++;
		};
		f.pipeline.host_.liveTurnEnded = (int tid) { assert(0, "nested input is not a turn end"); };
		f.pipeline.appendAndBroadcastTaskEvent(f.tid,
			TranslatedEvent(`{"type":"item/started","item_type":"text","item_id":"text"}`, null));
		assert(starts == 0);
		f.pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(enrichmentTestStart, null));
		assert(starts == 1);
		if (pending)
			finishEnrichmentHistoryRead(f, [enrichmentTestStart, enrichmentTestResult]);
		assert(starts == 1);
	}
}

unittest
{
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto f = new DriverHistoryPipelineFixture;
	auto scratch = TestDir("hp");
	auto path = buildPath(scratch.path, "cydo-enrichment.jsonl");
	enum line = `{"type":"assistant","uuid":"record","message":{"id":"message","content":[{"type":"tool_use","id":"x","name":"Bash","input":{"type":"session/status"}}]}}` ~ "\n";
	write(path, line);
	scope (exit) remove(path);

	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, "/unused-profile");
	f.resolution = TaskHistoryResolution.access(HistoryAccess(agent, profile, f.sessionId, path));
	f.task.history.reset(Watermark.atBytes(line.length));
	int starts;
	f.pipeline.host_.liveToolStarted = (int tid, string itemId, ulong generation) { starts++; };
	f.pipeline.ensureHistoryLoaded(f.tid);
	assert(f.task.history.isLoaded);
	bool found;
	foreach (ref const(Data) entry; f.task.history)
	{
		auto event = jsonParse!HistoryBoundaryEvent(historyEvent(entry));
		found |= event.type == "item/started" && event.item_type == "tool_use" && event.item_id == "x";
	}
	assert(found && starts == 0);
}

unittest
{
	auto f = new DriverHistoryPipelineFixture;
	int[] ends;
	f.pipeline.host_.liveTurnEnded = (int tid) { ends ~= tid; };
	foreach (event; [
		`{"type":"turn/result","is_sidechain":true}`,
		`{"type":"turn/result","parent_tool_use_id":"parent"}`,
		enrichmentTestStop,
		`{"type":"process/exit"}`,
	])
		f.pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(event, null));
	assert(ends.length == 0);
	f.pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(enrichmentTestResult, null));
	assert(ends == [f.tid]);
}

unittest
{
	enum item = `{"type":"item/started","item_type":"tool_use","item_id":"x","input":{"type":"turn/working"}}`;
	enum result = `{"type":"turn/result","subtype":"success"}`;
	auto events = [
		TranslatedEvent(`{"type":"turn/working"}`, "native turn start"),
		TranslatedEvent(item, "native tool start"),
		TranslatedEvent(`{"type":"session/status","status":"compacting"}`, "native status"),
		TranslatedEvent(result, "native turn result"),
	];
	assert(HistoryEventPipeline.filterTransientStatusEvents(events) == [events[1], events[3]]);
}

version (unittest) private DriverHistoryPipelineFixture loadedReplayFixture()
{
	auto fixture = new DriverHistoryPipelineFixture;
	fixture.task.history.reset(Watermark.none());
	fixture.resolution = TaskHistoryResolution.noSession();
	fixture.pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid);
	fixture.pipeline.host_.subscribe = (Client ws, int tid, Nullable!HistoryOperations, ulong generation) {};
	return fixture;
}

@("A failed driver history read reports one diagnostic per loaded generation")
unittest
{
	auto fixture = new DriverHistoryPipelineFixture;
	auto pipeline = fixture.pipeline;
	enum tid = fixture.tid;
	@JSONPartial static struct Diagnostic { string type, subject, body; }
	pipeline.host_.makeTaskDiagnosticEventJson = (string subject, string body) =>
		toJson(Diagnostic("cydo/task_diagnostic", subject, body));
	pipeline.host_.reportUnavailableHistory = (int taskId, const ref TaskHistoryResolution resolution) {
		assert(resolution.requireUnavailable().kind == UnavailableHistoryKind.driverRead);
		pipeline.appendLoadDiagnostic(taskId, "Failed to load session history",
			resolution.requireUnavailable().detail);
	};

	void rejectRead()
	{
		bool completed;
		pipeline.whenHistoryLoaded(tid, () { completed = true; });
		fixture.reads[$ - 1].reject(new Exception("driver read failed"));
		drainNextTicks();
		assert(completed && fixture.task.history.isLoaded && fixture.task.history.length == 1);
	}

	rejectRead();
	auto diagnostic = historyEvent(fixture.task.history[0]).idup;
	assert(jsonParse!Diagnostic(diagnostic) ==
		Diagnostic("cydo/task_diagnostic", "Failed to load session history", "driver read failed"));
	fixture.task.history.reload(Watermark.driverServed());
	rejectRead();
	assert(historyEvent(fixture.task.history[0]) == diagnostic);
}

@("A runtime task diagnostic survives reloading driver history")
unittest
{
	auto fixture = new DriverHistoryPipelineFixture;
	auto pipeline = fixture.pipeline;
	enum tid = fixture.tid;
	enum diagnostic = `{"type":"cydo/task_diagnostic","subject":"Conversation not saved","body":"save failed"}`;
	pipeline.host_.makeTaskDiagnosticEventJson = (string subject, string body) => diagnostic;
	pipeline.whenHistoryLoaded(tid, () {});
	finishEnrichmentHistoryRead(fixture, []);

	pipeline.appendTaskDiagnostic(tid, "Conversation not saved", "save failed");
	assert(fixture.task.history.length == 1);
	assert(historyEvent(fixture.task.history[0]) == diagnostic);

	fixture.task.history.reload(Watermark.driverServed());
	pipeline.whenHistoryLoaded(tid, () {});
	finishEnrichmentHistoryRead(fixture, []);
	assert(fixture.task.history.length == 1);
	assert(historyEvent(fixture.task.history[0]) == diagnostic);
}

@("A task stderr event survives reloading driver history until the lineage resets")
unittest
{
	auto fixture = new DriverHistoryPipelineFixture;
	auto pipeline = fixture.pipeline;
	enum tid = fixture.tid;
	enum stderr = `{"type":"process/stderr","text":"task operation failed"}`;
	pipeline.whenHistoryLoaded(tid, () {});
	finishEnrichmentHistoryRead(fixture, []);
	pipeline.appendTaskEvent(tid, TranslatedEvent(stderr, null));

	fixture.task.history.reload(Watermark.driverServed());
	pipeline.whenHistoryLoaded(tid, () {});
	finishEnrichmentHistoryRead(fixture, []);
	assert(fixture.task.history.length == 1);
	assert(historyEvent(fixture.task.history[0]) == stderr);

	fixture.task.history.reset(Watermark.driverServed());
	pipeline.whenHistoryLoaded(tid, () {});
	finishEnrichmentHistoryRead(fixture, []);
	assert(fixture.task.history.length == 0);
}

@("A replay template read failure returns an error and reuses loaded driver history on retry")
unittest
{
	assertHistoryTemplateReadRetry(false);
	assertHistoryTemplateReadRetry(true);
}

version (unittest) private void assertHistoryTemplateReadRetry(bool windowed)
{
	import ae.net.asockets : DisconnectType;
	import std.file : mkdirRecurse, rmdir, write;
	import std.json : parseJSON;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import cydo.agent.process : DiagnosticTestLogger;
	import cydo.domain.task_types.definition : promptTemplateSource;
	import cydo.foundation.system.known_messages :
		KnownSystemMessageKind, followUpFromParentSubject, wrapKnownSystemMessage;
	import cydo.workflow.system_message_normalizer : SystemMessageNormalizer, SystemMessageNormalizerHost;

	auto fixture = new DriverHistoryPipelineFixture;
	auto pipeline = fixture.pipeline;
	enum tid = fixture.tid;
	auto scratch = TestDir("history-replay-template");
	enum templateName = "prompts/follow_up_from_parent.md";
	auto templatePath = buildPath(scratch.path, templateName);
	mkdirRecurse(templatePath);

	size_t templateReads;
	auto normalizer = new SystemMessageNormalizer(SystemMessageNormalizerHost(
		systemKeyword: () => "SYSTEM",
		parentTid: (int tid) => 0,
		projectPathForTask: (int) => fixture.task.projectPath,
		loadTemplateText: (string name, string) {
			assert(name == templateName);
			assert(fixture.task.history.isLoaded && fixture.task.history.length == 2,
				"the driver prefix must be installed before replay reads the template");
			++templateReads;
			return promptTemplateSource([scratch.path], name);
		}));
	pipeline.host_.normalizeKnownSystemMessageMeta = &normalizer.normalizeKnownSystemMessageMeta;
	pipeline.host_.replayMetaJson = &normalizer.replayMetaJson;
	pipeline.host_.historyOperations = (int, Agent) => HistoryOperations.init;
	pipeline.host_.taskState = (int tid) => TaskStateMessage(tid: tid);
	pipeline.host_.subscribe = (Client, int, Nullable!HistoryOperations, ulong) {};

	auto ws = new TestClient;
	scope (exit) ws.disconnect("test complete", DisconnectType.requested);
	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto log = new DiagnosticTestLogger(LogLevel.warning);
	stdThreadLocalLog = log;

	enum prefix = `{"type":"process/stderr","text":"earlier output"}`;
	enum body = "Please check the result.";
	auto framed = wrapKnownSystemMessage("SYSTEM", KnownSystemMessageKind.followUpFromParent,
		"Context: " ~ body, followUpFromParentSubject(1));
	auto user = `{"type":"item/started","item_type":"user_message","item_id":"follow-up","content":[{"type":"text","text":`
		~ toJson(framed) ~ "}]}";

	pipeline.handleRequestHistory(ws, tid, windowed ? 1 : 0);
	assert(fixture.reads.length == 1 && templateReads == 0 && ws.sent.length == 0);
	enum tail = `{"type":"item/started","item_type":"user_message","item_id":"tail","content":[{"type":"text","text":"Later message"}]}`;
	auto events = windowed ? [TranslatedEvent(user, null), TranslatedEvent(tail, null)]
		: [TranslatedEvent(prefix, null), TranslatedEvent(user, null)];
	fixture.reads[0].fulfill(DriverHistory(events, 1));
	drainNextTicks();
	assert(templateReads == 1);
	assert(ws.sent.length == 1, "failed framing must send only the request error");
	auto error = jsonParse!ErrorMessage(ws.sent[0]);
	assert(error.type == "error" && error.tid == tid && error.operation == ErrorOperation.request_history);
	assert(error.message.canFind(templatePath), error.message);
	assert(log.messages.canFind(format("History request failed for task %d: %s", tid, error.message)),
		"the request failure callback must log the template read error");

	bool tickRan;
	onNextTick(socketManager, () { tickRan = true; });
	drainNextTicks();
	assert(tickRan && ws.sent.length == 1);

	rmdir(templatePath);
	write(templatePath, "Context: {{ message }}");
	ws.sent = null;
	pipeline.handleRequestHistory(ws, tid, windowed ? 1 : 0);
	drainNextTicks();

	assert(fixture.reads.length == 1 && templateReads == 2);
	assert(ws.sent.length == (windowed ? 4 : 5));
	auto start = jsonParse!TaskHistoryStartMessage(ws.sent[0]);
	assert(start.type == "task_history_start" && start.tid == tid);
	if (windowed)
	{
		assert(start.window_start == 1 && start.total == 1);
		assert(start.outline.length == 1 && start.outline[0].origin == 0);
		assert(start.outline[0].text == body);
		assert(parseJSON(ws.sent[1])["event"] == parseJSON(tail));
	}
	else
	{
		assert(start.window_start == 0 && start.total == 2 && start.outline.length == 0);
		assert(parseJSON(ws.sent[1])["event"] == parseJSON(prefix));
		auto replayed = parseJSON(ws.sent[2])["event"];
		assert(replayed["item_id"].str == "follow-up");
		assert(replayed["meta"][0]["vars"]["message"].str == body);
	}
	assert(jsonParse!TaskHistoryEndMessage(ws.sent[$ - 1]).type == "task_history_end");
}

@("History replay adds the stored sequence to an unconfirmed user envelope")
unittest
{
	import ae.net.asockets : DisconnectType;
	import std.json : parseJSON;

	auto fixture = loadedReplayFixture();
	auto ws = new TestClient;
	scope (exit) ws.disconnect("test complete", DisconnectType.requested);
	fixture.pipeline.appendUnconfirmedUserMessage(fixture.tid,
		[ContentBlock("text", "provisional")], null, null, "nonce");
	auto envelope = fixture.task.history.lastEventContents().idup;

	bool terminal;
	fixture.pipeline.sendHistory(new HistoryEventPipeline.HistoryReply(ws, fixture.pipeline.host_.sendTo), fixture.tid, 0, 0, fixture.task.history.generation, false, terminal);

	assert(ws.sent.length == 4);
	auto indexed = parseJSON(ws.sent[1]);
	assert(indexed["seq"].integer == 0);
	indexed.object.remove("seq");
	assert(indexed == parseJSON(envelope));
}

@("Resume rejects a buffered frame at the history cut")
unittest
{
	import ae.net.asockets : DisconnectType;
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto fixture = loadedReplayFixture();
	auto ws = new TestClient;
	scope (exit) ws.disconnect("test complete", DisconnectType.requested);
	auto reply = new HistoryEventPipeline.HistoryReply(ws, fixture.pipeline.host_.sendTo);
	reply.buffered ~= HistoryEventPipeline.SequencedFrame(2);
	bool terminal;
	auto header = TaskHistoryResumeMessage("task_history_resume", fixture.tid, serverEpoch(),
		fixture.task.history.generation, 1, 2);
	assertThrown!AssertError(fixture.pipeline.sendHistoryBundle(reply, &fixture.task, 2,
		Data(toJson(header).representation), null, terminal, null));

	assert(!terminal && ws.sent.length == 0);
}

// A delta inside unconfirmed user content cannot absorb the next live delta.
unittest
{
	import cydo.protocol : QuestionEvent, QuestionEventRef;

	enum extras = `{"label":"provisional","event":{"type":"item/delta","item_id":"x","content":"nested"}}`;
	enum delta = `{"type":"item/delta","item_id":"x","content":"live"}`;
	auto f = new DriverHistoryPipelineFixture;
	f.pipeline.whenHistoryLoaded(f.tid, () {});
	finishEnrichmentHistoryRead(f, []);

	auto block = ContentBlock("text", "provisional");
	block.extras = JSONFragment(extras);
	auto source = QuestionEventRef(7, QuestionEvent.question_sent);
	f.pipeline.appendUnconfirmedUserMessage(f.tid, [block], null,
		[CydoMeta("Receipt label", source_event: Nullable!QuestionEventRef(source))], "nonce");
	auto unconfirmed = cast(string) f.task.history[0].toGC();
	f.pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(delta, null));

	assert(f.task.history.length == 2);
	auto first = cast(string) f.task.history[0].toGC();
	assert(first == unconfirmed);
	auto user = jsonParse!UnconfirmedUserEventEnvelope(first);
	assert(user.tid == f.tid && user.correlation_id == "nonce");
	auto message = jsonParse!ItemStartedEvent(user.unconfirmedUserEvent.json);
	assert(message.meta.length == 1 && message.meta[0].label == "Receipt label"
		&& message.meta[0].source_event.get == source);
	assert(message.item_type == "user_message" && message.pending);
	assert(message.content.length == 1 && message.content[0].text == block.text);
	assert(message.content[0].extras.json == extras);
	auto live = jsonParse!TaskEventEnvelope(cast(string) f.task.history[1].toGC());
	assert(live.tid == f.tid && live.event.json == delta);

	f.pipeline.rebuildVisibleTurnAnchors(f.tid);
	assert(f.task.visibleTurnAnchors.length == 0);
}

// Nested event metadata in pending user records does not affect turn boundaries.
unittest
{
	foreach (loaded; [false, true])
	{
		auto f = new DriverHistoryPipelineFixture;
		if (loaded)
		{
			f.pipeline.whenHistoryLoaded(f.tid, () {});
			finishEnrichmentHistoryRead(f, []);
		}
		f.pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(`{"type":"turn/stop"}`, null));
		auto block = ContentBlock("text", "queued");
		block.extras = JSONFragment(`{"label":"provisional","event":{"type":"item/delta","item_id":"x","content":"nested"}}`);
		foreach (nonce; ["u1", "u2"])
			f.pipeline.appendUnconfirmedUserMessage(f.tid, [block], null, null, nonce);

		auto result = TranslatedEvent(`{"type":"turn/result","subtype":"success"}`, null);
		result.turnBoundary = HistoryBoundary("through:turn", HistoryBoundaryKind.agent_turn);
		f.pipeline.appendAndBroadcastTaskEvent(f.tid, result);

		if (!loaded)
		{
			f.pipeline.whenHistoryLoaded(f.tid, () {});
			finishEnrichmentHistoryRead(f, []);
		}
		assert(f.task.history.length == (loaded ? 5 : 4));
		if (loaded)
		{
			assert(f.task.history.baseAt(4).primary == 0);
			auto patch = jsonParse!EventPatchEvent(historyEvent(f.task.history[4]));
			assert(patch.type == "cydo/event_patch" && patch.boundary.get == result.turnBoundary);
		}
		auto stop = jsonParse!HistoryBoundaryEvent(historyEvent(f.task.history[0]));
		assert(stop.history_boundary == result.turnBoundary);
		foreach (i, nonce; ["u1", "u2"])
		{
			auto queued = jsonParse!UnconfirmedUserEventEnvelope(cast(string) f.task.history[i + 1].toGC());
			assert(queued.correlation_id == nonce);
		}
	}
}

@("Claude history consumes both legacy queued sends before emitting their canonical user item")
unittest
{
	import std.algorithm : sort;
	import std.file : getSize, mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.array : array;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.claude_queue : claudeTwoSendMergeFixture;
	import cydo.foundation.text.jsonl : jsonlRows;
	import cydo.protocol : Base;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum tid = 1;
	enum sessionId = "0ff13be1-89bf-4350-91df-7b3539acf68b";
	enum canonicalUuid = "00000000-0000-4000-8000-000000000002";
	auto scratch = TestDir("hp");
	auto dir = buildPath(scratch.path, "cydo-history-merge");
	mkdir(dir);
	scope(exit) rmdirRecurse(dir);

	auto jsonlPath = buildPath(dir, sessionId ~ ".jsonl");
	auto mergeRow = claudeTwoSendMergeFixture.jsonlRows.array[$ - 1];
	write(jsonlPath, claudeTwoSendMergeFixture ~ mergeRow ~ "\n");
	auto task = TaskData(tid, "local", dir);
	task.agentName = "claude";
	task.agentSessionId = sessionId;
	task.history.reset(Watermark.atBytes(getSize(jsonlPath)));

	auto agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, dir);
	HistoryEventPipelineHost host;
	host.getTask = (int t) => t == tid ? &task : null;
	host.resolveTaskHistory = (int t) => TaskHistoryResolution.access(
		HistoryAccess(agent, profile, sessionId, jsonlPath));
	host.injectAgentNameIntoSessionInit = (string translated, string) => translated;
	host.normalizeKnownSystemMessageMeta = (string translated, int) => translated;
	host.broadcastHistoryOperations = (int) {};
	host.makeTaskDiagnosticEventJson = (string subject, string body) {
		assert(0, subject ~ ": " ~ body);
	};

	auto pipeline = new HistoryEventPipeline(host);
	pipeline.ensureHistoryLoaded(tid);
	assert(task.history.isLoaded);

	@JSONPartial static struct EventProbe
	{
		string type;
		@JSONOptional string item_type;
	}
	string[] sequence;
	ItemStartedEvent[] users;
	UserMessageConsumedEvent[] confirmations;
	size_t[string] queueIndices;
	foreach (i, ref const(Data) event; task.history)
	{
		auto json = parseRawTaskEnvelope(cast(string) event.toGC()).event;
		auto probe = jsonParse!EventProbe(json);
		if (probe.type == "item/started" && probe.item_type == "user_message")
		{
			auto user = jsonParse!ItemStartedEvent(json);
			if (extractContentText(user.content) == "[Request interrupted by user for tool use]")
				continue;
			users ~= user;
			if (user.pending) queueIndices[user.uuid] = i;
			sequence ~= "user";
		}
		else if (probe.type == "user_message/consumed")
		{
			auto consumed = jsonParse!UserMessageConsumedEvent(json);
			assert(task.history.baseAt(i) == Base(cast(int) queueIndices[consumed.uuid]));
			confirmations ~= consumed;
			sequence ~= "consumed";
		}

	}

	assert(sequence == ["user", "user", "consumed", "consumed", "user"]);
	assert(users[0].uuid == "enqueue-1" && users[0].pending);
	assert(users[1].uuid == "enqueue-2" && users[1].pending);
	assert(users[2].uuid == canonicalUuid && !users[2].pending);
	assert(extractContentText(users[0].content) == "reply with text 1");
	assert(extractContentText(users[1].content) == "reply with text 2");
	assert(extractContentText(users[2].content) == "reply with text 1\nreply with text 2");

	foreach (confirmation; confirmations)
	{
		assert(confirmation.consumed_as == "turn_start");
		assert(confirmation.native_uuid == canonicalUuid);
	}
	string[] targets = [confirmations[0].uuid, confirmations[1].uuid];
	assert(sort(targets).release == ["enqueue-1", "enqueue-2"]);

	// The replay confirmations retire synthetic enqueue rows before the canonical echo.
	foreach (target; targets)
	{
		auto consumed = UserMessageConsumedEvent(uuid: target, consumed_as: "removed");
		auto envelope = TaskEventEnvelope(tid, 0, JSONFragment(toJson(consumed)));
		auto seq = task.history.appendLive(Data(toJson(envelope).representation), null);
		assert(task.history.baseAt(seq) == Base(Base.missing));
	}
}

@("an inconsistent Claude steering edit reports a history diagnostic on its task")
unittest
{
	import std.file : getSize, mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum tid = 1;
	enum sessionId = "steering-edit";
	auto scratch = TestDir("hp");
	auto dir = buildPath(scratch.path, "cydo-history-steering-edit");
	mkdir(dir);
	scope(exit) rmdirRecurse(dir);

	auto path = buildPath(dir, sessionId ~ ".jsonl");
	write(path, q"JSONL
{"type":"queue-operation","operation":"enqueue","version":"2.1.330","content":"edited steering from UI"}
{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"reply with text 1","commandUuid":"00000000-0000-4000-8000-000000000001"}
JSONL");
	auto task = TaskData(tid, "local", dir);
	task.agentName = "claude";
	task.agentSessionId = sessionId;
	task.history.reset(Watermark.atBytes(getSize(path)));

	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, dir);
	string[] published;
	HistoryEventPipelineHost host;
	host.getTask = (int t) => t == tid ? &task : null;
	host.resolveTaskHistory = (int t) => TaskHistoryResolution.access(
		HistoryAccess(agent, profile, sessionId, path));
	@JSONPartial static struct Diagnostic { string type, subject, body; }
	host.makeTaskDiagnosticEventJson = (string subject, string body) =>
		toJson(Diagnostic("cydo/task_diagnostic", subject, body));

	host.sendToSubscribed = (int t, Data data, Nullable!ulong generation, scope void delegate() onEnqueued) {
		assert(t == tid);
		published ~= cast(string) data.toGC();
	};

	auto pipeline = new HistoryEventPipeline(host);
	bool loaded;
	pipeline.whenHistoryLoaded(tid, () { loaded = true; });
	assert(loaded && task.history.isLoaded && task.history.length == 1);
	auto envelope = jsonParse!TaskEventEnvelope(cast(string) task.history[0].toGC());
	assert(published.length == 1);
	auto live = jsonParse!TaskEventSeqEnvelope(published[0]);
	assert(live.seq == 0 && live.ts == envelope.ts && live.event.json == envelope.event.json);
	auto diagnostic = jsonParse!Diagnostic(envelope.event.json);
	assert(envelope.tid == tid && diagnostic.type == "cydo/task_diagnostic");
	assert(diagnostic.subject == "Failed to load session history");
	assert(diagnostic.body == "Claude history " ~ path
		~ ": no complete Claude queue attribution [line 2, field content]");
}

@("Claude sibling branches without a rewind marker report a task history diagnostic")
unittest
{
	import std.file : getSize, mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_tracker : ClaudeLaunchBaseline, JsonlTracker;
	import cydo.agent.contract : LiveHistoryContext, LiveHistoryWatchResolution, LiveHistoryWatchTarget;

	enum tid = 1;
	enum sessionId = "markerless-sibling-branches";
	auto scratch = TestDir("hp");
	auto dir = scratch.path;

	auto path = buildPath(dir, sessionId ~ ".jsonl");
	write(path, q"JSONL
{"type":"system","subtype":"turn_duration","uuid":"T","durationMs":8}
{"type":"user","uuid":"P1","parentUuid":"T","origin":{"kind":"human"},"message":{"role":"user","content":"first prompt"}}
{"type":"assistant","uuid":"A1","parentUuid":"P1","message":{"id":"M","role":"assistant","content":[{"type":"tool_use","id":"U","name":"Read","input":{"file_path":"/tmp/example"}}]}}
{"type":"user","uuid":"R1","parentUuid":"A1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"U","content":"ok"}]}}
{"type":"user","uuid":"P2","parentUuid":"T","origin":{"kind":"human"},"message":{"role":"user","content":"sibling prompt"}}
{"type":"last-prompt","leafUuid":"00000000-0000-0000-0000-000000000000","explicit":true}
{"type":"file-history-snapshot","messageId":"P2"}
{"type":"assistant","uuid":"A2","parentUuid":"P2","message":{"id":"M","role":"assistant","content":[{"type":"tool_use","id":"U","name":"Read","input":{"file_path":"/tmp/example"}}]}}
{"type":"user","uuid":"R2","parentUuid":"A2","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"U","content":"ok"}]}}
JSONL");
	auto task = TaskData(tid, "local", dir);
	task.agentName = "claude";
	task.agentSessionId = sessionId;
	task.history.reset(Watermark.atBytes(getSize(path)));

	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, dir);
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	auto live = LiveHistoryContext(agent, profile, sessionId, true);
	tracker.resolveLiveHistoryWatch = (int) =>
		LiveHistoryWatchResolution.target(LiveHistoryWatchTarget(live, path));
	HistoryEventPipelineHost host;
	host.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	host.latchClaudeHistoryRejection = &tracker.latchClaudeHistoryRejection;
	host.getTask = (int t) => t == tid ? &task : null;
	host.resolveTaskHistory = (int t) => TaskHistoryResolution.access(
		HistoryAccess(agent, profile, sessionId, path));
	host.injectAgentNameIntoSessionInit = (string translated, string) => translated;
	@JSONPartial static struct Diagnostic { string type, subject, body; }
	host.makeTaskDiagnosticEventJson = (string subject, string body) =>
		toJson(Diagnostic("cydo/task_diagnostic", subject, body));

	auto pipeline = new HistoryEventPipeline(host);
	tracker.onHistoryError = (int t, string body) {
		pipeline.appendTaskDiagnostic(t, "Failed to load session history", body);
	};
	bool loaded;
	pipeline.whenHistoryLoaded(tid, () { loaded = true; });
	assert(loaded && task.history.isLoaded && task.history.length == 1);
	auto envelope = jsonParse!TaskEventEnvelope(cast(string) task.history[0].toGC());
	auto diagnostic = jsonParse!Diagnostic(envelope.event.json);
	assert(envelope.tid == tid && diagnostic.type == "cydo/task_diagnostic");
	assert(diagnostic.subject == "Failed to load session history");
	assert(diagnostic.body == "Claude API message records must be contiguous among boundaries [line 8, field message.id]");

	size_t admissions, contexts, boundaries;
	tracker.admitClaudeQueueRow = (int t, string row, int line, bool identityOnly, string uuid) {
		admissions++;
		return true;
	};
	tracker.onClaudeTranscriptRow = (int t, string row, TranslatedEvent[] events) {
		contexts += events.length;
	};
	tracker.onBoundaryResolved = (int t, size_t seq, HistoryBoundary boundary, ulong generation) {
		boundaries++;
	};
	enum prompt = `{"type":"user","uuid":"new","message":{"content":"next prompt"}}`;
	enum contextRow = `{"type":"attachment","uuid":"hook","parentUuid":"new","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum reply = `{"type":"assistant","uuid":"reply","parentUuid":"new","apiBlockIndex":0,"message":{"id":"Next","content":[{"type":"text","text":"reply"}]}}`;
	enum stop = `{"type":"turn/stop","uuid":"Next","api_block_count":1}`;
	void mirrorTurn()
	{
		tracker.startClaudeFeed(tid, ClaudeLaunchBaseline.read(path));
		tracker.noteLiveBoundaryCandidate(tid, 1, stop);
		tracker.ingestMirrorRows(tid, [prompt, contextRow, reply]);
	}
	mirrorTurn();
	tracker.rejectClaudeHistory(tid, "a second failure");
	assert(admissions == 0 && contexts == 0 && boundaries == 0 && task.history.length == 1);

	tracker.invalidateLineage(tid);
	task.history.reset(Watermark.none());
	write(path, "");
	mirrorTurn();
	assert(admissions == 3 && contexts == 1 && boundaries == 1);
	assert(task.history.length == 0);
}

@("Claude rejects a repeated message ID that straddles the replay watermark")
unittest
{
	import std.file : remove, write;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_tracker : ClaudeLaunchBaseline, JsonlTracker;
	import cydo.agent.contract : LiveHistoryContext, LiveHistoryWatchResolution, LiveHistoryWatchTarget;

	enum tid = 1;
	enum sessionId = "straddles-watermark";
	auto scratch = TestDir("hp");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum first = `{"type":"user","uuid":"P1","message":{"content":"first prompt"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"A1","parentUuid":"P1","message":{"id":"M","content":[{"type":"text","text":"first"}]}}` ~ "\n";
	enum sibling = `{"type":"user","uuid":"P2","message":{"content":"sibling prompt"}}`;
	enum repeated = `{"type":"assistant","uuid":"A2","parentUuid":"P2","message":{"id":"M","content":[{"type":"text","text":"second"}]}}`;
	enum next = `{"type":"user","uuid":"P3","message":{"content":"next prompt"}}`;

	enum Delivery { mirror, disk, reattach, exitAttach }
	scope(exit) remove(path);
	foreach (delivery; [Delivery.mirror, Delivery.disk, Delivery.reattach, Delivery.exitAttach])
	{
		write(path, first);
		auto task = TaskData(tid, "local", "/tmp");
		task.agentName = "claude";
		task.agentSessionId = sessionId;
		task.history.reset(Watermark.atBytes(first.length));
		auto agent = new ClaudeCodeAgent;
		auto profile = NativeHistoryProfile(agent.driver, "/tmp");
		auto access = HistoryAccess(agent, profile, sessionId, path);
		auto live = LiveHistoryContext(agent, profile, sessionId, true);
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		tracker.resolveLiveHistoryWatch = (int) =>
			LiveHistoryWatchResolution.target(LiveHistoryWatchTarget(live, path));
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(access);
		@JSONPartial static struct Diagnostic { string type, subject, body; }
		auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: tracker.getTask,
			resolveTaskHistory: tracker.resolveTaskHistory,
			injectAgentNameIntoSessionInit: (string translated, string) => translated,
			latchClaudeHistoryRejection: &tracker.latchClaudeHistoryRejection,
			broadcastHistoryOperations: (int) {},
			sendToSubscribed: (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {},
			makeTaskDiagnosticEventJson: (string subject, string body) =>
				toJson(Diagnostic("cydo/task_diagnostic", subject, body)),
		));
		tracker.onHistoryError = (int t, string body) {
			pipeline.appendTaskDiagnostic(t, "Failed to load session history", body);
		};
		pipeline.whenHistoryLoaded(tid, () {});
		assert(task.history.isLoaded && task.history.length > 0);
		auto replayed = task.history.length;
		if (delivery != Delivery.exitAttach)
			tracker.startClaudeFeed(tid, ClaudeLaunchBaseline.read(path));
		write(path, first ~ sibling ~ "\n" ~ repeated ~ "\n");
		final switch (delivery)
		{
			case Delivery.mirror:
				tracker.ingestMirrorRows(tid, [sibling, repeated]);
				break;
			case Delivery.reattach:
				tracker.invalidateLineage(tid);
				goto case Delivery.disk;
			case Delivery.exitAttach:
			case Delivery.disk:
				tracker.finalReconcileJsonlIfPresent(tid);
				break;
		}
		assert(task.history.length == replayed + 1);
		auto envelope = jsonParse!TaskEventEnvelope(cast(string) task.history[replayed].toGC());
		auto diagnostic = jsonParse!Diagnostic(envelope.event.json);
		assert(envelope.tid == tid && diagnostic.subject == "Failed to load session history");
		assert(diagnostic.body == (delivery == Delivery.mirror
			? "Claude API message records must be contiguous among boundaries [field message.id]"
			: "Claude API message records must be contiguous among boundaries [line 4, field message.id]"),
			diagnostic.body);

		tracker.admitClaudeQueueRow = (int taskId, string row, int line, bool identityOnly, string uuid) {
			assert(false, "rejected generation admitted a transcript row");
		};
		tracker.onClaudeTranscriptRow = (int, string, TranslatedEvent[]) {
			assert(false, "rejected generation published a transcript row");
		};
		tracker.onBoundaryResolved = (int, size_t, HistoryBoundary, ulong) {
			assert(false, "rejected generation resolved a boundary");
		};
		write(path, first ~ sibling ~ "\n" ~ repeated ~ "\n" ~ next ~ "\n");
		tracker.ingestMirrorRows(tid, [next]);
		tracker.finalReconcileJsonlIfPresent(tid);
		tracker.startJsonlWatch(tid);
		assert(task.history.length == replayed + 1);
	}
}

// A meta delivery settles the enqueue and retains its own presentation.
unittest
{
	import std.file : getSize, mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum tid = 1;
	enum sessionId = "meta-delivery";
	auto scratch = TestDir("hp");
	auto dir = buildPath(scratch.path, "cydo-history-meta-delivery");
	mkdir(dir);
	scope(exit) rmdirRecurse(dir);

	auto path = buildPath(dir, sessionId ~ ".jsonl");
	write(path, q"JSONL
{"type":"queue-operation","operation":"enqueue","version":"2.1.330","content":"W"}
{"type":"queue-operation","operation":"dequeue"}
{"type":"user","uuid":"10000000-0000-4000-8000-000000000011","isMeta":true,"message":{"role":"user","content":"W"}}
JSONL");
	auto task = TaskData(tid, "local", dir);
	task.agentName = "claude";
	task.agentSessionId = sessionId;
	task.history.reset(Watermark.atBytes(getSize(path)));

	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, dir);
	HistoryEventPipelineHost host;
	host.getTask = (int t) => t == tid ? &task : null;
	host.resolveTaskHistory = (int t) => TaskHistoryResolution.access(
		HistoryAccess(agent, profile, sessionId, path));
	host.injectAgentNameIntoSessionInit = (string translated, string) => translated;
	host.normalizeKnownSystemMessageMeta = (string translated, int) => translated;
	host.broadcastHistoryOperations = (int) {};
	host.makeTaskDiagnosticEventJson = (string subject, string body) {
		assert(0, subject ~ ": " ~ body);
	};

	auto pipeline = new HistoryEventPipeline(host);
	pipeline.ensureHistoryLoaded(tid);
	assert(task.history.isLoaded);

	@JSONPartial static struct EventProbe
	{
		string type;
		@JSONOptional string item_type;
	}
	string[] sequence;
	size_t confirmationIndex;
	foreach (i, ref const(Data) event; task.history)
	{
		auto json = parseRawTaskEnvelope(cast(string) event.toGC()).event;
		auto probe = jsonParse!EventProbe(json);
		if (probe.type == "item/started" && probe.item_type == "user_message")
		{
			auto user = jsonParse!ItemStartedEvent(json);
			assert(extractContentText(user.content) == "W");
			assert(user.history_boundary.kind != HistoryBoundaryKind.provisional_user);
			if (user.pending)
			{
				assert(user.uuid == "enqueue-1" && !user.is_meta);
				assert(user.history_boundary.anchor.length == 0);
				sequence ~= "provisional";
			}
			else
			{
				assert(user.uuid == "10000000-0000-4000-8000-000000000011" && user.is_meta);
				assert(task.history.sourceLineAt(i) == 3);
				assert(i == confirmationIndex + 1, "the confirmation must immediately precede the meta row");
				sequence ~= "meta delivery";
			}
		}
		else if (probe.type == "user_message/consumed")
		{
			auto confirmation = jsonParse!UserMessageConsumedEvent(json);
			assert(confirmation.uuid == "enqueue-1" && confirmation.native_uuid == "10000000-0000-4000-8000-000000000011");
			assert(confirmation.consumed_as == "turn_start");
			confirmationIndex = i;
			sequence ~= "turn start";
		}
	}
	assert(sequence == ["provisional", "turn start", "meta delivery"]);
}

@("Claude history confirms the native UUID of the queued delivery")
unittest
{
	import std.algorithm : canFind, startsWith;
	import std.array : join;
	import std.file : getSize, mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.claude_queue :
		claudeQueueContextCases, claudeQueueContextHistory, claudeWrappedPeerHistory;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum tid = 1;
	enum sessionId = "queued-delivery";
	auto scratch = TestDir("hp");
	auto dir = buildPath(scratch.path, "cydo-history-queued-delivery");
	mkdir(dir);
	scope(exit) rmdirRecurse(dir);

	auto path = buildPath(dir, sessionId ~ ".jsonl");
	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, dir);

	void check(string label, const(string)[] rows, string nativeUuid, string expectedDiagnostic = null,
		string consumedAs = "turn_start", int observedLine = 0, string[] expectedTypes = null,
		string expectedUserText = null)
	{
		write(path, rows.join("\n") ~ "\n");
		auto task = TaskData(tid, "local", dir);
		task.agentName = "claude";
		task.agentSessionId = sessionId;
		task.history.reset(Watermark.atBytes(getSize(path)));

		@JSONPartial static struct Diagnostic { string type, subject, body; }
		size_t published;
		HistoryEventPipelineHost host;
		host.getTask = (int t) => t == tid ? &task : null;
		host.resolveTaskHistory = (int t) => TaskHistoryResolution.access(
			HistoryAccess(agent, profile, sessionId, path));
		host.injectAgentNameIntoSessionInit = (string translated, string) => translated;
		host.normalizeKnownSystemMessageMeta = (string translated, int) => translated;
		host.broadcastHistoryOperations = (int) {};
		host.makeTaskDiagnosticEventJson = (string subject, string body) =>
			toJson(Diagnostic("cydo/task_diagnostic", subject, body));

		host.sendToSubscribed = (int t, Data data, Nullable!ulong generation, scope void delegate() onEnqueued) {
			assert(t == tid);
			published++;
		};

		auto pipeline = new HistoryEventPipeline(host);
		pipeline.ensureHistoryLoaded(tid);
		assert(task.history.isLoaded, label);

		@JSONPartial static struct EventProbe { string type; }
		UserMessageConsumedEvent[] confirmations;
		size_t diagnostics;
		string[] observedTypes;
		string observedUserText;
		foreach (i, ref const(Data) event; task.history)
		{
			auto envelope = jsonParse!TaskEventEnvelope(cast(string) event.toGC());
			auto json = envelope.event.json;
			auto probe = jsonParse!EventProbe(json);
			if (observedLine && task.history.sourceLineAt(i) == observedLine)
			{
				observedTypes ~= probe.type;
				if (expectedUserText && probe.type == "item/started")
					observedUserText = extractContentText(jsonParse!ItemStartedEvent(json).content);
			}
			if (probe.type == "user_message/consumed")
				confirmations ~= jsonParse!UserMessageConsumedEvent(json);
			else if (probe.type == "cydo/task_diagnostic")
			{
				auto diagnostic = jsonParse!Diagnostic(json);
				assert(envelope.tid == tid && diagnostic.subject == "Failed to load session history", label);
				assert(expectedDiagnostic.length && (expectedDiagnostic.startsWith("Claude history ")
					? diagnostic.body == expectedDiagnostic : diagnostic.body.canFind(expectedDiagnostic)),
					label ~ ": " ~ diagnostic.body);
				diagnostics++;
			}
		}

		assert(diagnostics == (expectedDiagnostic.length ? 1 : 0), label);
		assert(published == diagnostics, label);
		assert(confirmations.length == (consumedAs.length ? 1 : 0), label);
		if (consumedAs.length)
		{
			assert(confirmations[0].uuid == "enqueue-1" && confirmations[0].native_uuid == nativeUuid, label);
			assert(confirmations[0].consumed_as == consumedAs, label);
		}
		assert(observedTypes == expectedTypes, label ~ ": observed " ~ observedTypes.join(", "));
		assert(observedUserText == expectedUserText, label);
	}

	// Trimmed from the Claude 2.1.330 330-steer-2-False-human capture, line 28.
	enum capturedEnqueue = `{"type":"queue-operation","operation":"enqueue","content":"reply with text 1"}`;
	enum capturedCommandUuid = "00000000-0000-4000-8000-000000000001";
	enum capturedRemove = `{"type":"queue-operation","operation":"remove","timestamp":"2026-11-25T14:22:49.245Z",`
		~ `"content":"reply with text 1","reason":"absorbed_mid_turn","commandUuid":"` ~ capturedCommandUuid
		~ `","deliveryId":"042615af-f47a-4ee2-82fc-c9950b5e0fd7"}`;
	check("byte-identical absorbed remove repeat confirms steering once",
		[capturedEnqueue, capturedRemove, capturedRemove], capturedCommandUuid, null, "steering");
	check("byte-distinct absorbed remove reuses command UUID",
		[capturedEnqueue, capturedRemove, "{ " ~ capturedRemove[1 .. $]], null, "[line 3, field content]", null);

	foreach (testCase; claudeQueueContextCases)
		check(testCase.label, claudeQueueContextHistory(testCase.text, testCase.context, testCase.meta), null);
	@JSONPartial static struct PeerRow { string uuid; }
	check("wrapped peer delivery", claudeWrappedPeerHistory,
		jsonParse!PeerRow(claudeWrappedPeerHistory[$ - 1]).uuid);
	foreach (fields, diagnostic; [
		`"timestamp":42`: "Claude queue timestamp must be a string [line 3, field timestamp]",
		`"timestamp":"invalid"`: "Failed to translate Claude queue echo:",
		`"apiBlockIndex":0`: "Claude queue echo cannot carry an assistant block index",
		`"isReplay":null`: "Invalid Claude queue echo candidate: expected a boolean [line 3, field isReplay]",
	])
		check("invalid echo field " ~ fields, [
			claudeWrappedPeerHistory[0],
			claudeWrappedPeerHistory[1],
			`{"type":"user","uuid":"invalid",` ~ fields
				~ `,"message":{"role":"user","content":"queued"}}`,
		], null, diagnostic, null);

	enum enqueue = claudeWrappedPeerHistory[0];
	enum dequeue = claudeWrappedPeerHistory[1];
	// Captured Claude 2.1.330 journal: the next prompt's enqueue and dequeue
	// precede the three buffered set_model records and the real prompt echo.
	check("live model command leaves the next dequeue for the real prompt", [
		`{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-30T17:36:35.306Z","content":"Live switched turn B"}`,
		`{"type":"queue-operation","operation":"dequeue","timestamp":"2026-11-30T17:36:35.307Z"}`,
		`{"parentUuid":"6788821c-cac1-43c9-a3dc-106ca275ae06","type":"user","message":{"role":"user","content":"<local-command-caveat>The command below was run directly in Claude Code, not sent to you as a request, and its output goes straight to the user. It's recorded here as context for later messages.</local-command-caveat>"},"isMeta":true,"uuid":"f77b693e-c375-4cae-a1c9-ab2b42fcd73f","timestamp":"2026-11-30T17:36:34.900Z"}`,
		`{"parentUuid":"f77b693e-c375-4cae-a1c9-ab2b42fcd73f","type":"user","message":{"role":"user","content":"<command-name>/model</command-name>\n            <command-message>model</command-message>\n            <command-args>claude-opus-4-8</command-args>"},"uuid":"35f8433e-972f-4754-9488-e934ff1dff8a","timestamp":"2026-11-30T17:36:34.900Z"}`,
		`{"parentUuid":"35f8433e-972f-4754-9488-e934ff1dff8a","type":"user","message":{"role":"user","content":"<local-command-stdout>Set model to ` ~ "`" ~ `claude-opus-4-8` ~ "`" ~ `</local-command-stdout>"},"uuid":"22a0524b-68ff-4548-92c7-6050aa3a8b3f","timestamp":"2026-11-30T17:36:34.900Z"}`,
		`{"parentUuid":"22a0524b-68ff-4548-92c7-6050aa3a8b3f","type":"user","message":{"role":"user","content":"Live switched turn B"},"uuid":"1a8d4054-f660-4971-8caa-2241fbd1f530","timestamp":"2026-11-30T17:36:35.321Z"}`,
	], "1a8d4054-f660-4971-8caa-2241fbd1f530", null,
		"turn_start", 5, ["agent/command_output"]);
	enum echo = `{"type":"user","uuid":"echo","message":{"role":"user","content":"queued"}}`;
	enum unrecognized = ["agent/unrecognized"];
	foreach (malformed, kind; [
		`{"type":"assistant","uuid":"bad","isSidechain":"true"}`:
			"expected boolean, got string [line 3, field isSidechain]",
		`{"type":"queue-operation","uuid":"bad","operation":"dequeue","content":12}`:
			"expected string, got number. Claude queue content must be a string [line 3, field content]",
		`{"type":"queue-operation","uuid":"bad","operation":"enqueue","content":12}`:
			"expected string, got number. Claude queue content must be a string [line 3, field content]",
		`{"type":"user","uuid":"bad","mergedSendUuids":[12],"message":{"content":"queued"}}`:
			"expected string, got number. Claude queue mergedSendUuids[0] must be a string [line 3, field mergedSendUuids[0]]",
	])
		check("malformed history with an open dequeue", [enqueue, dequeue, malformed, echo],
			null, "Claude history " ~ path ~ " (uuid bad): " ~ kind, null);
	check("pop with no matching entry", [enqueue,
		`{"type":"queue-operation","operation":"popAll","content":"different"}`],
		null, "no complete Claude queue attribution", null);
	enum malformedVersion = `{"type":"queue-operation","operation":"enqueue","content":"queued","version":[]}`;
	check("malformed version fails at its own row", [malformedVersion, dequeue, echo],
		null, "Claude queue version must be a string [line 1, field version]", null);
	check("echo validates version", [enqueue, dequeue,
		`{"type":"user","uuid":"echo","version":42,"message":{"content":"queued"}}`],
		null, "Claude queue version must be a string [line 3, field version]", null);
	foreach (op; ["enqueue", "dequeue", "remove", "popAll", "popOne"])
		foreach (field; ["commandUuid", "reason", "content"])
			check(op ~ " validates " ~ field, [enqueue,
				`{"type":"queue-operation","operation":` ~ toJson(op) ~ "," ~ toJson(field) ~ ":{}}"],
				null, "Claude queue " ~ field ~ " must be a string [line 2, field " ~ field ~ "]", null);
	foreach (fields, field; [
		`"turnCompanion":[]`: "turnCompanion",
		`"turnCompanion":true,"origin":[]`: "origin",
		`"uuid":{}`: "uuid",
		`"mergedSendUuids":[null]`: "mergedSendUuids",
		`"mergedSendUuids":["not-a-uuid"]`: "mergedSendUuids",
	])
		check("inspected echo validates " ~ field, [enqueue, dequeue,
			`{"type":"user","isMeta":true,` ~ fields ~ `,"message":{"content":"different"}}`, echo],
			null, "[line 3, field " ~ field ~ (field == "mergedSendUuids" ? "[0]]" : "]"), null);
	check("numeric enqueue timestamp", [
		`{"type":"queue-operation","operation":"enqueue","content":"queued","timestamp":42}`,
		dequeue, echo], null, null, "turn_start", 1, ["agent/unrecognized", "item/started"], "queued");
	check("object pop timestamp", [enqueue,
		`{"type":"queue-operation","operation":"popAll","content":"queued","timestamp":{}}`],
		null, null, "cancelled", 2, unrecognized);
	check("numeric caveat timestamp during dequeue", [enqueue, dequeue,
		`{"type":"user","isMeta":true,"timestamp":42,"message":{"content":"<local-command-caveat>local output</local-command-caveat>"}}`,
		echo], null, "Claude queue timestamp must be a string [line 3, field timestamp]", null);
	enum hugeUnknown = `{"type":"user","unknown":100000000000000000000000000000000000000000,"uuid":"echo","message":{"content":"queued"}}`;
	check("an uninspected integer never reaches a numeric decoder", [enqueue, dequeue, hugeUnknown], null);
	enum loneSurrogate = `{"type":"user","uuid":"echo","message":{"content":"\ud800"}}`;
	check("a malformed inspected row reports a lexical error", [enqueue, dequeue, loneSurrogate, echo],
		null, "[line 3, field record]", null);
	check("ordinary lexical errors fail history load", [loneSurrogate], null, "[line 1, field record]", null);
	check("a malformed assistant cannot keep the queue positional", [enqueue, dequeue,
		`{"type":"assistant","message":{"model":false,"id":"assistant","content":[]}}`,
		`{"type":"user","uuid":"echo","message":{"content":"different"}}`],
		null, "[line 3, field message.model]", null);
	check("version conversion cannot fall back to modern queue semantics", [
		`{"type":"queue-operation","operation":"enqueue","version":"2.1.99999999999999999999999","content":"queued"}`, dequeue],
		null, "[line 1, field version]", null);
	check("numeric text is not exact-match evidence", [enqueue,
		`{"type":"queue-operation","operation":"enqueue","content":"88"}`, dequeue,
		`{"type":"user","uuid":"echo","message":{"content":[{"type":"text","text":88}]}}`],
		null, "[line 4, field message.content[0].text]", null);
	check("explicit null echo UUID is malformed", [enqueue, dequeue,
		`{"type":"user","uuid":null,"message":{"content":"queued"}}`],
		null, "[line 3, field uuid]", null);
	check("explicit null steering UUID is malformed", [enqueue,
		`{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"queued","commandUuid":null}`],
		null, "[line 2, field commandUuid]", null);
	check("invalid absorbed command UUID", [enqueue,
		`{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"queued","commandUuid":"invalid"}`],
		null, "[line 2, field commandUuid]", null);
	check("invalid attributed meta delivery UUID", [enqueue, dequeue,
		`{"type":"user","uuid":"invalid","isMeta":true,"message":{"role":"user","content":"queued"}}`],
		null, "[line 3, field uuid]", null);
	check("queue operation subtype cannot use numeric coercion", [
		`{"type":"queue-operation","operation":"enqueue","content":"queued","subtype":77}`],
		null, "expected string, got number [line 1, field subtype]", null);
	enum mergeCanonical = "10000000-0000-4000-8000-000000000001";
	enum mergeMember = "10000000-0000-4000-8000-000000000002";
	check("invalid canonical merge UUID", [enqueue, enqueue, dequeue, dequeue,
		`{"type":"user","uuid":"invalid","mergedSendUuids":["` ~ mergeMember
			~ `"],"message":{"content":"queued\nqueued"}}`],
		null, "[line 5, field uuid]", null);
	check("numeric text in a merge with valid UUIDs", [enqueue, enqueue, dequeue, dequeue,
		`{"type":"user","uuid":"` ~ mergeCanonical ~ `","mergedSendUuids":["` ~ mergeMember
			~ `"],"message":{"content":[{"type":"text","text":88}]}}`],
		null, "[line 5, field message.content[0].text]", null);
	foreach (membership; [[mergeMember, mergeCanonical], [mergeMember, mergeMember]])
		check("invalid merge identity set", [enqueue, enqueue, enqueue, dequeue, dequeue, dequeue,
			`{"type":"user","uuid":"` ~ mergeCanonical ~ `","mergedSendUuids":`
				~ toJson(membership) ~ `,"message":{"content":"queued"}}`],
			null, "[line 7, field mergedSendUuids[1]]", null);

	string mergeRow(string canonical, string member, string content = `"queued\nqueued"`)
	{
		return `{"type":"user","uuid":"` ~ canonical ~ `","mergedSendUuids":["` ~ member
			~ `"],"message":{"role":"user","content":` ~ content ~ "}}";
	}

	foreach (block, field; [
		`{"type":"text"}`: "text",
		`{"type":"text","text":""}`: "text",
		`{"text":"sibling"}`: "type",
		`{"type":"unsupported"}`: "type",
		`{"type":"image"}`: "source",
		`{"type":"image","source":[]}`: "source",
		`{"type":"image","source":{"media_type":"image/png"}}`: "source.data",
		`{"type":"image","source":{"data":"","media_type":"image/png"}}`: "source.data",
		`{"type":"image","source":{"data":42,"media_type":"image/png"}}`: "source.data",
		`{"type":"image","source":{"data":"AA=="}}`: "source.media_type",
		`{"type":"image","source":{"data":"AA==","media_type":""}}`: "source.media_type",
		`{"type":"image","source":{"data":"AA==","media_type":true}}`: "source.media_type",
	])
		check("invalid merge sibling " ~ block, [enqueue, enqueue, dequeue, dequeue,
			mergeRow(mergeCanonical, mergeMember, `[{"type":"text","text":"queued\nqueued"},` ~ block ~ "]")],
			null, "[line 5, field message.content[1]." ~ field ~ "]", null);

	enum nextCanonical = "10000000-0000-4000-8000-000000000003";
	enum nextMember = "10000000-0000-4000-8000-000000000004";
	enum priorCanonical = `{"type":"user","uuid":"` ~ mergeCanonical
		~ `","message":{"role":"user","content":"queued"}}`;
	check("merge reuses a prior canonical UUID", [enqueue, dequeue, priorCanonical,
		enqueue, enqueue, dequeue, dequeue, mergeRow(mergeCanonical, nextMember)],
		null, "[line 8, field uuid]", null);
	check("merge reuses a prior merge member UUID",
		[enqueue, enqueue, dequeue, dequeue, mergeRow(mergeCanonical, mergeMember),
			enqueue, enqueue, dequeue, dequeue, mergeRow(nextCanonical, mergeMember)],
		null, "[line 10, field mergedSendUuids[0]]", null);
	check("root merge with no dequeue", [mergeRow(mergeCanonical, mergeMember)],
		null, "[line 1, field mergedSendUuids]", null);

	foreach (identity; [mergeCanonical, mergeMember])
	{
		import std.conv : to;

		auto prompt = `{"type":"user","uuid":"` ~ identity ~ `","message":{"role":"user","content":`;
		auto absorbed = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"queued","commandUuid":"`
			~ identity ~ `"}`;
		auto merge = [enqueue, enqueue, dequeue, dequeue, mergeRow(mergeCanonical, mergeMember)];
		auto mergeField = identity == mergeCanonical ? "uuid" : "mergedSendUuids[0]";
		foreach (label, rows; [
			"ordinary root prompt": [prompt ~ `"typed outside the queue"}}`],
			"late ordinary root prompt": [enqueue, dequeue,
				`{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"prior turn"}]}}`,
				prompt ~ `"typed outside the queue"}}`],
			"singleton echo": [enqueue, dequeue, prompt ~ `"queued"}}`],
			"attributed meta delivery": [enqueue, dequeue,
				`{"type":"user","uuid":"` ~ identity
					~ `","isMeta":true,"message":{"role":"user","content":"queued"}}`],
			"unattributed meta delivery": [
				`{"type":"user","uuid":"` ~ identity
					~ `","isMeta":true,"message":{"role":"user","content":"unattributed"}}`],
			"absorbed remove": [enqueue, absorbed],
		])
		{
			auto laterLine = (rows.length + merge.length).to!string;
			auto rowField = rows[$ - 1] == absorbed ? "commandUuid" : "uuid";
			check(label ~ " before merge (" ~ mergeField ~ ")", rows ~ merge,
				null, "[line " ~ laterLine ~ ", field " ~ mergeField ~ "]", null);
			check(label ~ " after merge (" ~ mergeField ~ ")", merge ~ rows,
				null, "[line " ~ laterLine ~ ", field " ~ rowField ~ "]", null);
		}

		// The remove owns its UUID even on an empty queue. Add one extra
		// enqueue before the merge so both dequeues remain eligible.
		check("absorbed remove on an empty queue before merge (" ~ mergeField ~ ")",
			[absorbed, enqueue] ~ merge, null, "[line 7, field " ~ mergeField ~ "]", null);
		check("absorbed remove on an empty queue after merge (" ~ mergeField ~ ")",
			merge ~ [absorbed], null, "[line 6, field commandUuid]", null);
	}

	check("healthy task loads after malformed transcripts", [enqueue, dequeue, echo], null);
	check("negative block index permits a scalar echo", [enqueue, dequeue,
		`{"type":"user","uuid":"echo","apiBlockIndex":-2,"message":{"content":"queued"}}`],
		null, null, "turn_start", 3, ["item/started"], "queued");

	enum caveatText = "<local-command-caveat>local output</local-command-caveat>";
	auto caveatBlock = `{"type":"text","text":` ~ toJson(caveatText) ~ "}";
	check("a caveat block cannot corroborate a peer delivery", [enqueue, dequeue,
		`{"type":"user","uuid":"caveat","isMeta":true,"origin":{"kind":"peer"},"message":{"content":[`
			~ caveatBlock ~ "]}}",
		echo], null, null, "turn_start", 3, ["item/started"], caveatText);
	check("other text in a caveat array can corroborate delivery", [enqueue, dequeue,
		`{"type":"user","uuid":"10000000-0000-4000-8000-000000000012","isMeta":true,"message":{"content":[`
			~ caveatBlock ~ `,{"type":"text","text":"queued"}]}}`], "10000000-0000-4000-8000-000000000012");

	check("numeric standalone user timestamp", [
		`{"type":"user","uuid":"ordinary","timestamp":42,"message":{"content":"ordinary"}}`],
		null, null, null, 1, unrecognized);
	check("user model is irrelevant to attribution", [enqueue, dequeue,
		`{"type":"user","uuid":"echo","message":{"model":true,"content":"queued"}}`], null);
	string nestedAssistant(string timestamp, string model)
	{
		return `{"type":"assistant","uuid":"child","parent_tool_use_id":"tool","timestamp":` ~ timestamp
			~ `,"message":{"id":"child","model":` ~ model
			~ `,"content":[{"type":"text","text":"child output"}]}}`;
	}
	enum validTimestamp = `"2026-06-11T06:00:00Z"`;
	check("nested assistant with valid model renders", [nestedAssistant(validTimestamp, `"model"`)],
		null, null, null, 1, ["item/started", "item/completed", "turn/stop"]);
	check("assistant with malformed model is skipped", [nestedAssistant(validTimestamp, "true")],
		null, null, null, 1);
	check("numeric nested assistant timestamp", [nestedAssistant("42", `"model"`)],
		null, null, null, 1, unrecognized);
	foreach (timestamp; ["42", "{}"])
		check("invalid root assistant timestamp " ~ timestamp, [
			`{"type":"assistant","uuid":"root","timestamp":` ~ timestamp
				~ `,"message":{"id":"root","model":"model","content":[{"type":"text","text":"root output"}]}}`,
		], null, null, null, 1, unrecognized);

	enum malformedContent = `{"type":"user","uuid":"echo","message":{"content":[{"type":true,"text":"queued"}]}}`;
	check("standalone user with malformed content is skipped", [malformedContent],
		null, null, null, 1);
	check("malformed content during attribution", [enqueue, dequeue, malformedContent, echo],
		null, "[line 3, field message.content[0].type]", null);

	enum metaOrigin = `{"type":"user","uuid":"echo","isMeta":true,"origin":[],"message":{"content":`;
	check("matching meta text still validates origin",
		[enqueue, dequeue, metaOrigin ~ `"queued"}}`],
		null, "[line 3, field origin]", null);
	check("differing meta text requires a readable origin",
		[enqueue, dequeue, metaOrigin ~ `"different"}}`], null, "[line 3, field origin]", null);

	foreach (fields; [`"turnCompanion":[]`, `"mergedSendUuids":{}`])
	{
		auto user = `{"type":"user","uuid":"echo",` ~ fields ~ `,"message":{"content":"queued"}}`;
		if (fields.startsWith(`"mergedSendUuids"`))
			check("standalone user with malformed merge metadata", [user], null, "[line 1, field mergedSendUuids]", null);
		else
			check("standalone user with " ~ fields, [user], null, null, null, 1, ["item/started"], "queued");
		check("attribution with " ~ fields, [enqueue, dequeue, user], null, fields.startsWith(`"mergedSendUuids"`)
			? "[line 3, field mergedSendUuids]" : "[line 3, field turnCompanion]", null);
	}
}

@("Claude whole-session replay ignores detached rows and irrelevant merge metadata")
unittest
{
	import std.array : join;
	import std.file : getSize, mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.protocol : TurnStopEvent;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum tid = 1;
	enum sessionId = "ordinary-replay";
	auto scratch = TestDir("hp");
	auto dir = buildPath(scratch.path, "cydo-history-ordinary-replay");
	mkdir(dir);
	scope(exit) rmdirRecurse(dir);

	auto path = buildPath(dir, sessionId ~ ".jsonl");
	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, dir);

	enum rows = [
		`{"type":"assistant","uuid":"first","message":{"id":"reply","content":[{"type":"text","text":"first fragment"}]}}`,
		`{"type":"assistant","uuid":"second","message":{"id":"reply","content":[{"type":"text","text":"second fragment"}]}}`,
		`{"type":"user","uuid":"prompt","message":{"role":"user","content":"next prompt"}}`,
	];

	@JSONPartial static struct EventProbe { string type; }
	string[] replay(string[] input)
	{
		write(path, input.join("\n") ~ "\n");
		auto task = TaskData(tid, "local", dir);
		task.agentName = "claude";
		task.agentSessionId = sessionId;
		task.history.reset(Watermark.atBytes(getSize(path)));

		HistoryEventPipelineHost host;
		host.getTask = (int t) => t == tid ? &task : null;
		host.resolveTaskHistory = (int t) => TaskHistoryResolution.access(
			HistoryAccess(agent, profile, sessionId, path));
		host.injectAgentNameIntoSessionInit = (string translated, string) => translated;
		host.normalizeKnownSystemMessageMeta = (string translated, int) => translated;
		host.broadcastHistoryOperations = (int) {};
		host.makeTaskDiagnosticEventJson = (string subject, string body) {
			assert(0, subject ~ ": " ~ body);
		};

		auto pipeline = new HistoryEventPipeline(host);
		pipeline.ensureHistoryLoaded(tid);
		assert(task.history.isLoaded);

		string[] events;
		foreach (ref const(Data) entry; task.history)
		{
			auto json = parseRawTaskEnvelope(cast(string) entry.toGC()).event;
			if (jsonParse!EventProbe(json).type == "turn/stop")
			{
				// Assistant stops retain unknown native fields as diagnostic extras.
				auto stop = jsonParse!TurnStopEvent(json);
				stop.extras = JSONFragment.init;
				json = toJson(stop);
			}
			events ~= json;
		}
		return events;
	}

	auto ordinary = replay(rows);
	string[] types;
	foreach (json; ordinary)
		types ~= jsonParse!EventProbe(json).type;
	assert(types == ["item/started", "item/completed", "item/started", "item/completed",
		"turn/stop", "item/started"]);
	assert(jsonParse!TurnStopEvent(ordinary[$ - 2]).uuid == "reply");
	auto user = jsonParse!ItemStartedEvent(ordinary[$ - 1]);
	assert(user.item_type == "user_message" && user.uuid == "prompt");
	assert(extractContentText(user.content) == "next prompt");
	assert(user.history_boundary.kind == HistoryBoundaryKind.user
		&& user.history_boundary.anchor == "prompt");

	auto assistantWithMembers = rows.dup;
	assistantWithMembers[1] = `{"mergedSendUuids":["member"],` ~ rows[1][1 .. $];
	assert(replay(assistantWithMembers) == ordinary);

	// Whole-session replay still discards detached rows and joins assistant fragments.
	enum detached = `{"type":"user","uuid":"detached","isSidechain":true,"isMeta":true,`
		~ `"origin":{"kind":"coordinator"},"message":{"role":"user","content":"continue subagent"}}`;
	assert(replay(rows[0 .. 1] ~ [detached] ~ rows[1 .. $]) == ordinary);

	string[] mismatches;
	foreach (fields; [
		`"mergedSendUuids":[]`,
		`"origin":{"kind":"human"}`, `"origin":null`,
		`"turnCompanion":true`, `"turnCompanion":[]`,
	])
		foreach (index, role; ["assistant", "user"])
		{
			auto variant = rows.dup;
			auto row = index + 1;
			variant[row] = "{" ~ fields ~ "," ~ variant[row][1 .. $];
			if (replay(variant) != ordinary)
				mismatches ~= role ~ " with " ~ fields;
		}
	assert(mismatches.length == 0, "replay diverged for " ~ mismatches.join(", "));
}

version (unittest)
{
	import cydo.agent.contract : HistoryReplay;

	package(cydo) class SyntheticResourceReplayAgent : ClaudeCodeAgent
	{
		override HistoryReplay createHistoryReplay(HistoryTarget target)
		{
			assert(!target.isSession);
			return HistoryReplay((string row, int) => [TranslatedEvent(row, row)]);
		}

		override bool[int] inactiveHistoryLines(string, string, HistoryTarget) { return null; }
		override bool isHistoryPrompt(string) { return false; }
		override PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string, int) { return null; }
	}
}

@("Virtual file history excludes a row cut by its byte limit")
unittest
{
	import cydo.agent.contract : TaskResource;
	import cydo.protocol : TaskResourceKind;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto path = buildPath(root, "history.jsonl");
	enum prefix = `{"type":"turn/stop","uuid":"prefix"}`;
	enum excluded = `{"type":"turn/stop","uuid":"excluded"}`;
	write(path, prefix ~ "\n" ~ excluded ~ "\n");

	auto task = TaskData(1, "local", root);
	task.resource = TaskResource(TaskResourceKind.claude_subagent, "child");
	auto agent = new SyntheticResourceReplayAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, root), "session", path,
		HistoryTarget(task.resource.kind, task.resource.id));
	access.byteLimit = cast(ulong) (prefix.length + 2);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		subscribers: (int) => cast(Client[]) null,
		getTask: (int) => &task,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		injectAgentNameIntoSessionInit: (string event, string) => event,
		broadcastHistoryOperations: (int) {},
	));
	pipeline.ensureHistoryLoaded(1);
	assert(task.history.length == 1);
	assert(task.history.rawAt(0) == prefix);
}

// Phase 2.3: the byte limit leaves an incomplete final row out of replay.
@("File history excludes a row cut by its byte limit")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("a");
	auto root = scratch.path;
	auto path = buildPath(root, "history.jsonl");
	enum prefix = `{"type":"user","uuid":"prefix","message":{"role":"user","content":"First"}}`;
	enum next = `{"type":"user","uuid":"prefix","message":{"role":"user","content":"Second"}}`;
	auto content = prefix ~ "\n" ~ next ~ "\n";
	write(path, content);

	auto task = TaskData(1, "local", root);
	task.history.reset(Watermark.atBytes(content.length));
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, root), "session", path);
	access.byteLimit = cast(ulong) (prefix.length + 2);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		injectAgentNameIntoSessionInit: (string event, string) => event,
		broadcastHistoryOperations: (int) {},
	));
	pipeline.ensureHistoryLoaded(1);
	assert(task.history.isLoaded);
	bool sawPrefix;
	foreach (i; 0 .. task.history.length)
	{
		auto event = jsonParse!HistoryBoundaryEvent(historyEvent(task.history[i]));
		if (event.type != "item/started" || event.item_type != "user_message")
			continue;
		assert(event.uuid == "prefix");
		assert(!event.native_uuid_ambiguous);
		assert(!sawPrefix);
		sawPrefix = true;
	}
	assert(sawPrefix);
}

// Phase 2.4: synthetic translation exercises the resource history store and
// pipeline independently of native row formats.
version (unittest) private import cydo.agent.drivers.claude : ClaudeCodeAgent;
version (unittest) private import cydo.protocol : TaskResourceKind;

version (unittest) private final class ResourceFeedReplayTestAgent : ClaudeCodeAgent
{
	import cydo.agent.contract : HistoryReplay;

	void delegate(string row, int line) onTranslate;
	int replayCount;
	int flushCount;

	override HistoryReplay createHistoryReplay(HistoryTarget target = HistoryTarget.init)
	{
		assert(target == HistoryTarget(TaskResourceKind.claude_subagent, "child"));
		replayCount++;
		TranslatedEvent[] pending;
		string pendingMessageId;
		string flushedMessageId;
		return HistoryReplay(
			(string row, int line) {
				@JSONPartial static struct Row { string type; @JSONOptional string message_id; }
				auto parsed = jsonParse!Row(row);
				auto event = TranslatedEvent(row, row, AbsTime.init, line);
				if (onTranslate !is null)
					onTranslate(row, line);
				switch (parsed.type)
				{
					case "test/root":
						auto closed = pending;
						pending = null;
						pendingMessageId = null;
						return closed ~ event;
					case "test/assistant":
						assert(parsed.message_id != flushedMessageId, "Flushed between assistant fragments");
						pendingMessageId = parsed.message_id;
						pending = [TranslatedEvent(ResourceFeedPipelineFixture.tail, null)];
						return [event];
					case "test/tool_result":
						return [event];
					default:
						pending ~= event;
						return cast(TranslatedEvent[]) null;
				}
			},
			delegate TranslatedEvent[]() {
				assert(0, "Resource prefix must leave the replay open");
			},
			() {
				flushCount++;
				auto events = pending;
				pending = null;
				flushedMessageId = pendingMessageId;
				pendingMessageId = null;
				return events;
			},
		);
	}
}

version (unittest) package(cydo) final class ResourceFeedPipelineFixture
{
	enum tid = 2;
	enum prefix = `{"type":"item/started","item_type":"tool_use","item_id":"x","uuid":"prefix"}`;
	enum live = `{"type":"turn/result","uuid":"live"}`;
	enum tail = `{"type":"turn/stop","uuid":"tail"}`;
	enum dropped = `{"type":"turn/stop","uuid":"unloaded"}`;

	ResourceFeedReplayTestAgent agent;
	HistoryEventPipeline pipeline;
	TaskData task;
	HistoryAccess access;
	int invalidations;
	int activity;

	this(string path)
	{
		import std.path : dirName;
		import cydo.agent.contract : TaskResource;
		import cydo.runtime.launch.types : NativeHistoryProfile;

		task = TaskData(tid, "local", dirName(path));
		task.resource = TaskResource(TaskResourceKind.claude_subagent, "child");
		agent = new ResourceFeedReplayTestAgent;
		access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, dirName(path)),
			"owner", path, HistoryTarget(task.resource.kind, task.resource.id));
		auto host = HistoryEventPipelineHost(
			subscribers: (int) => cast(Client[]) null,
			getTask: (int id) => id == tid ? &task : null,
			resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
			resourceHistoryInvalidated: (int, Client[], TaskReloadReason, string) { invalidations++; },
			injectAgentNameIntoSessionInit: (string event, string) => event,
			normalizeKnownSystemMessageMeta: (string event, int) => event,
			historyOperations: (int, Agent) => HistoryOperations.init,
			taskState: (int tid) => TaskStateMessage(tid: tid),
			subscribe: (Client, int, Nullable!HistoryOperations, ulong generation) {},
			resourceFeedActivity: (int id) {
				assert(id == tid);
				activity++;
			},
			sendToSubscribed: (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {},
			planBroadcast: delegate HistoryBroadcastPlan(int, TranslatedEvent) {
				assert(0, "Resource events must skip the owner attention path");
			},
			liveToolStarted: (int, string, ulong) {
				assert(0, "Resource tool events must skip live tool handling");
			},
			liveTurnEnded: (int) {
				assert(0, "Resource turn events must skip live turn handling");
			},
		);
		pipeline = new HistoryEventPipeline(host);
		pipeline.resolveResource(tid);
	}

	void observe(string run = "r1", ResourceRunState state = ResourceRunState.running)
	{
		pipeline.observeResourceRun(tid, run, state);
	}

	void rows(string[] rows)
	{
		assert(pipeline.appendResourceRows(tid, rows));
	}

	void result() { pipeline.deliverResourceRun(tid); }
	void exit() { pipeline.releaseResourceRun(tid); }
	void load() { pipeline.ensureHistoryLoaded(tid); }

	void assertEvents(string[] expected)
	{
		assert(task.history.isLoaded && task.history.length == expected.length);
		foreach (i, row; expected)
		{
			auto entry = task.history[i];
			assert(historyEvent(entry) == row);
		}
	}
}

@("Claude subagent live mirror discards API request routing metadata")
unittest
{
	import std.file : write;
	import std.path : buildPath;
	import cydo.agent.contract : TaskResource;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	// Routing row from the 2.1.348 stream mirror, with the credential replaced.
	enum credential = "routing-credential-sentinel";
	enum sessionId = "f0976789-22ea-458c-8bfb-b99321fd796c";
	enum route = `{"type":"api-request-route","provider":"customEndpoint","credential":"` ~ credential
		~ `","sessionId":"` ~ sessionId ~ `"}`;

	auto scratch = TestDir("hp");
	auto path = buildPath(scratch.path, "agent-child.jsonl");
	write(path, "");
	auto task = TaskData(1, "local", scratch.path);
	task.resource = TaskResource(TaskResourceKind.claude_subagent, "child");
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path),
		sessionId, path, HistoryTarget(task.resource.kind, task.resource.id));
	string[] published;
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		subscribers: (int) => cast(Client[]) null,
		getTask: (int) => &task,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		injectAgentNameIntoSessionInit: (string event, string) => event,
		resourceFeedActivity: (int) {},
		sendToSubscribed: (int, Data frame, Nullable!ulong, scope void delegate()) {
			published ~= cast(string) frame.toGC();
		},
	));
	pipeline.observeResourceRun(task.tid, "run", ResourceRunState.running);
	pipeline.ensureHistoryLoaded(task.tid);
	assert(task.history.isLoaded && task.history.length == 0);
	auto replay = task.history.resourceReplay;
	assert(replay !is null && replay.lineNum == 0);

	write(path, route ~ "\n");
	assert(pipeline.appendResourceRows(task.tid, [route]));
	assert(replay.lineNum == 1, "The routing row must reach live subagent replay");
	assert(!published.canFind!(frame => frame.canFind(credential)), "Routing credential reached the browser");
	assert(published.length == 0 && task.history.length == 0, "Routing metadata emitted a browser event");
}

@("Live resource history publishes the same system message metadata as replay")
unittest
{
	import std.file : write;
	import std.path : buildPath;

	enum original = `{"type":"item/started","item_type":"user_message","item_id":"system","text":"System notice"}`;
	enum normalized = original[0 .. $ - 1] ~ `,"meta":{"label":"System notice"}}`;
	enum ordinary = `{"type": "item/started", "item_type":"user_message","item_id":"ordinary","text":"Ordinary prompt"}`;

	auto scratch = TestDir("hp");
	auto path = buildPath(scratch.path, "agent-child.jsonl");
	write(path, "");
	auto fixture = new ResourceFeedPipelineFixture(path);
	auto pipeline = fixture.pipeline;
	pipeline.host_.normalizeKnownSystemMessageMeta = (string event, int tid) {
		assert(tid == fixture.tid);
		return event == original ? normalized : event;
	};

	TaskEventSeqEnvelope[] published;
	pipeline.host_.sendToSubscribed = (int, Data frame, Nullable!ulong, scope void delegate()) {
		published ~= jsonParse!TaskEventSeqEnvelope(cast(string) frame.toGC());
	};
	fixture.observe();
	fixture.load();

	pipeline.appendLive(fixture.tid, TranslatedEvent(original, null));
	pipeline.appendLive(fixture.tid, TranslatedEvent(ordinary, null));

	assert(published.length == 2);
	assert(published[0].event.json == normalized, "Live resource user message is missing system metadata");
	auto replay = pipeline.sequencedFrame(&fixture.task, published[0].seq, true);
	auto replayed = jsonParse!TaskEventSeqEnvelope(cast(string) replay.data.toGC());
	assert(replayed.event.json == published[0].event.json, "Live and replayed resource payloads differ");
	fixture.assertEvents([normalized, ordinary]);
	assert(published[1].event.json == ordinary, "Live publication changed a non-matching resource event");
}

@("Resource replay drain follows the run lifecycle")
unittest
{
	import std.file : write;
	import std.path : buildPath;
	import ae.net.asockets : DisconnectType;

	alias F = ResourceFeedPipelineFixture;
	enum root = `{"type":"test/root","uuid":"root"}`;
	enum a1 = `{"type":"test/assistant","message_id":"m1","uuid":"a1"}`;
	enum fragment = `{"type":"test/assistant","message_id":"m1","uuid":"fragment"}`;
	enum a2 = `{"type":"test/assistant","message_id":"m2","uuid":"a2"}`;
	enum tr = `{"type":"test/tool_result","uuid":"tr"}`;
	enum tail = F.tail;
	enum finished = ResourceRunState.finished;

	struct Scenario
	{
		string name;
		void delegate(F) check;
		string disk;
	}
	Scenario[] scenarios = [
		Scenario("1: steered shape", (F f) {
			f.observe(); f.load(); f.rows([root, a1]);
			foreach (_; 0 .. 3) f.result();
			f.assertEvents([root, a1]);
			f.observe("r1", finished); f.rows([tr, a2]); f.result();
			f.assertEvents([root, a1, tr, a2, tail]);
			assert(f.agent.flushCount == 1);
		}),
		Scenario("2: fragments straddle an owner result", (F f) {
			f.observe(); f.load(); f.rows([a1]); f.result(); f.rows([fragment]);
			f.assertEvents([a1, fragment]);
			assert(f.agent.flushCount == 0);
		}),
		Scenario("3: delivery before first open", (F f) {
			f.observe(); f.observe("r1", finished); f.result();
			const before = f.activity;
			assert(before == 1);
			f.load();
			f.assertEvents([a1, tail]);
			assert(f.activity == before);
		}, a1),
		Scenario("4: invalidation before delivery and re-request", (F f) {
			f.observe(); f.load(); f.assertEvents([a1]);
			f.pipeline.resolveResource(f.tid, invalidate: true);
			assert(f.invalidations == 1 && !f.task.history.isLoaded);
			f.observe("r1", finished); f.result();
			const before = f.activity;
			assert(before == 1);
			f.load();
			f.assertEvents([a1, tail]);
			assert(f.activity == before);
		}, a1),
		Scenario("5: restart with unrelated owner turns", (F f) {
			f.load(); f.assertEvents([a1, tail]);
			f.result(); f.result(); f.assertEvents([a1, tail]);
			assert(f.agent.flushCount == 1);
			assert(f.activity == 0);
		}, a1),
		Scenario("6: first observed revival after restart", (F f) {
			f.load(); f.assertEvents([a1, tail]);
			f.observe("r2"); assert(f.invalidations == 1);
			f.load(); f.assertEvents([a1]);
			f.rows([root, a2]); f.observe("r2", finished); f.result();
			f.assertEvents([a1, tail, root, a2, tail]);
		}, a1),
		Scenario("7: background child outlives owner turns", (F f) {
			f.observe(); f.load(); f.rows([a1]);
			foreach (_; 0 .. 4) f.result();
			f.assertEvents([a1]);
			f.observe("r1", finished); f.result(); f.assertEvents([a1, tail]);
		}),
		Scenario("8: revival closes the previous stop at its root", (F f) {
			f.observe(); f.load(); f.rows([a1]); f.observe("r1", finished);
			f.observe("r2"); f.rows([root, a2]); f.result();
			f.assertEvents([a1, tail, root, a2]);
			assert(f.agent.flushCount == 0);
		}),
		Scenario("10: duplicate running cannot reopen an ended run", (F f) {
			f.observe(); f.load(); f.rows([a1]);
			f.observe("r1", finished); f.observe(); f.result();
			f.assertEvents([a1, tail]);
		}),
		Scenario("11: exit drains an open run", (F f) {
			f.observe(); f.load(); f.exit(); f.assertEvents([a1, tail]);
			const before = f.activity;
			assert(before == 1);
			f.pipeline.resolveResource(f.tid, invalidate: true);
			f.load(); f.assertEvents([a1, tail]);
			assert(f.activity == before);
		}, a1),
		Scenario("12: delivery while loading", (F f) {
			int afterCallback = -1;
			f.observe();
			f.agent.onTranslate = (string, int line) {
				if (line != 1) return;
				f.rows([fragment]); f.observe("r1", finished);
				const beforeResult = f.activity;
				assert(beforeResult == 1);
				f.result();
				assert(!f.task.history.isLoaded && f.activity == beforeResult + 1);
				afterCallback = f.activity;
			};
			f.load(); f.assertEvents([a1, fragment, tail]);
			assert(afterCallback == 2 && f.activity == afterCallback);
		}, a1),
		Scenario("12: terminal evidence during load holds until result", (F f) {
			f.observe();
			f.agent.onTranslate = (string, int line) {
				if (line != 1) return;
				f.rows([fragment]); f.observe("r1", finished);
			};
			f.load(); f.assertEvents([a1, fragment]);
			f.result(); f.assertEvents([a1, fragment, tail]);
		}, a1),
		Scenario("13: exit during prefix and buffered deduplication", (F f) {
			f.observe(); f.rows([F.dropped]);
			assert(f.activity == 1);
			f.agent.onTranslate = (string, int line) {
				if (line != 1) return;
				f.rows([F.prefix, F.live, F.live, F.tail]);
				const beforeExit = f.activity;
				assert(beforeExit == 2);
				f.exit();
				assert(!f.task.history.isLoaded && f.activity == beforeExit + 1);
			};
			f.load(); f.assertEvents([F.prefix, F.live, F.tail]);
			assert(f.activity == 3);
		}, F.prefix),
		Scenario("14: settled replay read new-run rows before stdout", (F f) {
			f.load(); f.assertEvents([a1, tail]);
			f.observe("r2"); assert(f.invalidations == 1);
			f.load(); f.rows([fragment]); f.assertEvents([a1, fragment]);
		}, a1),
		Scenario("14: new run also invalidates an in-flight prefix", (F f) {
			f.agent.onTranslate = (string, int) {
				f.agent.onTranslate = null;
				f.observe("r2");
			};
			f.load(); f.assertEvents([a1]); assert(f.agent.replayCount == 2);
		}, a1),
		Scenario("15: settled rows are rejected before buffering", (F f) {
			assert(!f.pipeline.appendResourceRows(f.tid, [fragment]));
			f.load(); f.assertEvents([a1, tail]);
			assert(!f.pipeline.appendResourceRows(f.tid, [fragment]));
			f.assertEvents([a1, tail]);
			assert(f.activity == 0);
		}, a1),
		Scenario("16: resubscribe keeps the replay and tail", (F f) {
			f.observe();
			auto first = new TestClient;
			scope (exit) first.disconnect("test complete", DisconnectType.requested);
			auto second = new TestClient;
			scope (exit) second.disconnect("test complete", DisconnectType.requested);
			f.pipeline.handleRequestHistory(first, f.tid);
			f.pipeline.handleRequestHistory(second, f.tid);
			assert(first.sent == second.sent && first.sent.length > 0);
			assert(f.invalidations == 0 && f.agent.replayCount == 1);
			f.assertEvents([a1]); f.result(); f.assertEvents([a1]);
		}, a1),
		Scenario("17: diagnostics are not activity", (F f) {
			f.load();
			const before = f.task.history.length;
			f.pipeline.retainResourceDiagnostic(f.tid, new Object,
				TranslatedEvent(`{"type":"cydo/task_diagnostic","title":"note","detail":"detail"}`, null));
			assert(f.task.history.length == before + 1);
			assert(f.activity == 0);
			f.observe(); f.load(); f.rows([fragment]);
			assert(f.activity == 1);
		}, a1),
		Scenario("18: unopened live rows are activity", (F f) {
			f.observe(); f.rows([a1]);
			assert(f.activity == 1 && !f.task.history.isLoaded && f.task.history.resourceReplay is null);
			f.rows([a2]);
			assert(f.activity == 2);
			const before = f.activity;
			f.load();
			assert(f.activity == before);
		}, a1),
		Scenario("19: unopened completion is activity once", (F f) {
			f.observe(); f.observe("r1", finished);
			assert(f.activity == 0);
			f.result();
			assert(f.activity == 1);
			f.result();
			assert(f.activity == 1);
			const before = f.activity;
			f.load();
			f.assertEvents([a1, tail]);
			assert(f.activity == before);
		}, a1),
		Scenario("20: unopened exit of an open run is activity once", (F f) {
			f.observe(); f.exit();
			assert(f.activity == 1);
			f.exit();
			assert(f.activity == 1);
		}),
		Scenario("21: replayed rows after the run settles are not activity", (F f) {
			f.observe(); f.rows([a1]); f.observe("r1", finished); f.result();
			assert(f.activity == 2);
			assert(!f.pipeline.appendResourceRows(f.tid, [a1]));
			assert(f.activity == 2);
		}),
		Scenario("22: feed path counts per batch, not per event", (F f) {
			f.observe(); f.load();
			const before = f.activity;
			f.rows([root, a1, a2]);
			assert(f.activity == before + 1);
		}),
		Scenario("23: repeat-only batch while tail holds counts as activity without duplicating", (F f) {
			f.observe(); f.load(); f.assertEvents([a1]);
			const before = f.activity;
			f.rows([a1]);
			assert(f.activity == before + 1);
			f.assertEvents([a1]);
		}, a1),
		Scenario("24: appendLive records activity after publishing the event and before attaching its boundary", (F f) {
			import std.algorithm : canFind;
			f.load();
			f.pipeline.appendLive(f.tid, TranslatedEvent(`{"type":"turn/stop","uuid":"root-reply"}`, null));
			string[] order;
			f.pipeline.host_.broadcastHistoryOperations = (int) {};
			f.pipeline.host_.sendToSubscribed = (int, Data data, Nullable!ulong, scope void delegate() onEnqueued) {
				auto frame = cast(string) data.toGC();
				order ~= frame.canFind("cydo/event_patch") ? "event_patch" : "event";
				if (onEnqueued !is null)
					onEnqueued();
			};
			f.pipeline.host_.resourceFeedActivity = (int id) {
				assert(id == f.tid);
				order ~= "activity";
			};
			auto result = TranslatedEvent(`{"type":"turn/result","subtype":"success"}`, null);
			result.turnBoundary = HistoryBoundary("through:run-end", HistoryBoundaryKind.agent_turn);
			f.pipeline.appendLive(f.tid, result);
			assert(order == ["event", "activity", "event_patch"]);
		}, a1),
	];

	auto scratch = TestDir("a");
	auto directory = scratch.path;
	auto path = buildPath(directory, "child.jsonl");
	foreach (scenario; scenarios)
	{
		write(path, scenario.disk.length ? scenario.disk ~ "\n" : "");
		auto fixture = new F(path);
		scope (failure) warningf("Resource drain scenario failed: %s", scenario.name);
		scenario.check(fixture);
	}
}

@("Claude pipeline replay preserves the master timeline and C3 context records")
unittest
{
	import std.digest : toHexString;
	import std.digest.sha : SHA256;
	import std.json : parseJSON;
	import std.file : getSize, remove, tempDir, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.agent.drivers.claude_transcript_fixtures : nativeRewind, mirrorCombined, manualCompaction;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("hp");
	auto path = buildPath(scratch.path, "history.jsonl");
	scope(exit) remove(path);
	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, tempDir());

	void checkReplay(string name, string transcript, string expectedContext,
		string expectedDisplay, string expectedDisplayDigest = null)
	{
		write(path, transcript);
		auto task = TaskData(1, "local", tempDir());
		task.agentName = "claude";
		task.agentSessionId = "verify";
		task.history.reset(Watermark.atBytes(getSize(path)));
		HistoryEventPipelineHost host;
		host.getTask = (int) => &task;
		host.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, profile, "verify", path));
		host.injectAgentNameIntoSessionInit = (string translated, string) => translated;
		host.normalizeKnownSystemMessageMeta = (string translated, int) => translated;
		host.broadcastHistoryOperations = (int) {};
		host.makeTaskDiagnosticEventJson = delegate string(string subject, string body) {
			assert(false, name ~ ": " ~ subject ~ ": " ~ body);
		};
		auto pipeline = new HistoryEventPipeline(host);
		pipeline.ensureHistoryLoaded(1);

		auto context = parseJSON(expectedContext).array;
		auto display = parseJSON(expectedDisplay).array;
		SHA256 digest;
		digest.start();
		size_t contextIndex, displayIndex;
		foreach (i, ref const(Data) entry; task.history)
		{
			auto raw = cast(string) entry.toGC();
			auto envelope = parseJSON(raw);
			auto line = task.history.sourceLineAt(i);
			auto event = envelope["event"];
			auto type = event["type"].str;
			auto where = format("%s: event %s (%s), source line %s", name, i, type, line);
			auto reason = "reason" in event.object;
			if (type == "agent/context" || (type == "agent/unrecognized" && reason
				&& reason.str.startsWith("Claude context parse error: ")))
			{
				assert(contextIndex < context.length, where ~ ": unexpected context event");
				auto expected = context[contextIndex++].array;
				assert(expected[1].integer == line
					&& expected[2] == envelope, where ~ ": context differs: " ~ raw);
			}
			else if (expectedDisplayDigest.length)
			{
				// X adds native compaction metadata to the master event.
				if (name == "manual-compaction" && type == "session/compacted")
				{
					assert(line == 38 && envelope == parseJSON(
						`{"tid":1,"ts":639312740117540000,"event":{"type":"session/compacted","uuid":"6bba4846-a14c-4df9-bc55-ccabfb88fabf","compact_metadata":{"trigger":"manual","pre_tokens":15}}}`),
						where ~ ": compaction metadata differs");
					raw = `{"tid":1,"ts":639312740117540000,"event":{"type":"session/compacted"}}`;
				}
				if (name == "manual-compaction" && type == "item/started" && line == 39)
					assert(event["isCompactSummary"].boolean, where ~ ": compact summary badge missing");
				digest.put(format("%s %s\n", line, raw).representation);
			}
			else
			{
				assert(displayIndex < display.length, where ~ ": unexpected display event");
				auto expected = display[displayIndex++].array;
				assert(expected[0].integer == line && expected[1] == envelope,
					where ~ ": display differs: " ~ raw);
			}
		}
		assert(contextIndex == context.length, name ~ ": missing context events");
		assert(displayIndex == display.length, name ~ ": missing display events");
		if (expectedDisplayDigest.length)
		{
			auto actualDigest = toHexString(digest.finish());
			assert(actualDigest == expectedDisplayDigest,
				name ~ ": ordered display replay digest differs: " ~ actualDigest);
		}
	}

	// Display digests hash the ordered physical line and envelope bytes from
	// expanded-master.log (413fa4d90), with the compact summary badge added
	// and manual compaction stdout rendered as command output. The compaction
	// invocation also carries typed draft recovery metadata. Context expectations are indexed
	// [event index, physical line, envelope] from replay-c3.log (9a41282fd).
	checkReplay("native-rewind", nativeRewind, q"JSON
	[
		[3,4,{"tid":1,"ts":639312955302680000,"event":{"type":"agent/context","uuid":"64945c7a-605e-4cbc-be1a-3a7e1434c678","category":"environment","kind":"bookkeeping","owner":{"kind":"message","id":"43ec5b67-687f-4a03-9855-d576d502d5be"},"setup_anchor":"43ec5b67-687f-4a03-9855-d576d502d5be"}}],
		[4,5,{"tid":1,"ts":639312955302680000,"event":{"type":"agent/context","uuid":"47325b7c-26b8-4459-a96c-3c43e7361acb","category":"model","kind":"bookkeeping","owner":{"kind":"message","id":"43ec5b67-687f-4a03-9855-d576d502d5be"},"setup_anchor":"43ec5b67-687f-4a03-9855-d576d502d5be"}}],
		[5,6,{"tid":1,"ts":639312955302680000,"event":{"type":"agent/context","uuid":"c92e667f-4cb7-4ae6-aad3-a97581918859","category":"deferred_tools_delta","kind":"bookkeeping","owner":{"kind":"message","id":"43ec5b67-687f-4a03-9855-d576d502d5be"},"setup_anchor":"43ec5b67-687f-4a03-9855-d576d502d5be"}}],
		[6,7,{"tid":1,"ts":639312955302680000,"event":{"type":"agent/context","uuid":"ca0af045-fd0f-4818-ba91-8666359c88bc","category":"skill_listing","kind":"bookkeeping","owner":{"kind":"message","id":"43ec5b67-687f-4a03-9855-d576d502d5be"},"setup_anchor":"43ec5b67-687f-4a03-9855-d576d502d5be"}}],
		[7,10,{"tid":1,"ts":639312955303090000,"event":{"type":"agent/context","uuid":"30a41d1d-826e-4eb1-848c-8576867068b8","category":"session_context","kind":"bookkeeping","owner":{"kind":"message","id":"43ec5b67-687f-4a03-9855-d576d502d5be"},"setup_anchor":"43ec5b67-687f-4a03-9855-d576d502d5be"}}],
		[8,11,{"tid":1,"ts":639312955303090000,"event":{"type":"agent/context","uuid":"da707782-cb21-4850-9c8e-b75797838d17","category":"date","kind":"bookkeeping","owner":{"kind":"message","id":"43ec5b67-687f-4a03-9855-d576d502d5be"},"setup_anchor":"43ec5b67-687f-4a03-9855-d576d502d5be"}}],
		[9,12,{"tid":1,"ts":639312955303110000,"event":{"type":"agent/context","uuid":"dd367144-4f4c-4787-80d7-98a1844ce38f","category":"remote_session_change","kind":"bookkeeping","owner":{"kind":"message","id":"43ec5b67-687f-4a03-9855-d576d502d5be"},"setup_anchor":"43ec5b67-687f-4a03-9855-d576d502d5be"}}],
		[10,13,{"tid":1,"ts":639312955303120000,"event":{"type":"agent/context","uuid":"4ffbc572-f40d-4052-96f2-e283ef6ffe41","category":"prompt_snapshot","kind":"bookkeeping","owner":{"kind":"message","id":"43ec5b67-687f-4a03-9855-d576d502d5be"},"setup_anchor":"43ec5b67-687f-4a03-9855-d576d502d5be"}}],
		[13,19,{"tid":1,"ts":639312955304670000,"event":{"type":"agent/context","uuid":"e53224d5-3b7c-4b1f-a93c-89db7f3f8b80","category":"prompt_snapshot","kind":"bookkeeping","owner":{"kind":"message","id":"msg_mock_00002"}}}]
	]
JSON", "[]",
		"E7386213FDBA9FE069E577F85259E289DB6C3A413FE8D3B8AF2127F31B43B497");
	checkReplay("mirror-combined", mirrorCombined, q"JSON
	[
		[3,3,{"tid":1,"ts":639312182755370000,"event":{"type":"agent/context","uuid":"2eac79f7-fd9e-4b3f-81fc-417e1ddc5d8e","category":"hook_success","kind":"bookkeeping","owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[4,4,{"tid":1,"ts":639312182755430000,"event":{"type":"agent/context","uuid":"f71b7c23-ff13-4215-ad41-50999fd5f3a8","category":"hook_additional_context","kind":"model_context","model_text":["<system-reminder>\nSessionStart hook additional context: PROBE_START\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[5,6,{"tid":1,"ts":639312182757030000,"event":{"type":"agent/context","uuid":"23649c9b-6182-4f23-b365-38fe7d831fd3","category":"environment","kind":"model_context","model_text":["<system-reminder>\n# Environment\nYou have been invoked in the following environment: \n - Primary working directory: /mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49282/v2-mirror-combined/project\n - Is a git repository: false\n - Platform: linux\n - Shell: bash\n - OS Version: Linux 7.3.4\n - Downloaded files and extracted archives are untrusted data: put each in its own new, empty directory, keep scripts you write in a different directory, and pass paths as arguments instead of running an interpreter or build tool from inside it. Interpreters load code from the script's directory and the current directory, so a planted `json.py` runs on `import json`. Run any Python that reads them with `-I`. This does not apply to code the user asked you to build or run.\n - In `curl`, send untrusted values with `--form-string`, not `-F`.\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[6,7,{"tid":1,"ts":639312182757040000,"event":{"type":"agent/context","uuid":"f37e6d54-2c6f-49c3-a8e1-1719f2f1f01e","category":"model","kind":"model_context","model_text":["<system-reminder>\nYou are powered by the model named Opus 5.5. The exact model ID is claude-opus-5-5. Assistant knowledge cutoff is June 2026.\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[7,8,{"tid":1,"ts":639312182757040000,"event":{"type":"agent/context","uuid":"d2f9ada7-8384-43ed-857b-4a58ba965ef0","category":"deferred_tools_delta","kind":"model_context","model_text":["<system-reminder>\nThe following deferred tools are now available via ToolSearch. Their schemas are NOT loaded — calling them directly will fail with InputValidationError. Use ToolSearch with query \"select:<name>[,<name>...]\" to load tool schemas before calling them:\nCronCreate\nCronDelete\nCronList\nEnterWorktree\nExitWorktree\nMonitor\nNotebookEdit\nSendMessage\nTaskStop\nWebFetch\nWebSearch\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[8,9,{"tid":1,"ts":639312182757040000,"event":{"type":"agent/context","uuid":"7bb48dd0-c3b5-4b06-9ba1-c8fa4586ed45","category":"agent_listing_delta","kind":"model_context","model_text":["<system-reminder>\nAvailable agent types for the Agent tool:\n- claude: Catch-all for any task that doesn't fit a more specific agent. FleetView's default when no agent name is typed. (Tools: *)\n- Explore: Read-only search agent for broad fan-out searches — when answering means sweeping many files, directories, or naming conventions and you only need the conclusion, not the file dumps. It reads excerpts rather than whole files, so it locates code; it doesn't review or audit it. Specify search breadth: \"medium\" for moderate exploration, \"very thorough\" for multiple locations and naming conventions. (Tools: All tools except Agent, Artifact, ArtifactComments, ArtifactData, ArtifactCheck, ExitPlanMode, Edit, Write, NotebookEdit)\n- general-purpose: General-purpose agent for researching complex questions, searching for code, and executing multi-step tasks. When you are searching for a keyword or file and are not confident that you will find the right match in the first few tries use this agent to perform the search for you. (Tools: *)\n- Plan: Software architect agent for designing implementation plans. Use this when you need to plan the implementation strategy for a task. Returns step-by-step plans, identifies critical files, and considers architectural trade-offs. (Tools: All tools except Agent, Artifact, ArtifactComments, ArtifactData, ArtifactCheck, ExitPlanMode, Edit, Write, NotebookEdit)\n- statusline-setup: Use this agent to configure the user's Claude Code status line setting. (Tools: Read, Edit)\n\nWhen you launch multiple agents for independent work, send them in a single message with multiple tool uses so they run concurrently.\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[9,10,{"tid":1,"ts":639312182757040000,"event":{"type":"agent/context","uuid":"40a97368-1c17-42b0-a795-dc0ae6a4275c","category":"skill_listing","kind":"model_context","model_text":["<system-reminder>\nThe following skills are available for use with the Skill tool:\n\n- dataviz: Use this skill whenever you are about to create ANY chart, graph, plot, dashboard, or data visualization, in ANY output medium — an HTML or React artifact, inline SVG, plotting code in any library (matplotlib, plotly, d3, Recharts, …), an image/PNG you will render and upload, or a chart shared into Slack. Read it BEFORE writing the first line of chart code, choosing chart colors, building a stat tile / meter / KPI row, or laying out a dashboard. When the destination is a first-party document connector (host-designated, never self-described) that renders live charts, hand it the rows (inline, or as an uploaded data file the chart cites) rather than a rendered PNG/SVG — a picture of a chart loses hover, data inspection and per-value comments. Produces visualizations that read as one system — elegant, accessible, consistent in light and dark — using a brand-neutral placeholder palette you swap for your own. Teaches a design-system-agnostic method: a form heuristic, a color formula with a runnable validator, mark specs, and interaction rules. A validated default palette is documented in `references/palette.md` — swap that file's values for your brand's. Triggers on: \"chart\", \"graph\", \"plot\", \"data viz\", \"visualization\", \"dashboard\", \"analytics\", \"visualize data\", \"categorical colors\", \"sequential / diverging palette\", \"stat tile\", \"sparkline\", \"heatmap\", \"legend\", \"axis\", \"tooltip\", \"chart colors\", \"color by series\".\n- update-config: Use this skill to configure the Claude Code harness via settings.json. Automated behaviors (\"from now on when X\", \"each time X\", \"whenever X\", \"before/after X\") require hooks configured in settings.json - the harness executes these, not Claude, so memory/preferences cannot fulfill them. Also use for: permissions (\"allow X\", \"add permission\", \"move permission to\"), env vars (\"set X=Y\"), hook troubleshooting, or any changes to settings.json/settings.local.json files. Examples: \"allow npm commands\", \"add bq permission to global settings\", \"move permission to user settings\", \"set DEBUG=true\", \"when claude stops show X\". For simple settings like theme/model, suggest the /config command.\n- keybindings-help: Use when the user wants to customize keyboard shortcuts, rebind keys, add chord bindings, or modify ~/.claude/keybindings.json. Examples: \"rebind ctrl+s\", \"add a chord shortcut\", \"change the submit key\", \"customize keybindings\".\n- code-review: Review the current diff, or a PR number/branch/path target, for correctness bugs (plus broken CLAUDE.md rules and cleanups where the model's recipe covers them; see /simplify) at the effort level given first, before any target (low|medium|high|xhigh|max: from few high-confidence findings to many, some uncertain); with no level given, it reuses the level you typed last. Pass --comment to post findings as inline PR comments, or --fix to apply them to the working tree after the review. Pass --max-findings <n> to report up to n findings, or --max-findings all for every finding. The choice stays until you pass --max-findings default. - Use the max level only when the user, or instructions such as CLAUDE.md or a skill, explicitly ask for it, never on your own judgment: it is the costliest level and starts many reviewer subagents.\n- simplify: Review the changed code for reuse, simplification, efficiency, and altitude cleanups, then apply the fixes. Quality only — it does not hunt for bugs; use /code-review for that.\n- fewer-permission-prompts: Scan your transcripts for common read-only Bash and MCP tool calls, then add a prioritized allowlist to project .claude/settings.json to reduce permission prompts.\n- loop: Run a prompt or slash command on a recurring interval (e.g. /loop 5m /foo). Omit the interval to let the model self-pace. - When the user wants to set up a recurring task, poll for status, or run something repeatedly on an interval (e.g. \"check the deploy every 5 minutes\", \"keep running /babysit-prs\"). Do NOT invoke for one-off tasks.\n- claude-api: Reference for the Claude API / Anthropic SDK — model ids, pricing, params, streaming, tool use, MCP, agents, caching, token counting, model migration.\nTRIGGER — read FIRST, before you answer, run a command or open a file (already started? read it now); don't skip because it \"looks like a one-liner\" — whenever: the prompt names Claude/Anthropic in any form (Claude, Anthropic, Fable, Opus, Sonnet, Haiku, `anthropic`, `@anthropic-ai`, `claude-*`, `us.anthropic.*`, `[1m]`); the user asks about an LLM (pricing/model choice/limits/caching) — never answer from memory; OR the task is LLM-shaped with provider unstated (agent/MCP/tool-definition/multi-agent/RAG/LLM-judge/computer-use; generate/summarize/extract/classify/rewrite/converse over NL; debugging refusals/cutoffs/streaming/tool-calls/tokens).\nSKIP only when another provider is being worked on (overrides all triggers): OpenAI/GPT/Gemini/Llama/Mistral/Cohere/Ollama named in the query; OR `grep -rE 'openai|langchain_openai|google.generativeai|genai|mistralai|cohere|ollama'` over the project hits (run this grep FIRST if no provider named — don't Read the file; if nothing hits, load this skill).\n- workflow-authoring: Reference for writing a Workflow tool script (script API and gotchas, resume, quality patterns, worked examples). Load before authoring a script for a workflow the user already opted into; it does not itself authorize running one.\n- run: Launch and drive this project's app to see a change working. Use when asked to run, start, or screenshot the app, or to confirm a change works in the real app (not just tests). First looks for a project skill that already covers launching the app; otherwise falls back to built-in patterns per project type (CLI, server, TUI, Electron, browser-driven, library).\n- plugin-authoring: Make a mod: a change to Claude's own interface or behaviour, such as a theme, a panel or pane that stays beside the chat and updates, a band, status line, toast, slash command, or hook on tool calls. Use to make, change or debug a mod or its hooks module.\n- init: Initialize a new CLAUDE.md file with codebase documentation\n- security-review: Complete a security review of the pending changes on the current branch\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[10,11,{"tid":1,"ts":639312182757040000,"event":{"type":"agent/context","uuid":"d796a350-b1f1-42bc-8696-5d20eeed9e2e","category":"auto_mode","kind":"model_context","model_text":["<system-reminder>\nWhile bypass permissions mode is active:\n\nYou can do much of your work through the Bash tool when it is the simpler route: read files with cat, head, or sed -n, search with grep and find, and make small, mechanical file changes with sed, heredocs, or short scripts instead of the dedicated Read, Edit, or Write tools. The choice is yours: prefer Edit or Write when a shell edit would be fragile, such as exact or multi-line replacements, or sed/awk flags that differ between GNU and BSD/macOS.\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[11,12,{"tid":1,"ts":639312182757450000,"event":{"type":"agent/context","uuid":"936928fc-1473-4fcf-ba11-813ca50ed71b","category":"hook_additional_context","kind":"model_context","model_text":["<system-reminder>\nUserPromptSubmit hook additional context: PROBE_SUBMIT_JSON\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[12,13,{"tid":1,"ts":639312182757460000,"event":{"type":"agent/context","uuid":"aebfe4e4-4d90-4326-8d62-3e891969c9a2","category":"hook_success","kind":"model_context","model_text":["<system-reminder>\nUserPromptSubmit hook success: PROBE_SUBMIT_PLAIN\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[13,15,{"tid":1,"ts":639312182758290000,"event":{"type":"agent/context","uuid":"c8f1014a-4c5d-4740-a345-184919f7dec7","category":"instructions","kind":"model_context","model_text":["<system-reminder>\nCodebase and user instructions are shown below. Be sure to adhere to these instructions. IMPORTANT: These instructions OVERRIDE any default behavior and you MUST follow them exactly as written.\n\nContents of /mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49282/v2-mirror-combined/project/CLAUDE.md (project instructions, checked into the codebase):\n\nPROBE_MEMORY_MARKER\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[14,16,{"tid":1,"ts":639312182758290000,"event":{"type":"agent/context","uuid":"91e88c4a-6e16-499a-b985-b8b18913e820","category":"session_context","kind":"bookkeeping","owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[15,17,{"tid":1,"ts":639312182758290000,"event":{"type":"agent/context","uuid":"b9d4fcda-3c83-40bf-821d-3e95beb57a83","category":"date","kind":"model_context","model_text":["<system-reminder>\nToday's date is 2026-11-25.\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[16,18,{"tid":1,"ts":639312182758360000,"event":{"type":"agent/context","uuid":"39e87a80-6e65-4fe1-82c0-5fba1676d4f0","category":"remote_session_change","kind":"model_context","model_text":["<system-reminder>\nAttribution for git commits and pull requests you create from here on (this replaces Claude Code's own earlier attribution guidance, such as a previous copy of this reminder; the user's own instructions about these lines, such as a CLAUDE.md or memory rule, take precedence over this reminder, but do not add attribution lines this reminder leaves out):\n- End git commit messages with:\nCo-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>\n- End pull request descriptions with:\n🤖 Generated with [Claude Code](https://claude.com/claude-code)\n</system-reminder>"],"owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[17,19,{"tid":1,"ts":639312182758410000,"event":{"type":"agent/context","uuid":"c1b821fe-b4a8-40e8-8de7-3c272fdc0062","category":"prompt_snapshot","kind":"bookkeeping","owner":{"kind":"message","id":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"},"setup_anchor":"f83cfabe-4cf6-4ace-8b39-4c6b908a0ed0"}}],
		[21,31,{"tid":1,"ts":639312182763780000,"event":{"type":"agent/context","uuid":"8aa61c61-a9f7-4bca-8428-c2e2d535d20a","category":"hook_success","kind":"bookkeeping","owner":{"kind":"tool","id":"toolu_mock_00001"}}}],
		[22,32,{"tid":1,"ts":639312182763780000,"event":{"type":"agent/context","uuid":"224b599c-7f34-464a-a1d0-75f94f95cbae","category":"hook_additional_context","kind":"model_context","model_text":["<system-reminder>\nPostToolUse:Read hook additional context: PROBE_POST\n</system-reminder>"],"owner":{"kind":"tool","id":"toolu_mock_00001"}}}],
		[23,33,{"tid":1,"ts":639312182763970000,"event":{"type":"agent/context","uuid":"46e24e93-0a13-4adf-a809-e1af8d03c740","category":"prompt_snapshot","kind":"bookkeeping","owner":{"kind":"tool","id":"toolu_mock_00001"}}}],
		[32,43,{"tid":1,"ts":639312182776880000,"event":{"type":"agent/context","uuid":"cf907e3f-fa45-43c9-83ac-1689296931af","category":"hook_success","kind":"model_context","model_text":["<system-reminder>\nUserPromptSubmit hook success: PROBE_SUBMIT_PLAIN\n</system-reminder>"],"owner":{"kind":"message","id":"abb7d461-2560-4d63-8670-a3ea9010e9df"}}}],
		[33,44,{"tid":1,"ts":639312182776890000,"event":{"type":"agent/context","uuid":"3f711ec6-4523-496f-8c39-3328531d35bf","category":"hook_additional_context","kind":"model_context","model_text":["<system-reminder>\nUserPromptSubmit hook additional context: PROBE_SUBMIT_JSON\n</system-reminder>"],"owner":{"kind":"message","id":"abb7d461-2560-4d63-8670-a3ea9010e9df"}}}],
		[37,50,{"tid":1,"ts":639312182798800000,"event":{"type":"agent/context","uuid":"1cf10798-8be7-4544-82fb-e9c048790000","category":"hook_success","kind":"bookkeeping","owner":{"kind":"tool","id":"toolu_mock_00002"}}}],
		[38,51,{"tid":1,"ts":639312182798810000,"event":{"type":"agent/context","uuid":"289afce4-cadb-49fa-a850-205c12a295d7","category":"hook_additional_context","kind":"model_context","model_text":["<system-reminder>\nPostToolUse:Bash hook additional context: PROBE_POST\n</system-reminder>"],"owner":{"kind":"tool","id":"toolu_mock_00002"}}}],
		[39,52,{"tid":1,"ts":639312182776850000,"event":{"type":"agent/context","uuid":"d2b2bf68-3899-49e2-ae1e-75e74e8688e0","category":"queued_command","kind":"model_context","model_text":["<system-reminder>\nThe user sent a new message while you were working:\nreply with \"PROBE_QUEUED\"\n\nThis is how Claude Code surfaces messages the user sends mid-turn — within the running turn, often alongside the next tool result, rather than as a separate conversation turn. Address the message above as you continue this turn.\n</system-reminder>"],"owner":{"kind":"tool","id":"toolu_mock_00002"}}}],
		[42,54,{"tid":1,"ts":639312182799110000,"event":{"type":"agent/context","uuid":"5cb664d6-d6f3-424a-838d-10c2aa46f2b2","category":"hook_additional_context","kind":"model_context","model_text":["<system-reminder>\nUserPromptSubmit hook additional context: PROBE_SUBMIT_JSON\n</system-reminder>"],"owner":{"kind":"tool","id":"toolu_mock_00002"}}}],
		[43,55,{"tid":1,"ts":639312182799110000,"event":{"type":"agent/context","uuid":"372a65cd-917f-4fc7-81de-65ffb0baa834","category":"hook_success","kind":"model_context","model_text":["<system-reminder>\nUserPromptSubmit hook success: PROBE_SUBMIT_PLAIN\n</system-reminder>"],"owner":{"kind":"tool","id":"toolu_mock_00002"}}}]
	]
JSON", "[]",
		"150B3FC86889C7DC928E35DFA10483A99ED651691C8249759A1B8CB2BC445733");
	checkReplay("manual-compaction", manualCompaction, q"JSON
	[
		[3,3,{"tid":1,"ts":639312740114400000,"event":{"type":"agent/context","uuid":"d4a136ee-a4f0-4332-8f13-b662d1b6b8f6","category":"hook_success","kind":"bookkeeping","owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000001"},"setup_anchor":"00000000-0000-0000-0000-000000000001"}}],
		[4,4,{"tid":1,"ts":639312740114420000,"event":{"type":"agent/context","uuid":"bad47f12-baa7-47e7-ad79-fae2ff512d5e","category":"hook_additional_context","kind":"model_context","model_text":["<system-reminder>\nSessionStart hook additional context: PROBE_START\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000001"},"setup_anchor":"00000000-0000-0000-0000-000000000001"}}],
		[5,6,{"tid":1,"ts":639312740114950000,"event":{"type":"agent/context","uuid":"470b111e-b4e1-48f7-8dac-08450d3897c1","category":"environment","kind":"model_context","model_text":["<system-reminder>\n# Environment\nYou have been invoked in the following environment: \n - Primary working directory: /mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49885/compact-manual/project\n - Is a git repository: false\n - Platform: linux\n - Shell: zsh\n - OS Version: Linux 7.3.4\n - Downloaded files and extracted archives are untrusted data: put each in its own new, empty directory, keep scripts you write in a different directory, and pass paths as arguments instead of running an interpreter or build tool from inside it. Interpreters load code from the script's directory and the current directory, so a planted `json.py` runs on `import json`. Run any Python that reads them with `-I`. This does not apply to code the user asked you to build or run.\n - In `curl`, send untrusted values with `--form-string`, not `-F`.\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000001"},"setup_anchor":"00000000-0000-0000-0000-000000000001"}}],
		[6,7,{"tid":1,"ts":639312740114960000,"event":{"type":"agent/context","uuid":"4eedc3ea-042e-4514-8195-db0f5f86defd","category":"model","kind":"model_context","model_text":["<system-reminder>\nYou are powered by the model named Sonnet 4.6. The exact model ID is claude-sonnet-4-6. Assistant knowledge cutoff is August 2025.\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000001"},"setup_anchor":"00000000-0000-0000-0000-000000000001"}}],
		[7,8,{"tid":1,"ts":639312740114960000,"event":{"type":"agent/context","uuid":"7b8cf98b-c92d-435c-8d9c-624e179383ab","category":"total_tokens_reminder","kind":"model_context","model_text":["<system-reminder>\n<total_tokens>15000000 tokens left</total_tokens>\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000001"},"setup_anchor":"00000000-0000-0000-0000-000000000001"}}],
		[8,9,{"tid":1,"ts":639312740115050000,"event":{"type":"agent/context","uuid":"10043069-e4b0-4c92-a529-1571d5dee50b","category":"hook_additional_context","kind":"model_context","model_text":["<system-reminder>\nUserPromptSubmit hook additional context: PROBE_SUBMIT_JSON\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000001"},"setup_anchor":"00000000-0000-0000-0000-000000000001"}}],
		[9,10,{"tid":1,"ts":639312740115050000,"event":{"type":"agent/context","uuid":"19905fb9-a196-4fa2-b58e-5c0216e9de2b","category":"hook_success","kind":"model_context","model_text":["<system-reminder>\nUserPromptSubmit hook success: PROBE_SUBMIT_PLAIN\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000001"},"setup_anchor":"00000000-0000-0000-0000-000000000001"}}],
		[10,12,{"tid":1,"ts":639312740115280000,"event":{"type":"agent/context","uuid":"e36390bb-d6ae-4ed1-b6ce-75e9620cbc79","category":"instructions","kind":"model_context","model_text":["<system-reminder>\nCodebase and user instructions are shown below. Be sure to adhere to these instructions. IMPORTANT: These instructions OVERRIDE any default behavior and you MUST follow them exactly as written.\n\nContents of /mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49885/compact-manual/project/CLAUDE.md (project instructions, checked into the codebase):\n\nPROBE_MEMORY_MARKER\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000001"},"setup_anchor":"00000000-0000-0000-0000-000000000001"}}],
		[11,13,{"tid":1,"ts":639312740115280000,"event":{"type":"agent/context","uuid":"25461620-be04-4bfd-9faf-c079ca876d00","category":"session_context","kind":"bookkeeping","owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000001"},"setup_anchor":"00000000-0000-0000-0000-000000000001"}}],
		[12,14,{"tid":1,"ts":639312740115280000,"event":{"type":"agent/context","uuid":"fb33a8a1-1749-4ffe-b201-0e2fce2afb87","category":"date","kind":"model_context","model_text":["<system-reminder>\nToday's date is 2026-11-26.\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000001"},"setup_anchor":"00000000-0000-0000-0000-000000000001"}}],
		[13,15,{"tid":1,"ts":639312740115300000,"event":{"type":"agent/context","uuid":"7b696bf1-74b5-48b1-9913-f99b11a6af10","category":"prompt_snapshot","kind":"bookkeeping","owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000001"},"setup_anchor":"00000000-0000-0000-0000-000000000001"}}],
		[17,24,{"tid":1,"ts":639312740116410000,"event":{"type":"agent/context","uuid":"b4f1f199-0ccc-447b-876c-d22174dc7a6e","category":"hook_success","kind":"bookkeeping","owner":{"kind":"tool","id":"toolu_mock_00001"}}}],
		[18,25,{"tid":1,"ts":639312740116410000,"event":{"type":"agent/context","uuid":"51485b19-5c58-4e67-abf5-f9d9ff4b8600","category":"hook_additional_context","kind":"model_context","model_text":["<system-reminder>\nPostToolUse:Read hook additional context: PROBE_POST\n</system-reminder>"],"owner":{"kind":"tool","id":"toolu_mock_00001"}}}],
		[19,26,{"tid":1,"ts":639312740116470000,"event":{"type":"agent/context","uuid":"3e4e11fb-6f2d-408f-900b-81ee57ca58f1","category":"prompt_snapshot","kind":"bookkeeping","owner":{"kind":"tool","id":"toolu_mock_00001"}}}],
		[20,27,{"tid":1,"ts":639312740116510000,"event":{"type":"agent/context","uuid":"7329a1a8-b13c-4862-b514-f27ddc792570","category":"total_tokens_reminder","kind":"model_context","model_text":["<system-reminder>\n<total_tokens>14999970 tokens left</total_tokens>\n</system-reminder>"],"owner":{"kind":"tool","id":"toolu_mock_00001"}}}],
		[31,43,{"tid":1,"ts":639312740117570000,"event":{"type":"agent/context","uuid":"bf4d00f7-ca60-4097-aea3-5090f1515015","category":"file","kind":"model_context","model_text":["<system-reminder>\nCalled the Read tool with the following input: {\"file_path\":\"/home/vladimir/work/cydo/.cydo/tasks/49885/compact-manual/project/sample.txt\"}\n</system-reminder>","<system-reminder>\nResult of calling the Read tool:\n1\tPROBE_FILE_ORIGINAL\n2\t\n</system-reminder>"],"owner":{"kind":"message","id":"795af0ed-6de6-4a64-a46d-b1c785197c2c"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[32,44,{"tid":1,"ts":639312740117580000,"event":{"type":"agent/context","uuid":"aa792bf9-4abc-41dc-be0a-f55e1e9d8577","category":"environment","kind":"model_context","model_text":["<system-reminder>\n# Environment\nYou have been invoked in the following environment: \n - Primary working directory: /mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49885/compact-manual/project\n - Is a git repository: false\n - Platform: linux\n - Shell: zsh\n - OS Version: Linux 7.3.4\n - Downloaded files and extracted archives are untrusted data: put each in its own new, empty directory, keep scripts you write in a different directory, and pass paths as arguments instead of running an interpreter or build tool from inside it. Interpreters load code from the script's directory and the current directory, so a planted `json.py` runs on `import json`. Run any Python that reads them with `-I`. This does not apply to code the user asked you to build or run.\n - In `curl`, send untrusted values with `--form-string`, not `-F`.\n</system-reminder>"],"owner":{"kind":"message","id":"795af0ed-6de6-4a64-a46d-b1c785197c2c"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[33,45,{"tid":1,"ts":639312740117580000,"event":{"type":"agent/context","uuid":"ac391069-2d03-4adf-b184-535725fdb7b9","category":"model","kind":"model_context","model_text":["<system-reminder>\nYou are powered by the model named Sonnet 4.6. The exact model ID is claude-sonnet-4-6. Assistant knowledge cutoff is August 2025.\n</system-reminder>"],"owner":{"kind":"message","id":"795af0ed-6de6-4a64-a46d-b1c785197c2c"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[34,46,{"tid":1,"ts":639312740117620000,"event":{"type":"agent/context","uuid":"c592e222-4215-463e-8d35-af32954da2db","category":"hook_success","kind":"bookkeeping","owner":{"kind":"message","id":"795af0ed-6de6-4a64-a46d-b1c785197c2c"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[35,47,{"tid":1,"ts":639312740117630000,"event":{"type":"agent/context","uuid":"7373e85f-d12e-4f91-9559-f87ccd511cb6","category":"hook_additional_context","kind":"model_context","model_text":["<system-reminder>\nSessionStart hook additional context: PROBE_START\n</system-reminder>"],"owner":{"kind":"message","id":"795af0ed-6de6-4a64-a46d-b1c785197c2c"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[39,51,{"tid":1,"ts":639312740118330000,"event":{"type":"agent/context","uuid":"5fab2848-13a9-4b43-a40a-0b044d3d3dca","category":"total_tokens_reminder","kind":"model_context","model_text":["<system-reminder>\n<total_tokens>15000000 tokens left</total_tokens>\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000003"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[40,52,{"tid":1,"ts":639312740118380000,"event":{"type":"agent/context","uuid":"a9f111a5-aff7-41c4-8bbf-de859f02bd37","category":"hook_additional_context","kind":"model_context","model_text":["<system-reminder>\nUserPromptSubmit hook additional context: PROBE_SUBMIT_JSON\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000003"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[41,53,{"tid":1,"ts":639312740118390000,"event":{"type":"agent/context","uuid":"0c1738fe-d8e3-44fc-ae73-ff6d5949603c","category":"hook_success","kind":"model_context","model_text":["<system-reminder>\nUserPromptSubmit hook success: PROBE_SUBMIT_PLAIN\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000003"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[42,54,{"tid":1,"ts":639312740118460000,"event":{"type":"agent/context","uuid":"7a34ec2b-ea6d-409e-879f-36cbf34b63ca","category":"instructions","kind":"model_context","model_text":["<system-reminder>\nCodebase and user instructions are shown below. Be sure to adhere to these instructions. IMPORTANT: These instructions OVERRIDE any default behavior and you MUST follow them exactly as written.\n\nContents of /mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49885/compact-manual/project/CLAUDE.md (project instructions, checked into the codebase):\n\nPROBE_MEMORY_MARKER\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000003"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[43,55,{"tid":1,"ts":639312740118460000,"event":{"type":"agent/context","uuid":"0ef22fff-cb2b-4d53-95a9-2f55173678ed","category":"session_context","kind":"bookkeeping","owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000003"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[44,56,{"tid":1,"ts":639312740118460000,"event":{"type":"agent/context","uuid":"7e096fa2-769d-4a06-87f9-c01d1ad075fa","category":"date","kind":"model_context","model_text":["<system-reminder>\nToday's date is 2026-11-26.\n</system-reminder>"],"owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000003"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[45,57,{"tid":1,"ts":639312740118480000,"event":{"type":"agent/context","uuid":"200b37a9-875b-4fe9-b7f5-8ec10c7d427d","category":"prompt_snapshot","kind":"bookkeeping","owner":{"kind":"message","id":"00000000-0000-0000-0000-000000000003"},"setup_anchor":"6bba4846-a14c-4df9-bc55-ccabfb88fabf"}}],
		[48,65,{"tid":1,"ts":639312740119100000,"event":{"type":"agent/context","uuid":"5e703d3a-f482-473d-91c4-b018a91d0ff4","category":"prompt_snapshot","kind":"bookkeeping","owner":{"kind":"message","id":"msg_mock_00004"}}}]
	]
JSON", "[]",
		"2AB6A3CB82C99F74CE217AFD9B2385A1D57FC466D41E49638407495D657D0F18");

	enum prompt = `{"type":"user","uuid":"p","message":{"content":"prompt"}}`;
	enum attachment = `{"type":"attachment","uuid":"at","parentUuid":"p","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-25T15:44:37.685Z","content":"steer"}`;
	enum removal = `{"type":"queue-operation","operation":"remove","timestamp":"2026-11-25T15:44:37.685Z","reason":"absorbed_mid_turn","commandUuid":"00000000-0000-4000-8000-000000000001","content":"steer"}`;
	enum malformed = `{"type":"attachment","uuid":"at","parentUuid":"p","attachment":{"type":"hook_success"}}`;
	enum uuidless = `{"type":"attachment","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum numeric = `{"type":"user","uuid":42,"message":{"content":"numeric"}}`;
	enum promptDisplay = q"JSON
	[
		[1,{"tid":1,"ts":0,"event":{"type":"item/started","item_id":"cc-user-msg","item_type":"user_message","content":[{"type":"text","text":"prompt"}],"uuid":"p","history_boundary":{"anchor":"p","kind":"user","checkpoint_uuid":"p"}}}]
	]
JSON";

	checkReplay("duplicate prompt and legacy remove",
		prompt ~ "\n\n" ~ prompt ~ "\n" ~ enqueue ~ "\n" ~ removal ~ "\n" ~ removal ~ "\n",
		"[]", q"JSON
	[
		[1,{"tid":1,"ts":0,"event":{"type":"item/started","item_id":"cc-user-msg","item_type":"user_message","content":[{"type":"text","text":"prompt"}],"uuid":"p","history_boundary":{"anchor":"p","kind":"user","checkpoint_uuid":"p"}}}],
		[4,{"tid":1,"ts":0,"event":{"type":"item/started","item_id":"synthetic-user","item_type":"user_message","content":[{"type":"text","text":"steer"}],"pending":true,"uuid":"enqueue-4","history_boundary":{"anchor":"enqueue-4","kind":"provisional_user"}}}],
		[0,{"tid":1,"ts":0,"event":{"type":"user_message/consumed","uuid":"enqueue-4","consumed_as":"steering","native_uuid":"00000000-0000-4000-8000-000000000001"}}]
	]
JSON");
	checkReplay("repeated attachment", prompt ~ "\n" ~ attachment ~ "\n" ~ attachment ~ "\n",
		q"JSON
	[
		[1,2,{"tid":1,"ts":639312182776850000,"event":{"type":"agent/context","uuid":"at","category":"hook_success","kind":"bookkeeping","owner":{"kind":"message","id":"p"},"setup_anchor":"p"}}],
		[2,3,{"tid":1,"ts":0,"event":{"type":"agent/unrecognized","reason":"Claude context parse error: duplicate Claude attachment uuid: at"}}]
	]
JSON", promptDisplay);
	checkReplay("malformed then valid attachment", prompt ~ "\n" ~ malformed ~ "\n" ~ attachment ~ "\n",
		q"JSON
	[
		[1,2,{"tid":1,"ts":0,"event":{"type":"agent/unrecognized","reason":"Claude context parse error: attachment requires a timestamp"}}],
		[2,3,{"tid":1,"ts":639312182776850000,"event":{"type":"agent/context","uuid":"at","category":"hook_success","kind":"bookkeeping","owner":{"kind":"message","id":"p"},"setup_anchor":"p"}}]
	]
JSON", promptDisplay);
	checkReplay("valid then malformed attachment", prompt ~ "\n" ~ attachment ~ "\n" ~ malformed ~ "\n",
		q"JSON
	[
		[1,2,{"tid":1,"ts":639312182776850000,"event":{"type":"agent/context","uuid":"at","category":"hook_success","kind":"bookkeeping","owner":{"kind":"message","id":"p"},"setup_anchor":"p"}}],
		[2,3,{"tid":1,"ts":0,"event":{"type":"agent/unrecognized","reason":"Claude context parse error: attachment requires a timestamp"}}]
	]
JSON", promptDisplay);
	checkReplay("UUID-less malformed attachment", prompt ~ "\n" ~ uuidless ~ "\n",
		q"JSON
	[
		[1,2,{"tid":1,"ts":0,"event":{"type":"agent/unrecognized","reason":"Claude context parse error: attachment requires a non-empty string uuid"}}]
	]
JSON", promptDisplay);
	// F assigns a fallback line boundary to a non-string user UUID.
	checkReplay("numeric user UUID", numeric ~ "\n", "[]",
		q"JSON
	[
		[1,{"tid":1,"ts":0,"event":{"type":"item/started","item_id":"cc-user-msg","item_type":"user_message","content":[{"type":"text","text":"numeric"}],"history_boundary":{"anchor":"line:1","kind":"user"}}}]
	]
JSON");
}

@("Rebuilding visible turn anchors reads the primary raw only for fallback checkpoint UUIDs")
unittest
{
	import cydo.domain.tasks.model : historyStoreRawReads;

	auto fixture = loadedReplayFixture();
	fixture.pipeline.host_.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	enum wrapper = `{"type":"user","uuid":"outer","cydo_primary":{"type":"user","uuid":"primary"}}`;
	enum queued = `{"type":"item/started","item_type":"user_message","uuid":"enqueue-live"}`;
	fixture.pipeline.appendAndBroadcastTaskEvent(fixture.tid, TranslatedEvent(queued, wrapper));
	assert(fixture.task.visibleTurnAnchors.checkpointUuidForAnchor("enqueue-live") == "outer");

	void appendStored(string event, string raw)
	{
		auto envelope = toJson(TaskEventEnvelope(fixture.tid, 0, JSONFragment(event))).representation;
		fixture.task.history.appendLive(Data(envelope), raw);
	}

	appendStored(`{"type":"item/started","item_type":"tool_use","uuid":"tool"}`, "invalid JSON");
	appendStored(`{"type":"item/started","item_type":"user_message","uuid":"enqueue-meta","is_meta":true}`, wrapper);
	appendStored(`{"type":"item/started","item_type":"user_message","uuid":"enqueue-pending","pending":true}`, wrapper);
	appendStored(`{"type":"item/started","item_type":"user_message","uuid":"user-1"}`, wrapper);
	appendStored(`{"type":"turn/stop","uuid":"stop-1"}`, null);
	appendStored(`{"type":"turn/delta","uuid":"delta-1"}`, wrapper);
	appendStored(`{"type":"turn/result"}`, null);
	auto steeringSeq = fixture.task.history.length;
	appendStored(`{"type":"item/started","item_type":"user_message","is_steering":true}`, wrapper);

	const readsBefore = historyStoreRawReads;
	fixture.pipeline.rebuildVisibleTurnAnchors(fixture.tid);
	assert(historyStoreRawReads - readsBefore == 2,
		"Rebuild must read rawAt once per fallback candidate");
	assert(fixture.task.visibleTurnAnchors.resolvedVisibleAnchors() == ["enqueue-live", "user-1", "stop-1", "delta-1"]);
	assert(fixture.task.visibleTurnAnchors.checkpointUuidForAnchor("user-1") == "user-1");
	assert(fixture.task.visibleTurnAnchors.checkpointUuidForAnchor("enqueue-live") == "primary",
		"Rebuild must use the wrapped primary checkpoint UUID");
	assert(fixture.task.visibleTurnAnchors.pendingVisibleTurnSeqs() == [steeringSeq]);
	assert(fixture.task.visibleTurnAnchors.resolveVisibleTurnAnchor(steeringSeq, "steering-1"));
	assert(fixture.task.visibleTurnAnchors.checkpointUuidForAnchor("steering-1") == "primary");
}

@("Malformed native user rows preserve the enqueue anchor without a checkpoint UUID")
unittest
{
	enum tid = 1;
	enum queued = `{"type":"item/started","item_type":"user_message","uuid":"enqueue-1"}`;
	enum nativeUser = `{"type":"user","uuid":"native-user","message":{"role":"user","content":"hello"}}`;

	foreach (line; ["", `"user"`, nativeUser ~ " garbage", nativeUser])
	{
		auto td = TaskData(tid, "local", "/tmp");
		td.history.reset(Watermark.none());
		HistoryEventPipelineHost host;
		host.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
		host.getTask = (int t) => t == tid ? &td : null;
		auto pipeline = new HistoryEventPipeline(host);

		pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(queued, line));
		assert(td.visibleTurnAnchors.resolvedEnqueueAnchors() == ["enqueue-1"], line);
		assert(td.visibleTurnAnchors.checkpointUuidForAnchor("enqueue-1") == (line == nativeUser ? "native-user" : ""), line);
	}
}

@("User anchors use the top-level fields of an escaped item/started event")
unittest
{
	enum tid = 1;
	auto td = TaskData(tid, "local", "/tmp");
	td.history.reset(Watermark.none());
	HistoryEventPipelineHost host;
	host.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	host.getTask = (int t) => t == tid ? &td : null;
	auto pipeline = new HistoryEventPipeline(host);

	enum event = `{"input":{"type":"turn/stop","item_type":"tool_use","uuid":"decoy","is_meta":true,"pending":true},`
		~ `"item_type":"user_message","uuid":"user-1","type":"item\/started"}`;
	pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(event, null));

	assert(td.visibleTurnAnchors.checkpointUuidForAnchor("user-1") == "user-1");
	assert(td.visibleTurnAnchors.checkpointUuidForAnchor("decoy").length == 0);
}

@("Turn anchors use the top-level type despite nested tool input decoys")
unittest
{
	enum tid = 1;
	auto td = TaskData(tid, "local", "/tmp");
	td.history.reset(Watermark.none());
	HistoryEventPipelineHost host;
	host.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	host.getTask = (int t) => t == tid ? &td : null;
	auto pipeline = new HistoryEventPipeline(host);

	enum stop = `{"input":{"type":"item/started","item_type":"user_message","uuid":"decoy"},`
		~ `"uuid":"stop-1","type":"turn\/stop"}`;
	enum delta = `{"input":{"type":"turn/stop","uuid":"decoy"},`
		~ `"uuid":"delta-1","type":"turn\/delta"}`;
	foreach (seq, event; [stop, delta])
	{
		auto uuid = ["stop-1", "delta-1"][seq];
		pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(event, null));
		assert(td.visibleTurnAnchors.checkpointUuidForAnchor(uuid) == uuid, event);
		assert(td.visibleTurnAnchors.checkpointUuidForAnchor("decoy").length == 0, event);
	}

	// A top-level UUID makes an incorrectly classified tool event observable.
	foreach (input; [
		`{"type":"item/started","item_type":"user_message"}`,
		`{"type":"turn/stop"}`,
		`{"type":"turn/delta"}`,
	])
	{
		auto tool = `{"uuid":"tool","item_type":"tool_use","input":` ~ input ~ `,"type":"item/started"}`;
		pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(tool, null));
		assert(td.visibleTurnAnchors.checkpointUuidForAnchor("tool").length == 0, tool);
	}
}

@("Session status caching uses the outer status and rejects truncation")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	enum tid = 1;
	auto td = TaskData(tid, "local", "/tmp");
	td.history.reset(Watermark.none());
	HistoryEventPipelineHost host;
	host.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	host.getTask = (int t) => t == tid ? &td : null;
	auto pipeline = new HistoryEventPipeline(host);
	enum status = `{"status":"Ready","type":"session\/status"}`;
	pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(status, null, AbsTime(1)));
	assert(td.lastSessionStatus == status);
	pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(
		`{"item_type":"tool_use","status":"observable if misclassified","input":{"type":"session/status","status":"decoy"},"type":"item/started"}`, null));
	assert(td.lastSessionStatus == status);
	assertThrown!AssertError(pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(
		`{"type":"session/status","status":"Ready"`, null)));
}

@("Turn anchor registration rejects a truncated translated event")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	enum tid = 1;
	auto td = TaskData(tid, "local", "/tmp");
	td.history.reset(Watermark.none());
	HistoryEventPipelineHost host;
	host.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	host.getTask = (int t) => t == tid ? &td : null;
	auto pipeline = new HistoryEventPipeline(host);
	foreach (bad; [`{"type":"turn/stop","uuid":"stop-1"`, `{"type":"item/delta"`])
		assertThrown!AssertError(pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(bad, null)));
	assertThrown!AssertError(HistoryEventPipeline.filterTransientStatusEvents(
		[TranslatedEvent(`{"type":"session/status"`, null)]));
}

@("Snapshot boundary collection skips unconfirmed user rows")
unittest
{
	import cydo.domain.tasks.model : HistoryStore;

	HistoryStore history;
	history.reset(Watermark.none());
	history.appendLive(Data(`{"tid":1,"unconfirmedUserEvent":{"type":"item/started","item_type":"user_message","pending":true}}`), null);
	history.appendLive(Data(`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"user_message","history_boundary":{"anchor":"before:t1","kind":"user"}}}`), null);

	HistorySnapshotBoundary entry;
	HistorySnapshot snapshot;
	HistoryEventPipeline.collectSnapshotBoundaries(snapshot, history);
	assert(snapshot.find("before:t1", entry));
	assert(entry.boundary == HistoryBoundary("before:t1", HistoryBoundaryKind.user));
	assert(entry.opensConversation);
}

@("Replaying a boundary leaves an unconfirmed user row intact")
unittest
{
	import cydo.agent.contract : PersistedHistoryBoundary;

	auto fixture = loadedReplayFixture();
	fixture.pipeline.appendUnconfirmedUserMessage(fixture.tid,
		[ContentBlock("text", "provisional")], null, null, "nonce");
	auto envelope = fixture.task.history.lastEventContents().idup;
	auto candidate = PersistedHistoryBoundary("before:t1", PersistedHistoryBoundaryKind.user);

	fixture.pipeline.replayHistoryBoundary(&fixture.task, 0, candidate, AgentDriver.codex);

	assert(fixture.task.history.length == 1);
	assert(fixture.task.history.lastEventContents() == envelope);
}

@("Claude queue acknowledgement publishes a raw-backed receipt for the existing row")
unittest
{
	import cydo.domain.storage.persistence : noSourceLine;
	import cydo.protocol : SequencedUserReceipt;

	auto fixture = loadedReplayFixture();
	auto task = &fixture.task;
	auto pipeline = fixture.pipeline;
	enum raw = `{"type":"command_lifecycle","command_uuid":"u","state":"queued"}`;
	pipeline.whenHistoryLoaded(fixture.tid, () {});
	task.history.configureDriver("claude");
	task.reserveNativeSubmission("u", true, task.history.generation, "n");
	task.recordNativeStdinEnqueueRequested("u", task.history.generation);
	pipeline.appendUnconfirmedUserMessage(fixture.tid, [ContentBlock("text", "prompt")],
		null, null, "n", "u", "n");
	assert(fixture.sent.length == 1);
	auto receipt = jsonParse!SequencedUserReceipt(fixture.sent[0]);
	auto pending = task.pendingSubmissions[].dup;
	assert(pending == [PendingSubmission("prompt", "u")]);

	pipeline.appendHarnessAcknowledgement(fixture.tid, "u", raw);
	assert(fixture.sent.length == 2);
	auto ack = jsonParse!SequencedUserReceipt(fixture.sent[1]);
	assert(ack.agent_acked && ack.native_uuid == "u" && ack.correlation_id == "n");
	assert(ack.browser_nonce is null && ack.base.json == toJson(receipt.seq));
	@JSONPartial static struct ReceiptPayload
	{
		string type;
		string item_type;
		bool pending;
		@JSONOptional ContentBlock[] content;
		@JSONOptional string text;
	}
	auto event = jsonParse!ReceiptPayload(ack.unconfirmedUserEvent.json);
	assert(event.type == "item/started" && event.item_type == "user_message" && event.pending);
	assert(event.content.length == 0 && event.text.length == 0);
	assert(task.pendingSubmissions[] == pending);
	assert(task.history.rawAt(ack.seq) == raw);
	assert(task.history.sourceLineAt(ack.seq) == noSourceLine);

	pipeline.rebuildVisibleTurnAnchors(fixture.tid);
	assert(task.visibleTurnAnchors.length == 0);

	pipeline.appendHarnessAcknowledgement(fixture.tid, "unknown",
		`{"type":"command_lifecycle","command_uuid":"unknown","state":"queued"}`);
	assert(fixture.sent.length == 2 && task.history.length == 2);
}

@("Attaching a turn boundary rejects a malformed buffered envelope before installation")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto fixture = new DriverHistoryPipelineFixture;
	assert(fixture.task.history.appendLive(Data(`{"tid":1,"ts":0}`), null) == size_t.max);
	fixture.task.history.appendLive(Data(`{"tid":1,"ts":0,"event":{"type":"turn/result","subtype":"success"}}`), null);
	assertThrown!AssertError(fixture.pipeline.attachTurnBoundary(fixture.tid, &fixture.task,
		HistoryBoundary("through:turn", HistoryBoundaryKind.agent_turn)));
}

@("A tool start with a large integer remains separate from its delta")
unittest
{
	enum start = `{"type":"item/started","item_type":"tool_use","item_id":"x",`
		~ `"input":{"n":18446744073709551616}}`;
	enum delta = `{"type":"item/delta","delta_type":"input_json_delta","item_id":"x","content":"{}"}`;
	auto f = new DriverHistoryPipelineFixture;
	f.pipeline.whenHistoryLoaded(f.tid, () {});
	finishEnrichmentHistoryRead(f, []);
	f.pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(start, null));
	f.pipeline.appendAndBroadcastTaskEvent(f.tid, TranslatedEvent(delta, null));

	assert(f.task.history.length == 2);
	assert(historyEvent(f.task.history[0]) == start);
	assert(historyEvent(f.task.history[1]) == delta);
}

@("Live history append uses one translated parse for status, deltas, anchors and results")
unittest
{
	import cydo.protocol : translatedEventParses;
	enum tid = 1;
	auto td = TaskData(tid, "local", "/tmp");
	td.history.reset(Watermark.none());
	HistoryEventPipelineHost host;
	host.getTask = (int) => &td;
	host.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	auto pipeline = new HistoryEventPipeline(host);
	void append(string json, string raw = null)
	{
		auto before = translatedEventParses;
		pipeline.appendAndBroadcastTaskEvent(tid, TranslatedEvent(json, raw));
		assert(translatedEventParses == before + 1, json);
	}
	enum status = `{"type":"session/status","status":"Ready"}`;
	append(status);
	assert(td.lastSessionStatus == status);
	append(`{"type":"session/status","status":" "}`);
	assert(td.lastSessionStatus.length == 0);
	append(`{"type":"item/delta","item_id":"x","content":"first"}`);
	append(`{"type":"item/delta","item_id":"x","content":" second"}`);
	assert(td.history.length == 1);
	auto stored = jsonParse!TaskEventEnvelope(td.history.lastEventContents());
	@JSONPartial static struct Delta { string content; }
	assert(jsonParse!Delta(stored.event.json).content == "first second");
	append(`{"type":"item/started","item_type":"user_message","uuid":"enqueue-1"}`,
		`{"type":"user","uuid":"native"}`);
	assert(td.visibleTurnAnchors.checkpointUuidForAnchor("enqueue-1") == "native");
	append(`{"type":"turn/result"}`);
	assert(td.history.length == 3);
}

@("Boundary replay parses a matching task envelope once")
unittest
{
	import cydo.domain.tasks.model : taskEnvelopeParses;
	auto fixture = loadedReplayFixture();
	enum event = `{"tid":1,"ts":0,"event":{"type":"turn/stop","uuid":"turn"}}`;
	fixture.task.history.appendLive(Data(event), null);
	auto candidate = PersistedHistoryBoundary("turn", PersistedHistoryBoundaryKind.agent_turn);
	auto before = taskEnvelopeParses;
	fixture.pipeline.replayHistoryBoundary(&fixture.task, 0, candidate, AgentDriver.claude);
	assert(taskEnvelopeParses == before + 1);
	assert(historyEvent(fixture.task.history[0]).canFind(`"history_boundary"`));
}

@("Turn boundary attachment parses each walked envelope once")
unittest
{
	import cydo.domain.tasks.model : taskEnvelopeParses;
	foreach (watermark; [Watermark.none(), Watermark.driverServed()])
	{
		auto fixture = new DriverHistoryPipelineFixture;
		fixture.task.history.reset(watermark);
		fixture.pipeline.host_.broadcastHistoryOperations = (int) {};
		foreach (event; [
			`{"tid":1,"ts":0,"event":{"type":"turn/stop","uuid":"turn"}}`,
			`{"tid":1,"ts":0,"event":{"type":"item/completed","item_id":"item"}}`,
			`{"tid":1,"ts":0,"event":{"type":"turn/result"}}`,
		])
			fixture.task.history.appendLive(Data(event), null);

		auto boundary = HistoryBoundary("through:turn", HistoryBoundaryKind.agent_turn);
		auto before = taskEnvelopeParses;
		fixture.pipeline.attachTurnBoundary(fixture.tid, &fixture.task, boundary);
		assert(taskEnvelopeParses == before + 2);
		if (!fixture.task.history.isLoaded)
			fixture.task.history.amendPending((ref Data row) {
				if (historyEvent(row).canFind(`"type":"turn/stop"`))
				{
					assert(historyEvent(row).canFind(`"history_boundary"`));
					return true;
				}
				return false;
			});
		else
			assert(historyEvent(fixture.task.history[0]).canFind(`"history_boundary"`));
	}
}
@("Claude replay reports an unrecorded rewind leaf on its physical line")
unittest
{
	import std.file : getSize, mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum tid = 1;
	enum sessionId = "unrecorded-rewind-leaf";
	auto scratch = TestDir("hp");
	auto dir = scratch.path;

	auto path = buildPath(dir, sessionId ~ ".jsonl");
	write(path, `{"type":"user","uuid":"prompt","message":{"content":"hello"}}` ~ "\n"
		~ `{"type":"last-prompt","leafUuid":"missing","rewound":true}` ~ "\n");
	auto task = TaskData(tid, "local", dir);
	task.agentName = "claude";
	task.agentSessionId = sessionId;
	task.history.reset(Watermark.atBytes(getSize(path)));

	auto agent = new ClaudeCodeAgent;
	auto profile = NativeHistoryProfile(agent.driver, dir);
	import cydo.workflow.history.jsonl_tracker : JsonlTracker;
	JsonlTracker tracker;
	tracker.historyGeneration = (int) => task.history.generation;
	HistoryEventPipelineHost host;
	host.latchClaudeHistoryRejection = &tracker.latchClaudeHistoryRejection;
	host.sendToSubscribed = (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {};
	host.getTask = (int t) => t == tid ? &task : null;
	host.resolveTaskHistory = (int t) => TaskHistoryResolution.access(
		HistoryAccess(agent, profile, sessionId, path));
	host.injectAgentNameIntoSessionInit = (string translated, string) => translated;
	@JSONPartial static struct Diagnostic { string type, subject, body; }
	host.makeTaskDiagnosticEventJson = (string subject, string body) =>
		toJson(Diagnostic("cydo/task_diagnostic", subject, body));

	auto pipeline = new HistoryEventPipeline(host);
	bool loaded;
	pipeline.whenHistoryLoaded(tid, () { loaded = true; });
	assert(loaded && task.history.isLoaded && task.history.length == 1);
	auto envelope = jsonParse!TaskEventEnvelope(cast(string) task.history[0].toGC());
	auto diagnostic = jsonParse!Diagnostic(envelope.event.json);
	assert(envelope.tid == tid && diagnostic.type == "cydo/task_diagnostic");
	assert(diagnostic.subject == "Failed to load session history");
	assert(diagnostic.body == "Claude rewind marker names a leaf not recorded before it: missing [line 2, field leafUuid]");
	tracker.invalidateLineage(tid);
	task.history.reload(Watermark.atBytes(getSize(path)));
	pipeline.whenHistoryLoaded(tid, () {});
	assert(task.history.length == 1, "unexpected diagnostic count after reload");
	auto reloaded = jsonParse!TaskEventEnvelope(cast(string) task.history[0].toGC());
	assert(reloaded.event.json == envelope.event.json);
}

@("Claude snapshot omits malformed indexed assistant content like replay")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum tid = 1;
	auto task = TaskData(tid, "local", "/tmp");
	task.agentName = "claude";
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, "/tmp"), "session", null);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task, injectAgentNameIntoSessionInit: (string event, string) => event));
	enum row = `{"type":"assistant","uuid":"bad","apiBlockIndex":0,"message":{"id":"Bad","content":{}}}`;
	enum content = row ~ "\n";

	auto replay = agent.createHistoryReplay();
	auto events = replay.translateHistoryLine(row, 1);
	assert(events.length == 0);
	auto snapshot = pipeline.validateHistorySnapshot(tid, access, content);
	assert(snapshot.content == content && snapshot.boundaries.length == 0);
}

version (unittest)
package(cydo) struct HistoryScanCandidateCounts
{
	size_t boundaries;
	size_t conversationUsers;
}

version (unittest)
package(cydo) HistoryScanCandidateCounts assertHistoryScanCandidatesMatchParse(ref HistoryStore history)
{
	HistoryScanCandidateCounts counts;
	foreach (seq, ref const(Data) entry; history)
	{
		auto view = HistoryEventPipeline.readHistoryEnvelope(entry);
		const facts = history.factsAt(seq);
		if (view.isUnconfirmed)
		{
			assert(!facts.isConversationUser, format!"seq %s: an unconfirmed row cannot be a conversation user"(seq));
			continue;
		}
		auto event = translatedEventAs!HistoryBoundaryEvent(view.event);
		assert(facts.isConversationUser == event.isConversationUser,
			format!"seq %s: conversation-user facts disagree with the event"(seq));
		counts.conversationUsers += event.isConversationUser;
		if (event.history_boundary.anchor.length > 0)
		{
			assert(facts.mayCarryHistoryBoundary,
				format!"seq %s: a populated boundary must be eligible for a boundary scan"(seq));
			counts.boundaries++;
		}
		auto probe = translatedEventAs!(HistoryEventPipeline.AnchorProbe)(view.event);
		auto userStart = probe.type == "item/started" && probe.item_type == "user_message";
		auto turnAnchor = (probe.type == "turn/stop" || probe.type == "turn/delta") && probe.uuid.length > 0;
		auto target = ContextOrder.target(probe.type, probe.item_type, probe.item_id, probe.uuid);
		if (userStart || turnAnchor || target.id.length > 0 || probe.type == "agent/context")
			assert(HistoryEventPipeline.mayAffectHistoryIndexes(facts.kind),
				format!"seq %s: an event that affects history indexes must be eligible for a rebuild"(seq));
	}
	return counts;
}

@("Claude rewind capture snapshot boundaries match a full parse")
unittest
{
	import cydo.foundation.text.jsonl : jsonlRows;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum session = "c52ee7be-ca44-4591-927e-25814c861168";
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, "/tmp"), session, null);
	auto task = TaskData(1, "local", "/tmp");
	task.agentSessionId = session;
	task.agentName = "claude";
	HistorySnapshot snapshot;
	snapshot.content = completeJsonlPrefix(import("claude-virtual/rewind-repeat.jsonl"));
	task.history.configureDriver("claude");
	task.history.reset(Watermark.atBytes(snapshot.content.length));
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task,
		injectAgentNameIntoSessionInit: (string event, string) => event,
		normalizeKnownSystemMessageMeta: (string event, int) => event));
	assert(pipeline.loadFileHistory(task.tid, &task, TaskHistoryResolution.noSession(),
		false, null, &snapshot, access));

	// Replay eligible rows to recover the native message spans independently
	// of the snapshot's boundary list.
	int[int] firstByLastLine;
	auto replay = agent.createHistoryReplay((int first, int last) {
		firstByLastLine[last] = first;
	}, (string) {});
	int lineNum;
	foreach (row; snapshot.content.jsonlRows)
	{
		++lineNum;
		if (replayHistoryRowEligible(row, (lineNum in snapshot.ineligible) !is null, false))
			replay.translateHistoryLine(row, lineNum);
	}
	replay.finishHistoryReplay();

	assert(firstByLastLine.length > 0);
	assert(assertHistoryScanCandidatesMatchParse(task.history).boundaries == 4);
	HistoryEventPipeline.assertSnapshotBoundariesMatchParse(snapshot, task.history, firstByLastLine);
}

@("Claude ambiguity marks live prompts with and without a published boundary")
unittest
{
	import cydo.domain.tasks.model : Watermark;
	import cydo.protocol : ItemStartedEvent, EventPatchEvent;

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	enum publishedEvent = `{"type":"item/started","item_type":"user_message","item_id":"first","uuid":"live-id","history_boundary":{"anchor":"shared","kind":"user"}}`;
	enum matchedEvent = `{"type":"item/started","item_type":"user_message","item_id":"second"}`;
	enum unmatchedEvent = `{"type":"item/started","item_type":"user_message","item_id":"third","uuid":"shared"}`;
	enum uniqueEvent = `{"type":"item/started","item_type":"user_message","item_id":"fourth","uuid":"shared","history_boundary":{"anchor":"unique","kind":"user"}}`;
	enum staleEvent = `{"type":"item/started","item_type":"user_message","item_id":"fifth","uuid":"shared","native_uuid_ambiguous":true}`;
	foreach (event; [publishedEvent, matchedEvent, unmatchedEvent, uniqueEvent, staleEvent])
		task.history.appendLive(Data(toJson(TaskEventEnvelope(1, 123, JSONFragment(event))).representation), null);
	assert(assertHistoryScanCandidatesMatchParse(task.history).conversationUsers == 5);
	string[] replacements;
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task,
		sendToSubscribed: (int, Data message, Nullable!ulong generation, scope void delegate() onEnqueued) { replacements ~= cast(string) message.toGC(); },
		broadcastHistoryOperations: (int) {},
	));
	pipeline.withholdAmbiguousClaudePrompts(1, ["shared"]);
	pipeline.withholdClaudePromptBoundary(1, 1);
	pipeline.withholdAmbiguousClaudePrompts(1, ["shared"]);
	pipeline.withholdClaudePromptBoundary(1, 1);
	assert(replacements.length == 2);
	foreach (seq; [2, 3])
	{
		auto view = jsonParse!TaskEventEnvelope(cast(string) task.history[seq].toGC());
		auto prompt = jsonParse!ItemStartedEvent(view.event.json);
		assert(!prompt.native_uuid_ambiguous);
		assert(prompt.history_boundary.anchor == (seq == 3 ? "unique" : ""));
	}
	pipeline.backfillHistoryBoundary(1, 4, HistoryBoundary("unique-second", HistoryBoundaryKind.user));
	assert(replacements.length == 3);
	foreach (i, seq; [0, 1, 4])
	{
		auto frame = jsonParse!TaskEventSeqEnvelope(replacements[i]);
		assert(frame.tid == 1 && frame.seq == 5 + i && jsonParse!int(frame.base.json) == seq);
		auto patch = jsonParse!EventPatchEvent(frame.event.json);
		assert(patch.type == "cydo/event_patch" && patch.native_uuid_ambiguous == (seq != 4));
		if (seq == 4)
			assert(patch.boundary.get == HistoryBoundary("unique-second", HistoryBoundaryKind.user));
		else
			assert(patch.boundary.isNull);
		auto folded = jsonParse!ItemStartedEvent(HistoryEventPipeline.readHistoryEnvelope(task.history[seq]).event);
		assert(folded.native_uuid_ambiguous == patch.native_uuid_ambiguous);
		assert(folded.history_boundary.anchor == (patch.boundary.isNull ? "" : patch.boundary.get.anchor));
	}
}

@("A loaded Codex prefix survives attachment and the next observed live turn")
unittest
{
	auto f = new DriverHistoryPipelineFixture(true);
	auto pipeline = f.pipeline;
	pipeline.host_.resourceFeedActivity = (int) {};
	pipeline.host_.resourceHistoryInvalidated = (int, Client[], TaskReloadReason, string) {
		assert(0, "A loaded prefix must survive attachment and an observed run");
	};
	pipeline.whenHistoryLoaded(f.tid, () {});
	f.reads[0].fulfill(DriverHistory([TranslatedEvent(
		`{"type":"turn/stop","uuid":"earlier"}`, "durable prefix")]));
	drainNextTicks();

	pipeline.resourceRouteAttached(f.tid);
	pipeline.appendLive(f.tid, TranslatedEvent(`{"type":"turn/stop","uuid":"next"}`, "live turn"));
	pipeline.host_.broadcastHistoryOperations = (int) {};
	auto result = TranslatedEvent(`{"type":"turn/result","subtype":"success"}`, "live completion");
	result.turnBoundary = HistoryBoundary("through:next", HistoryBoundaryKind.agent_turn);
	pipeline.appendLive(f.tid, result);
	bool reopened;
	pipeline.whenHistoryLoaded(f.tid, () {
		reopened = true;
		assert(f.task.history.length == 4);
		assert(f.task.history.rawAt(0) == "durable prefix");
		assert(f.task.history.rawAt(1) == "live turn");
		auto stop = jsonParse!HistoryBoundaryEvent(historyEvent(f.task.history[1]));
		assert(stop.history_boundary == result.turnBoundary);
		auto patch = jsonParse!EventPatchEvent(historyEvent(f.task.history[3]));
		assert(patch.type == "cydo/event_patch" && patch.boundary.get == result.turnBoundary);
		assert(f.task.history.baseAt(3).primary == 1);
	});
	assert(reopened && f.reads.length == 1 && f.task.history.isLoaded && f.task.history.length == 4);
}

@("The first terminal report for an unseen Codex turn reloads history once")
unittest
{
	auto f = new DriverHistoryPipelineFixture(true);
	auto pipeline = f.pipeline;
	int reloads;
	pipeline.host_.resourceHistoryInvalidated = (int tid, Client[], TaskReloadReason, string) {
		assert(tid == f.tid);
		reloads++;
		pipeline.whenHistoryLoaded(tid, () {});
	};
	pipeline.whenHistoryLoaded(f.tid, () {});
	f.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();

	pipeline.resourceHistoryStale(f.tid);
	assert(reloads == 1 && f.reads.length == 2);
	f.reads[1].fulfill(DriverHistory([TranslatedEvent(
		`{"type":"turn/stop","uuid":"missed"}`, "replayed turn")]));
	drainNextTicks();
	assert(reloads == 1 && f.reads.length == 2 && f.task.history.length == 1);
	assert(f.task.history.rawAt(0) == "replayed turn");
}

@("Attaching a Codex route invalidates a loaded provisional prefix")
unittest
{
	auto f = new DriverHistoryPipelineFixture(true);
	auto pipeline = f.pipeline;
	int resets;
	pipeline.host_.resourceHistoryInvalidated = (int tid, Client[], TaskReloadReason, string) {
		assert(tid == f.tid);
		resets++;
		pipeline.whenHistoryLoaded(tid, () {});
	};
	pipeline.whenHistoryLoaded(f.tid, () {});
	f.reads[0].fulfill(DriverHistory(recheckResource: true));
	drainNextTicks();
	assert(f.task.history.needsResourceRecheck);

	pipeline.resourceRouteAttached(f.tid);
	assert(resets == 1 && f.reads.length == 2);
	f.reads[1].fulfill(DriverHistory.init);
	drainNextTicks();
	assert(f.task.history.isLoaded && !f.task.history.needsResourceRecheck);
}

@("Attaching during a route-less Codex read preserves buffered live turns")
unittest
{
	auto f = new DriverHistoryPipelineFixture(true);
	auto pipeline = f.pipeline;
	pipeline.host_.resourceFeedActivity = (int) {};
	int replies;
	pipeline.whenHistoryLoaded(f.tid, () {
		replies++;
		assert(f.task.history.length == 2);
		assert(f.task.history.rawAt(0) == "fresh prefix");
		assert(f.task.history.rawAt(1) == "live turn");
	});
	assert(f.reads.length == 1);

	pipeline.resourceRouteAttached(f.tid);
	pipeline.appendLive(f.tid, TranslatedEvent(`{"type":"turn/stop","uuid":"next"}`, "live turn"));
	f.reads[0].fulfill(DriverHistory(recheckResource: true));
	drainNextTicks();
	assert(replies == 0 && f.reads.length == 2);
	f.reads[1].fulfill(DriverHistory([TranslatedEvent(
		`{"type":"turn/stop","uuid":"earlier"}`, "fresh prefix")]));
	drainNextTicks();
	assert(replies == 1 && f.task.history.isLoaded && !f.task.history.needsResourceRecheck);
}

@("A Copilot run stamps the root stop under a deferred history load")
unittest
{
	import cydo.protocol : TurnStopEvent;

	auto fixture = new DriverHistoryPipelineFixture;
	fixture.pipeline.appendAndBroadcastTaskEvent(fixture.tid,
		TranslatedEvent(`{"type":"turn/stop","uuid":"root-reply"}`, null));
	fixture.pipeline.appendAndBroadcastTaskEvent(fixture.tid,
		TranslatedEvent(`{"type":"turn/stop","parent_tool_use_id":"tool"}`, null));
	auto result = TranslatedEvent(`{"type":"turn/result","subtype":"success"}`, null);
	result.turnBoundary = HistoryBoundary("through:run-end", HistoryBoundaryKind.agent_turn);
	fixture.pipeline.appendAndBroadcastTaskEvent(fixture.tid, result);
	assert(!fixture.task.history.isLoaded && fixture.sent.length == 0);

	fixture.pipeline.whenHistoryLoaded(fixture.tid, () {});
	finishEnrichmentHistoryRead(fixture, []);
	auto root = jsonParse!TurnStopEvent(historyEvent(fixture.task.history[0]));
	auto nested = jsonParse!TurnStopEvent(historyEvent(fixture.task.history[1]));
	assert(root.uuid == "root-reply" && root.history_boundary == result.turnBoundary);
	assert(nested.parent_tool_use_id == "tool" && !nested.history_boundary.anchor.length);
}

@("HistoryQueue clears dequeued entries from its backing array while paused on a later load")
unittest
{
	auto f = new DriverHistoryPipelineFixture;
	int ran;
	f.pipeline.whenHistoryLoaded(f.tid, () {
		ran++;
		f.task.history.reset(Watermark.driverServed());
	});
	f.pipeline.whenHistoryLoaded(f.tid, () { ran++; });
	auto backing = f.pipeline.historyQueues_[f.tid].pending[];
	assert(backing.length == 2 && backing[0].continuation !is null && backing[1].continuation !is null);

	f.reads[0].fulfill(DriverHistory.init);
	drainNextTicks();

	assert(ran == 1 && f.reads.length == 2);
	assert(f.pipeline.historyQueues_[f.tid].pending.length == 1);
	assert(backing[0] == typeof(backing[0]).init);
}

@("Boundary patch suffix folds to the same stored events")
unittest
{
	import cydo.domain.tasks.model : Watermark;

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	enum user = `{"type":"item/started","item_type":"user_message","item_id":"user","history_boundary":{"anchor":"old","kind":"user"}}`;
	enum stop = `{"type":"turn/stop","uuid":"turn"}`;
	string[] prefix = [user, stop];
	foreach (event; prefix)
		task.history.appendLive(Data(toJson(TaskEventEnvelope(1, 123, JSONFragment(event))).representation), null);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task,
		sendToSubscribed: (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {},
		broadcastHistoryOperations: (int) {},
	));
	pipeline.withholdClaudePromptBoundary(1, 0);
	pipeline.backfillHistoryBoundary(1, 0, HistoryBoundary("new", HistoryBoundaryKind.user));
	task.history.appendLive(Data(`{"tid":1,"ts":123,"event":{"type":"turn/result"}}`), null);
	pipeline.attachTurnBoundary(1, &task, HistoryBoundary("end", HistoryBoundaryKind.agent_turn));
	assert(task.history.length == 6);

	foreach (seq; [2, 3, 5])
	{
		auto target = task.history.baseAt(seq).primary;
		auto patch = jsonParse!EventPatchEvent(HistoryEventPipeline.readHistoryEnvelope(task.history[seq]).event);
		JSONFragment apply(string event)
		{
			auto probe = translatedEventAs!HistoryBoundaryEvent(event);
			return patch.native_uuid_ambiguous
				? HistoryEventPipeline.markAmbiguousClaudePrompt(event, probe)
				: HistoryEventPipeline.validatedHistoryBoundary(event, probe, patch.boundary.get);
		}
		prefix[target] = apply(prefix[target]).json.idup;
		assert(apply(prefix[target]).json is null);
	}
	foreach (seq, event; prefix)
		assert(HistoryEventPipeline.readHistoryEnvelope(task.history[seq]).event == event);
}

@("Boundary patch rows count toward the replay window without anchoring it")
unittest
{
	import cydo.domain.tasks.model : Watermark, HistoryStore;

	HistoryStore history;
	history.reset(Watermark.none());
	history.appendLive(Data(`{"tid":1,"ts":0,"event":{"type":"session/init"}}`), null);
	history.appendLive(Data(`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"user_message"}}`), null);
	history.appendEventPatch(
		Data(`{"tid":1,"ts":0,"event":{"type":"cydo/event_patch","boundary":null,"native_uuid_ambiguous":true}}`), 1);
	history.appendLive(Data(`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"user_message"}}`), null);
	auto latest = selectReplayWindow(history, 2, 0);
	assert(latest.start == 3 && latest.context == [0]);
	auto earlier = selectReplayWindow(history, 2, 3);
	assert(earlier.start == 1 && earlier.context == [0]);
}

@("Merging adjacent streaming deltas preserves the first event outside content")
unittest
{
	import cydo.domain.tasks.model : Watermark;
	import std.exception : collectException;

	enum prefix = `{ "extra": {"content":"untouched"}, "content" : `;
	enum suffix = ` , "item_id":"i", "delta_type":"text_delta", "type":"item/delta" }`;
	foreach (watermark; [Watermark.none(), Watermark.driverServed()])
	{
		TaskData task = TaskData(1, "", "");
		auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
			getTask: (int) => &task, sendToSubscribed: (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {},
		));
		foreach (chunks; [
			["ordinary", " ASCII"], ["é", "😀"], ["\"\\", "\r\n\t\x01"],
			["\u2028", "\xFF"], ["\xF0\x9F", "\x98\x80"], ["", ""],
		])
		{
			task.history.reset(watermark);
			auto first = prefix ~ HistoryEventPipeline.jsonString(chunks[0]) ~ suffix;
			auto second = prefix ~ HistoryEventPipeline.jsonString(chunks[1]) ~ suffix;
			pipeline.appendAndBroadcastTaskEvent(1, TranslatedEvent(first, null, AbsTime(123)));
			pipeline.appendAndBroadcastTaskEvent(1, TranslatedEvent(second, null, AbsTime(456)));
			auto stored = parseRawTaskEnvelope(task.history.lastEventContents());
			auto decoded = chunks[0] ~ chunks[1];
			auto expected = decoded.length ? toJson(decoded) : `""`;
			assert(stored.ts == 123 && stored.event == prefix ~ expected ~ suffix);
			@JSONPartial static struct Content { JSONFragment content; }
			assert(jsonParse!string(jsonParse!Content(stored.event).content.json) == decoded);
			if (task.history.isLoaded)
				assert(task.history.length == 1);
		}
		foreach (key; [`"content"`, `"conte\u006et"`])
		{
			task.history.reset(watermark);
			auto first = prefix ~ `"stored"` ~ suffix;
			pipeline.appendAndBroadcastTaskEvent(1, TranslatedEvent(first, null));
			auto duplicate = prefix ~ `"first", ` ~ key ~ `:"last"` ~ suffix;
			auto failure = collectException(
				pipeline.appendAndBroadcastTaskEvent(1, TranslatedEvent(duplicate, null)));
			assert(failure && failure.msg == "Duplicate streaming delta content");
			assert(parseRawTaskEnvelope(task.history.lastEventContents()).event == first);
		}
	}
}

@("Streaming delta envelopes above 64 KiB start their own rows")
unittest
{
	import cydo.domain.tasks.model : Watermark;
	import std.array : replicate;

	TaskData task = TaskData(1, "", "");
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task, sendToSubscribed: (int, Data, Nullable!ulong generation, scope void delegate() onEnqueued) {},
	));
	string delta(size_t bytes)
	{
		return `{"type":"item/delta","item_id":"i","delta_type":"text_delta","content":"`
			~ "a".replicate(bytes) ~ `"}`;
	}
	// A merge uses the first event's metadata, so its envelope would fit.
	auto oversizedIncoming = `{"type":"item/delta","item_id":"i","delta_type":"text_delta","content":"b","metadata":"`
		~ "a".replicate(64 * 1024) ~ `"}`;
	foreach (watermark; [Watermark.none(), Watermark.atBytes(0)])
	{
		task.history.reset(watermark);
		foreach (bytes; [32 * 1024, 32 * 1024, 64 * 1024, 1])
			pipeline.appendAndBroadcastTaskEvent(1, TranslatedEvent(delta(bytes), null));
		pipeline.appendAndBroadcastTaskEvent(1, TranslatedEvent(oversizedIncoming, null));
		if (!task.history.isLoaded)
			task.history.load((ulong) => LoadedHistory.init);
		assert(task.history.length == 5, "An oversized incoming envelope must keep its own row");
		assert(parseRawTaskEnvelope(task.history.lastEventContents()).event == oversizedIncoming);
	}
}

@("Claude file replay skips legacy resume copies and keeps the continued reply")
unittest
{
	import std.array : join;
	import std.file : write;
	import std.json : parseJSON;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_tracker : legacyResumeRows, legacyResumeContinuation;

	auto scratch = TestDir("hp");
	auto path = buildPath(scratch.path, "history.jsonl");
	auto content = (legacyResumeRows ~ legacyResumeContinuation).join("\n") ~ "\n";
	write(path, content);

	auto task = TaskData(1, "local", scratch.path);
	task.agentName = "claude";
	task.agentSessionId = "legacy-resume";
	task.history.reset(Watermark.atBytes(content.length));
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path), task.agentSessionId, path);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task, resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		injectAgentNameIntoSessionInit: (string event, string) => event,
		normalizeKnownSystemMessageMeta: (string event, int) => event,
		broadcastHistoryOperations: (int) {},
		makeTaskDiagnosticEventJson: delegate string(string subject, string body) { assert(false, subject ~ ": " ~ body); },
	));
	pipeline.ensureHistoryLoaded(1);

	string[] stops, prompts;
	foreach (ref const(Data) entry; task.history)
	{
		auto event = parseJSON(cast(string) entry.toGC())["event"];
		auto type = event["type"].str;
		if (type == "turn/stop")
			stops ~= event["uuid"].str;
		if (type == "item/started" && event["item_type"].str == "user_message")
			prompts ~= event["content"][0]["text"].str;
	}
	assert(stops == ["msg-inspect", "msg-summary", "msg-followup"]);
	assert(prompts == ["Inspect the sample", "Summarize the result"]);
}

@("Claude replay still rejects closed message IDs when a resumed row differs in timestamp or content")
unittest
{
	import std.array : join, replace;
	import std.exception : collectException;
	import std.file : write;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.workflow.history.jsonl_tracker : legacyResumeRows, legacyResumePrefixLength;

	auto scratch = TestDir("hp");
	auto path = buildPath(scratch.path, "history.jsonl");
	auto task = TaskData(1, "local", scratch.path);
	task.agentName = "claude";
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, scratch.path), "legacy-resume", path);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task, injectAgentNameIntoSessionInit: (string event, string) => event));

	auto copy = legacyResumeRows[legacyResumePrefixLength];
	foreach (row; [
		copy.replace("00:00:01.000Z", "00:00:01.001Z"),
		copy.replace(`"path":"sample.txt"`, `"path":"other.txt"`),
	])
	{
		assert(row != copy);
		write(path, (legacyResumeRows[0 .. legacyResumePrefixLength] ~ row).join("\n") ~ "\n");
		auto failure = collectException!ClaudeHistoryError(pipeline.readHistorySnapshot(1, access));
		assert(failure && failure.field == "message.id"
			&& failure.physicalLine.get == legacyResumePrefixLength + 1, row);
	}
}

version (unittest)
private enum legacyClaudeSnapshotContent = q"JSONL
{"type":"user","uuid":"root","parentUuid":null,"message":{"role":"user","content":"Prompt"}}
{"type":"assistant","uuid":"X1","parentUuid":"root","message":{"id":"X","role":"assistant","content":[{"type":"text","text":"Sibling start"}]}}
{"type":"assistant","uuid":"Y1","parentUuid":"root","message":{"id":"Y","role":"assistant","content":[{"type":"text","text":"Active start"}]}}
{"type":"assistant","uuid":"X2","parentUuid":"X1","message":{"id":"X","role":"assistant","content":[{"type":"text","text":"Sibling end"}]}}
{"type":"assistant","uuid":"Y2","parentUuid":"Y1","message":{"id":"Y","role":"assistant","content":[{"type":"text","text":"Active end"}]}}
JSONL";

version (unittest)
private void withLoadedLegacyClaudeHistory(string content,
	scope void delegate(ref TaskData, HistoryEventPipeline, HistoryAccess) check)
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : write;
	import std.path : buildPath;

	auto dir = TestDir("hp");
	auto path = buildPath(dir.path, "history.jsonl");
	write(path, content);
	auto task = TaskData(1, "local", dir.path);
	task.agentName = "claude";
	task.agentSessionId = "session";
	task.history.reset(Watermark.atBytes(content.length));
	auto agent = new ClaudeCodeAgent;
	auto access = HistoryAccess(agent, NativeHistoryProfile(agent.driver, dir.path), "session", path);
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(access),
		injectAgentNameIntoSessionInit: (string event, string) => event,
		sendToSubscribed: (int, Data, Nullable!ulong, scope void delegate()) {},
		broadcastHistoryOperations: (int) {},
		makeTaskDiagnosticEventJson: (string subject, string body) =>
			toJson(["type": "cydo/task_diagnostic", "subject": subject, "body": body])));
	pipeline.ensureHistoryLoaded(1);
	assert(task.history.isLoaded);
	check(task, pipeline, access);
}

@("Claude snapshot replays both legacy assistant lineages without turn boundaries")
unittest
{
	withLoadedLegacyClaudeHistory(legacyClaudeSnapshotContent,
		(ref TaskData task, HistoryEventPipeline pipeline, HistoryAccess access) {
			auto snapshot = pipeline.validateHistorySnapshot(1, access, legacyClaudeSnapshotContent);
			assert(snapshot.boundaries.length == 1);
			auto boundary = snapshot.boundaries[0].boundary;
			assert(boundary.kind == HistoryBoundaryKind.user && boundary.anchor == "root");

			string[] stops;
			foreach (ref const(Data) entry; task.history)
			{
				auto event = parseTaskEnvelope!HistoryBoundaryEvent(cast(string) entry.toGC()).event;
				assert(event.type != "cydo/task_diagnostic");
				if (event.type == "turn/stop")
				{
					assert(event.history_boundary.anchor.length == 0);
					stops ~= event.uuid;
				}
			}
			assert(stops == ["X", "Y", "X", "Y"]);
		});
}

@("Claude snapshot keeps the turn boundary for a later non-interleaved message")
unittest
{
	enum content = legacyClaudeSnapshotContent ~
		`{"type":"assistant","uuid":"Z1","parentUuid":"Y2","message":{"id":"Z","content":[{"type":"text","text":"Later reply"}]}}` ~ "\n";
	withLoadedLegacyClaudeHistory(content, (ref TaskData task, HistoryEventPipeline pipeline, HistoryAccess access) {
		auto snapshot = pipeline.validateHistorySnapshot(1, access, content);
		assert(snapshot.boundaries.length == 2);
		auto boundary = snapshot.boundaries[1].boundary;
		assert(boundary.kind == HistoryBoundaryKind.agent_turn && boundary.anchor == "Z");
	});
}

@("Claude context attached to a legacy message resolves to its latest display row")
unittest
{
	enum content = legacyClaudeSnapshotContent ~
		`{"type":"attachment","uuid":"context","parentUuid":"X1","timestamp":"2026-01-03T00:00:00.000Z","attachment":{"type":"hook_success"}}` ~ "\n";
	withLoadedLegacyClaudeHistory(content, (ref TaskData task, HistoryEventPipeline, HistoryAccess) {
		int[] xRows, bases;
		foreach (i, ref const(Data) entry; task.history)
		{
			auto event = parseTaskEnvelope!HistoryBoundaryEvent(cast(string) entry.toGC()).event;
			if (event.type == "turn/stop" && event.uuid == "X")
				xRows ~= task.history.baseAt(i).row;
			if (event.type == "agent/context" && event.uuid == "context")
				bases ~= task.history.baseAt(i).primary;
		}
		assert(xRows.length == 2 && xRows[0] >= 0 && xRows[0] < xRows[1]);
		assert(bases == [xRows[$ - 1]]);
	});
}

@("Claude context resolves to a returning segment before its deferred stop")
unittest
{
	import std.array : replace;

	enum context = `{"type":"attachment","uuid":"open-context","parentUuid":"X1","timestamp":"2026-01-03T00:00:00.000Z","attachment":{"type":"hook_additional_context"},"rendered":[{"content":"synthetic hook context"}]}`;
	auto content = legacyClaudeSnapshotContent.replace(`{"type":"assistant","uuid":"Y2"`,
		context ~ "\n" ~ `{"type":"assistant","uuid":"Y2"`);
	withLoadedLegacyClaudeHistory(content, (ref TaskData task, HistoryEventPipeline, HistoryAccess) {
		size_t[] stops;
		size_t contextSeq;
		foreach (i, ref const(Data) entry; task.history)
		{
			auto event = parseTaskEnvelope!HistoryBoundaryEvent(cast(string) entry.toGC()).event;
			if (event.type == "turn/stop" && event.uuid == "X")
				stops ~= i;
			if (event.type == "agent/context" && event.uuid == "open-context")
				contextSeq = i;
		}
		assert(stops.length == 2 && stops[0] < contextSeq && contextSeq < stops[1]);
		auto row = task.history.baseAt(stops[1]).row;
		assert(row >= 0 && row == task.history.baseAt(contextSeq).primary);
	});
}

@("Claude history rejects an undecodable assistant row while a returning segment is open")
unittest
{
	import std.array : replace;
	import std.exception : collectException;

	enum foreign = `{"type":"assistant","uuid":"F1","parentUuid":"root","apiBlockIndex":null,"message":{"id":"foreign","content":[{"type":"text","text":"malformed"}]}}`;
	auto content = legacyClaudeSnapshotContent.replace(`{"type":"assistant","uuid":"Y2"`,
		foreign ~ "\n" ~ `{"type":"assistant","uuid":"Y2"`);
	withLoadedLegacyClaudeHistory(content, (ref TaskData task, HistoryEventPipeline pipeline, HistoryAccess access) {
		enum message = "Claude history row has an undecodable classification field [line 5, field apiBlockIndex]";
		auto error = collectException!ClaudeHistoryError(pipeline.validateHistorySnapshot(1, access, content));
		assert(error !is null && error.field == "apiBlockIndex" && error.physicalLine == 5 && error.msg == message);

		@JSONPartial static struct Diagnostic { string type, body; }
		assert(task.history.length == 1);
		auto event = parseTaskEnvelope!Diagnostic(cast(string) task.history[0].toGC()).event;
		assert(event.type == "cydo/task_diagnostic" && event.body == message);
	});
}

@("Claude file history reports the contiguity diagnostic for same-lineage reuse")
unittest
{
	import std.array : replace;

	auto content = legacyClaudeSnapshotContent.replace(`"parentUuid":"root","message":{"id":"Y"`,
		`"parentUuid":"X1","message":{"id":"Y"`).replace(`"parentUuid":"X1","message":{"id":"X"`,
		`"parentUuid":"Y1","message":{"id":"X"`);
	withLoadedLegacyClaudeHistory(content, (ref TaskData task, HistoryEventPipeline, HistoryAccess) {
		@JSONPartial static struct Diagnostic { string type, body; }
		assert(task.history.length == 1);
		auto event = parseTaskEnvelope!Diagnostic(cast(string) task.history[0].toGC()).event;
		assert(event.type == "cydo/task_diagnostic");
		assert(event.body == "Claude API message records must be contiguous among boundaries [line 4, field message.id]");
	});
}

version (unittest)
@("Claude live enrichment folds the summary, hides its outline entry and patches its original sequence")
unittest
{
	import cydo.domain.tasks.model : Watermark;
	import cydo.protocol : ItemStartedEvent, RawHistorySource;
	import cydo.workflow.history.outline : historyOutline;

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	enum event = `{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg","uuid":"summary","content":[{"type":"text","text":"Earlier conversation"}]`;
	// The agent's raw JSON is opaque even when it uses a CyDo wrapper key.
	enum primary = `{"type":"user","uuid":"summary","isSynthetic":true,"message":{"role":"user","content":"Earlier conversation"},"cydo_primary":{"uuid":"agent-field"}}`;
	enum row = `{"type":"user","uuid":"summary","isCompactSummary":true}`;
	auto live = event ~ `,"is_synthetic":true}`;
	auto seq = task.history.appendLive(Data(toJson(TaskEventEnvelope(1, 123, JSONFragment(live)))), primary);
	assert(historyOutline(task.history, seq + 1, (ref const UserEventInput) => cast(string) null).length == 1);

	string[] published;
	int operations;
	HistoryEventPipelineHost host;
	host.getTask = (int) => &task;
	host.sendToSubscribed = (int, Data data, Nullable!ulong, scope void delegate()) {
		published ~= cast(string) data.toGC();
	};
	host.broadcastHistoryOperations = (int) { ++operations; };
	auto pipeline = new HistoryEventPipeline(host);
	pipeline.enrichLiveUserEvent(1, seq, event ~ `,"isCompactSummary":true}`, row, task.history.generation);

	auto stored = jsonParse!ItemStartedEvent(HistoryEventPipeline.readHistoryEnvelope(task.history[seq]).event);
	assert(stored.isCompactSummary && stored.is_synthetic);
	auto raw = jsonParse!RawHistorySource(task.history.rawAt(seq));
	assert(raw.cydo_primary.json == primary && raw.cydo_attached.length == 1
		&& raw.cydo_attached[0].json == row);
	assert(historyOutline(task.history, seq + 1, (ref const UserEventInput) => cast(string) null).length == 0);
	assert(published.length == 1 && operations == 0);
	auto frame = jsonParse!TaskEventSeqEnvelope(published[0]);
	auto patch = jsonParse!EventPatchEvent(frame.event.json);
	assert(frame.tid == 1 && frame.seq == seq + 1 && jsonParse!size_t(frame.base.json) == seq);
	assert(patch.type == "cydo/event_patch" && patch.isCompactSummary && patch.boundary.isNull);

}

version (unittest)
@("Claude live enrichment publishes only a valid change for the current generation")
unittest
{
	import std.exception : assertThrown;
	import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;
	import cydo.domain.tasks.model : Watermark;

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	enum live = `{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg","uuid":"prompt"}`;
	enum raw = `{"type":"user","uuid":"prompt"}`;
	auto original = toJson(TaskEventEnvelope(1, 123, JSONFragment(live)));
	auto seq = task.history.appendLive(Data(original), raw);
	HistoryEventPipelineHost host;
	host.getTask = (int) => &task;
	host.sendToSubscribed = (int, Data, Nullable!ulong, scope void delegate()) { assert(false); };
	host.broadcastHistoryOperations = (int) { assert(false); };
	auto pipeline = new HistoryEventPipeline(host);
	auto generation = task.history.generation;
	pipeline.enrichLiveUserEvent(1, seq, live, raw, generation);
	pipeline.enrichLiveUserEvent(1, seq, live[0 .. $ - 1] ~ `,"isCompactSummary":true}`, raw, generation - 1);
	assertThrown!ClaudeHistoryError(pipeline.enrichLiveUserEvent(1, seq,
		live[0 .. $ - 1] ~ `,"text":"changed"}`, raw, generation));
	assert(task.history.length == 1 && task.history.rawAt(seq) == raw);
	assert(cast(string) task.history[seq].toGC() == original);
}

version (unittest)
@("A user boundary patch reports the target's current compact summary flag")
unittest
{
	import cydo.domain.tasks.model : Watermark;
	import cydo.protocol : HistoryBoundaryKind;

	foreach (summary; [false, true])
	{
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		auto event = `{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg","uuid":"prompt","isCompactSummary":`
			~ toJson(summary) ~ "}";
		auto seq = task.history.appendLive(Data(toJson(TaskEventEnvelope(1, 123, JSONFragment(event))).representation), null);
		string[] published;
		HistoryEventPipelineHost host;
		host.getTask = (int) => &task;
		host.sendToSubscribed = (int, Data data, Nullable!ulong, scope void delegate()) {
			published ~= cast(string) data.toGC();
		};
		host.broadcastHistoryOperations = (int) {};
		auto pipeline = new HistoryEventPipeline(host);
		auto boundary = HistoryBoundary("anchor", HistoryBoundaryKind.user);
		pipeline.backfillHistoryBoundary(1, seq, boundary);
		assert(published.length == 1);
		auto frame = jsonParse!TaskEventSeqEnvelope(published[0]);
		auto patch = jsonParse!EventPatchEvent(frame.event.json);
		assert(jsonParse!size_t(frame.base.json) == seq && patch.isCompactSummary == summary
			&& patch.boundary.get == boundary);
	}
}

version (unittest)
{
	private enum boundaryTestPrompt =
		`{"type":"item/started","item_type":"user_message","item_id":"prompt","uuid":"prompt"}`;

	private TranslatedEvent boundaryTestConsumption()
	{
		auto event = TranslatedEvent(
			`{"type":"user_message/consumed","uuid":"prompt","consumed_as":"turn_start"}`, null);
		event.userBoundary = HistoryBoundary("prompt", HistoryBoundaryKind.user);
		return event;
	}

	private DriverHistoryPipelineFixture boundaryTestFixture(bool resource)
	{
		auto f = new DriverHistoryPipelineFixture(resource);
		if (resource)
		{
			f.pipeline.resolveResource(f.tid);
			f.pipeline.resourceRouteAttached(f.tid);
			f.pipeline.host_.resourceFeedActivity = (int) {};
		}
		return f;
	}

	private void appendBoundaryTestEvent(DriverHistoryPipelineFixture f, bool resource, TranslatedEvent event)
	{
		if (resource)
			f.pipeline.appendLive(f.tid, event);
		else
			f.pipeline.appendAndBroadcastTaskEvent(f.tid, event);
	}
}

@("User consumption patches the matching confirmed prompt in loaded and pending history")
unittest
{
	foreach (resource; [false, true])
		foreach (loaded; [false, true])
		{
			auto f = boundaryTestFixture(resource);
			void load()
			{
				f.pipeline.whenHistoryLoaded(f.tid, () {});
				finishEnrichmentHistoryRead(f, []);
			}
			if (loaded)
				load();
			assert(f.task.history.isLoaded == loaded);

			appendBoundaryTestEvent(f, resource, TranslatedEvent(boundaryTestPrompt, null));
			enum other = `{"type":"item/started","item_type":"user_message","item_id":"later","uuid":"later"}`;
			appendBoundaryTestEvent(f, resource, TranslatedEvent(other, null));

			size_t publications;
			f.pipeline.host_.broadcastHistoryOperations = (int tid) {
				assert(tid == f.tid);
				++publications;
			};
			f.sent = null;
			auto consumed = boundaryTestConsumption();
			appendBoundaryTestEvent(f, resource, consumed);

			if (loaded)
			{
				assert(publications == 1 && f.sent.length == 2);
				auto delivered = jsonParse!TaskEventSeqEnvelope(f.sent[0]);
				assert(delivered.event.json == consumed.translated);
				auto envelope = jsonParse!TaskEventSeqEnvelope(f.sent[1]);
				assert(envelope.seq == 3 && jsonParse!int(envelope.base.json) == 0);
				auto patch = jsonParse!EventPatchEvent(envelope.event.json);
				assert(patch.type == "cydo/event_patch" && patch.boundary.get == consumed.userBoundary
					&& !patch.isCompactSummary && !patch.native_uuid_ambiguous);
			}
			else
			{
				// Pending history folds the boundary into the base row before
				// the first replay. There is no published sequence to patch.
				assert(publications == 0 && f.sent.length == 0);
				load();
			}

			assert(f.task.history.length == (loaded ? 4 : 3));
			auto prompt = jsonParse!ItemStartedEvent(historyEvent(f.task.history[0]));
			assert(prompt.uuid == "prompt" && prompt.history_boundary == consumed.userBoundary);
			assert(historyEvent(f.task.history[1]) == other);
			assert(historyEvent(f.task.history[2]) == consumed.translated);
			if (loaded)
				assert(f.task.history.baseAt(3).primary == 0);
		}
}

@("User consumption rejects a matching non-user row as a boundary target")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	foreach (resource; [false, true])
		foreach (loaded; [false, true])
		{
			auto f = boundaryTestFixture(resource);
			if (loaded)
			{
				f.pipeline.whenHistoryLoaded(f.tid, () {});
				finishEnrichmentHistoryRead(f, []);
			}
			enum stop = `{"type":"turn/stop","uuid":"prompt"}`;
			appendBoundaryTestEvent(f, resource, TranslatedEvent(stop, null));
			assertThrown!AssertError(appendBoundaryTestEvent(f, resource, boundaryTestConsumption()));
		}
}


@("A terminal without a new stop anchors the opening driver prefix")
unittest
{
	import cydo.protocol : stampTurnBoundary, TurnResultEvent, TurnStopEvent;

	foreach (resource; [false, true])
		foreach (loaded; [false, true])
			foreach (prefixHasStop; [false, true])
			{
				auto f = boundaryTestFixture(resource);
				auto stop = TranslatedEvent(toJson(TurnStopEvent(uuid: "before-shutdown")), "assistant record");
				auto prefix = prefixHasStop ? [stop] : null;
				auto result = TranslatedEvent(toJson(TurnResultEvent(subtype: "error", is_error: true)), "new idle");
				result.turnBoundary = HistoryBoundary("through:next-idle", HistoryBoundaryKind.agent_turn);
				auto replay = prefix ~ result;
				stampTurnBoundary(replay);

				void load(TranslatedEvent[] openings)
				{
					f.pipeline.whenHistoryLoaded(f.tid, () {});
					f.reads[$ - 1].fulfill(DriverHistory(openings, 1));
					drainNextTicks();
				}
				if (loaded)
					load(prefix);
				appendBoundaryTestEvent(f, resource, result);
				if (!loaded)
					load(prefix);

				assert(f.task.history.isLoaded);
				assert(f.task.history.length == replay.length + (loaded && prefixHasStop));
				foreach (seq, ref row; replay)
					assert(historyEvent(f.task.history[seq]) == row.translated);
			}
}
