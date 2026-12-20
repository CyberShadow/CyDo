/// Claude live rows start with a pre-launch file snapshot and continue with
/// --session-mirror in disk append order. The undo, retraction, and exit
/// barriers rebuild the feed using the corresponding physical file prefix.
///
/// Residual: a read between Claude's offset-zero write and subsequent truncate
/// can see a spliced row. A withdrawal rebase, like other strict snapshot readers,
/// rejects the snapshot and the line handler drops the mirror batch. This can
/// happen when a delayed marker overlaps a later withdrawal's rewrite. CyDo
/// cannot exclude that overlap without coordinating with the writer.
///
/// The Claude row classifier accepts only JSON strings as UUIDs.
/// Within a lineage, UUID-bearing rows are delivered once in file order, and
/// UUID-less rows at most once. Claude can withdraw mirrored rows in place.
/// The baseline and mirror feed the live prompt-UUID verdict, which resets at
/// the barriers without a read of its own. A withdrawal marker starts a
/// retraction barrier at first delivery. The barrier rebuilds the context fold
/// from active delivered rows, preserving the ledger of published context events.
module cydo.workflow.history.jsonl_tracker;

version (unittest) import std.path : buildPath;

version (unittest) import cydo.foundation.testing : TestDir;
import cydo.foundation.json : isOwnedJson;
import cydo.foundation.owned_string_set : OwnedStringSet, ownedString;

version (unittest) import std.path : buildPath;

import std.stdio : File;
import std.string : representation;
import std.typecons : Nullable;

import ae.sys.data : Data;
import ae.sys.timing : setTimeout, TimerTask;

import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.drivers.claude_context : ClaudeContextChains, ClaudeContextDiagnosticLedger;
import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;
import cydo.agent.drivers.claude_queue : ClaudeHistoryRowEligibility, replayHistoryRowEligible;
import cydo.agent.contract : Agent, PersistedHistoryBoundary,
	PersistedHistoryBoundaryKind;
import cydo.protocol : HistoryBoundary, HistoryBoundaryKind, TranslatedEvent;
import cydo.runtime.config : AgentDriver;
import cydo.foundation.platform.watcher : SharedWatcher, WatchEvents;
import cydo.domain.tasks.model : SubmissionTailState, TaskData, Watermark;
import cydo.foundation.text.jsonl : completeJsonlPrefix, jsonlRows, readCompleteJsonl, JsonlRowDigest, jsonlRowDigest;
import cydo.agent.contract : LiveHistoryContext, HistoryAccess, LiveHistoryWatchResolution, LiveHistoryWatchResolutionKind, LiveHistoryWatchTarget, TaskHistoryResolution, TaskHistoryResolutionKind;
import cydo.workflow.history.operations : hasPersistedBoundaryOperations;

version (unittest) package(cydo) size_t claudePromptVerdictReads;
version (unittest) package(cydo) size_t claudeRetractionReads;

struct ClaudeLaunchBaseline
{
	string path;
	string content;

	static ClaudeLaunchBaseline read(string path)
	{
		import cydo.foundation.platform.fs : exists = pathExists;

		return ClaudeLaunchBaseline(path, exists(path) ? readCompleteJsonl(path) : null);
	}

	static ClaudeLaunchBaseline fresh()
	{
		return ClaudeLaunchBaseline.init;
	}
}

/// The Claude feed relies on the operating assumptions in docs/assumptions.md,
/// especially "The mirror follows the file", "A rewind marker follows its
/// rewind_conversation response", and "Exit is a barrier". It rejects inputs
/// that violate these assumptions. The launch baseline seeds the feed and
/// mirror rows advance it. The undo, retraction, and exit barriers rebuild from
/// disk through their respective frontiers. A marker's first delivery starts
/// the retraction barrier. The prompt-UUID verdict uses the baseline, mirror
/// rows, and barrier snapshots without a read of its own.
struct JsonlTracker
{
	private static bool boundaryHasCheckpoint(AgentDriver driver,
		PersistedHistoryBoundaryKind kind)
	{
		return driver == AgentDriver.claude && kind == PersistedHistoryBoundaryKind.user;
	}
	struct LiveBoundaryCandidate {
		size_t seq;
		PersistedHistoryBoundaryKind kind;
		string identity;
		ulong generation;
		bool requiresExactIdentity;
		int apiBlockCount;
	}
	private struct ClaudeBoundaryRow
	{
		string uuid;
		// An all-zero digest denotes a non-prompt row under the SHA-256 identity assumption.
		JsonlRowDigest promptRow;
		int line;

		this(const ref ClaudeCodeAgent.ClassifiedRow input)
		{
			uuid = ownedString(input.probe.uuid);
			line = uuid.length ? 0 : input.line;
			if (uuid.length && input.probe.kind == ClaudeCodeAgent.HistoryRowKind.prompt)
				promptRow = input.digest;
		}
	}
	struct PersistedBoundaryCandidate {
		PersistedHistoryBoundary boundary;
		bool requiresExactIdentity;
		ulong generation;
		int lastBlockIndex = -1;
		bool joined;
		Nullable!int unindexedLine;
		int lastIndexedLine;
		ClaudeBoundaryRow[] claudeRows;
	}
	private struct LiveUser
	{
		size_t seq;
		ulong generation;
	}

	private struct PersistedUser
	{
		string row;
		string event;
		ulong generation;
	}

	struct BoundaryReconcileState {
		size_t readPos;
		size_t lineCount;
		LiveBoundaryCandidate[][PersistedHistoryBoundaryKind] liveByKind;
		PersistedBoundaryCandidate[][PersistedHistoryBoundaryKind] persistedByKind;
		LiveUser[string] liveUsers;
		PersistedUser[string] persistedUsers;
		OwnedStringSet liveClaudeUserUuids;
		OwnedStringSet queueCanonicalIdentities;
		bool[JsonlRowDigest] queueCanonicalRows;
		OwnedStringSet nonCanonicalLocalIdentities;
		string liveMessageAnchor;
		ubyte[] partialLine;
	}
	TaskData* delegate(int tid) getTask;
	ulong delegate(int tid) historyGeneration;
	TaskHistoryResolution delegate(int tid) resolveTaskHistory;
	LiveHistoryWatchResolution delegate(int tid) resolveLiveHistoryWatch;
	void delegate(int tid, string msg) sendToSubscribed;
	void delegate(int tid, size_t seq, HistoryBoundary boundary, ulong generation) onBoundaryResolved;
	void delegate(int tid, size_t seq, string persistedEvent, string row, ulong generation) onLivePersistedUserRow;
	void delegate(int tid, const(string)[] newlyAmbiguous) onClaudePromptUuidsBecameAmbiguous;
	void delegate(int tid, size_t seq) onClaudePromptBoundaryWithheld;
	void delegate(int tid) onLineageInvalidated;
	void delegate(int tid, string body) onHistoryError;
	/// Consume rows already translated by the Claude feed's context chain.
	void delegate(int tid, string row, TranslatedEvent[] events) onClaudeTranscriptRow;
	void delegate(int tid) onUndoHistoryAppended;
	void delegate(int tid, string sessionId) onPersistedHistoryPrompt;
	bool delegate(int tid, string row, int physicalLine, bool identityOnly, string promptUuid) admitClaudeQueueRow;

	private alias ClassifiedRow = ClaudeCodeAgent.ClassifiedRow;

	private struct ClaudeTranscriptFeed
	{
		private bool attached;
		private string path;
		private ulong historyGeneration;
		private bool[JsonlRowDigest] fedRows;
		private bool[JsonlRowDigest] seenUuidRows;
		private ClaudeCodeAgent.HistoryMessageSequence messages;
		private ClaudeContextChains chains;
		private ClaudeContextDiagnosticLedger contextDiagnostics;
		private ClaudeHistoryRowEligibility mirrorContextEligibility;
		private ClaudeCodeAgent.HistoryPromptUuids promptUuids;
		private ulong promptRevision;
		static assert(isOwnedJson!(typeof(promptUuids)));

		private bool recordNew(JsonlRowDigest digest)
		{
			if (digest in fedRows)
				return false;
			fedRows[digest] = true;
			return true;
		}

		void noteBaseline(const ref ClassifiedRow input)
		{
			if (input.probe.uuid.length > 0)
				recordNew(input.digest);
		}

		size_t deliveredPrefixLength(const(ClassifiedRow)[] rows)
		{
			foreach (i, ref input; rows)
				if (input.probe.uuid.length && input.digest !in fedRows)
					return i;
			return rows.length;
		}
	}

	private ClaudeTranscriptFeed[int] claudeFeeds;

	struct ClaudePromptSeed
	{
		Nullable!(ClaudeCodeAgent.HistoryPromptUuids) delegate() newerVerdict;
		void delegate(size_t completeBytes, size_t observedBytes, ClaudeCodeAgent.HistoryPromptUuids uuids,
			const(string)[] ambiguous) seed;
	}

	// The settled cache is valid only while no process has owned the file
	// since its offsets were read. CyDo edits reset HistoryStore's lineage.
	private struct ClaudePromptVerdict
	{
		string path;
		ulong lineage;
		ulong revision;
		size_t completeBytes;
		size_t observedBytes; // Includes an unfinished row at EOF.
		ClaudeCodeAgent.HistoryPromptUuids uuids;
	}

	static assert(isOwnedJson!ClaudePromptVerdict);

	private ClaudePromptVerdict[int] claudePromptVerdicts;
	private ulong claudePromptRevision;

	private ulong currentClaudePromptRevision(int tid, string path, out ClaudeCodeAgent.HistoryPromptUuids uuids)
	{
		// Rejection stops observation, but replay still needs the verdict already learned.
		if (auto feed = attachedClaudeFeed(tid))
			if (feed.path == path)
			{
				uuids = feed.promptUuids;
				return feed.promptRevision;
			}
		if (auto settled = claudePromptVerdict(tid, path))
		{
			uuids = settled.uuids;
			return settled.revision;
		}
		return 0;
	}

	ClaudePromptSeed captureClaudePromptSeed(int tid, string path)
	{
		ClaudeCodeAgent.HistoryPromptUuids previous;
		const revision = currentClaudePromptRevision(tid, path, previous);
		const lineage = getTask(tid).history.lineage;
		return ClaudePromptSeed(
			() {
				ClaudeCodeAgent.HistoryPromptUuids uuids;
				const current = currentClaudePromptRevision(tid, path, uuids);
				return current != 0 && current != revision
					? Nullable!(ClaudeCodeAgent.HistoryPromptUuids)(uuids)
					: Nullable!(ClaudeCodeAgent.HistoryPromptUuids).init;
			},
			(completeBytes, observedBytes, uuids, ambiguous) {
				ClaudeCodeAgent.HistoryPromptUuids current;
				if (getTask(tid).history.lineage == lineage && currentClaudePromptRevision(tid, path, current) == revision)
					seedClaudePromptVerdict(tid, path, lineage, completeBytes, observedBytes, uuids, ambiguous);
			});
	}

	void seedClaudePromptVerdict(int tid, string path, ulong lineage, size_t completeBytes, size_t observedBytes,
		ClaudeCodeAgent.HistoryPromptUuids uuids, const(string)[] ambiguous = null)
	{
		auto previous = claudePromptVerdict(tid, path);
		string[] newlyAmbiguous;
		foreach (uuid; ambiguous)
			if (previous is null || !previous.uuids.ambiguous(uuid))
				newlyAmbiguous ~= uuid;
		if (tid !in liveContexts)
			storeSettledClaudePromptVerdict(tid, path, lineage, completeBytes, observedBytes, uuids);
		if (newlyAmbiguous.length && onClaudePromptUuidsBecameAmbiguous !is null)
			onClaudePromptUuidsBecameAmbiguous(tid, newlyAmbiguous);
	}

	private void storeSettledClaudePromptVerdict(int tid, string path, ulong lineage,
		size_t completeBytes, size_t observedBytes, ClaudeCodeAgent.HistoryPromptUuids uuids)
	{
		claudePromptVerdicts[tid] = ClaudePromptVerdict(path, lineage, ++claudePromptRevision,
			completeBytes, observedBytes, uuids);
	}

	void forgetClaudePromptVerdict(int tid)
	{
		claudePromptVerdicts.remove(tid);
	}

	private ClaudePromptVerdict* claudePromptVerdict(int tid, string path)
	{
		auto verdict = tid in claudePromptVerdicts;
		return verdict !is null && verdict.path == path && verdict.lineage == getTask(tid).history.lineage
			? verdict : null;
	}

	private SharedWatcher watches;
	private SharedWatcher.Handle[int] jsonlWatches;
	private size_t[int] jsonlReadPos;
	private string[int] jsonlPaths;
	private LiveHistoryContext[int] liveContexts;
	private int[int] jsonlLineCount;
	private BoundaryReconcileState[int] boundaryState;
	private ulong[int] rejectedHistoryGenerations;
	private ulong[int] lineageGeneration;
	private TimerTask[int] jsonlRetryTimers;

	private LiveHistoryContext requireLiveContext(int tid)
	{
		auto context = tid in liveContexts;
		assert(context !is null,
			"JSONL history operation requires an attached live history context");
		return *context;
	}

	private void attachLiveContext(int tid, LiveHistoryContext context)
	{
		liveContexts[tid] = context;
	}

	private void scheduleWatchRetry(int tid)
	{
		import core.time : seconds;

		if (tid in jsonlRetryTimers)
			return;
		auto generation = lineageGeneration.get(tid, 0);
		jsonlRetryTimers[tid] = setTimeout({
			jsonlRetryTimers.remove(tid);
			if (lineageGeneration.get(tid, 0) == generation)
				startJsonlWatch(tid);
		}, 2.seconds);
	}

	void noteLiveBoundaryCandidate(int tid, size_t seq, string event,
		string raw = null, int sourceLine = 0,
		bool registeredLocal = false)
	{
		import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial;
		import cydo.protocol : translatedEventAs;
		@JSONPartial static struct Probe { string type; @JSONOptional string item_type;
			@JSONOptional JSONFragment uuid; @JSONOptional string item_id;
			@JSONOptional bool is_meta; @JSONOptional bool is_synthetic; @JSONOptional bool pending; @JSONOptional bool is_sidechain;
			@JSONOptional string parent_tool_use_id;
			@JSONOptional int api_block_count = -1; }
		if (claudeHistoryRejected(tid))
			return;
		try
		{
			auto p = translatedEventAs!Probe(event);
			auto context = tid in liveContexts;
			if (context is null || !hasPersistedBoundaryOperations(context.agent.driver))
				return;
			const root = !p.is_sidechain && p.parent_tool_use_id.length == 0;
			const user = p.type == "item/started" && p.item_type == "user_message" && root && !p.pending;
			auto uuid = ClaudeCodeAgent.transcriptUuid(p.uuid);
			// Deferred-store appends have no sequence and are never enriched.
			if (user && uuid.length && seq != size_t.max && context.agent.driver == AgentDriver.claude)
				registerLiveUser(tid, uuid, seq);

			PersistedHistoryBoundaryKind kind;
			if (user && !p.is_synthetic)
				kind = PersistedHistoryBoundaryKind.user;
			else if (p.type == "turn/stop" && !p.is_sidechain && p.parent_tool_use_id.length == 0)
				kind = PersistedHistoryBoundaryKind.agent_turn;
			else return;
			if (tid !in boundaryState)
				boundaryState[tid] = BoundaryReconcileState.init;
			if (kind == PersistedHistoryBoundaryKind.user && p.is_meta
				&& context.agent.driver == AgentDriver.claude)
				return;
			auto identity = uuid.length > 0 ? uuid : p.item_id;
			if (kind == PersistedHistoryBoundaryKind.user && uuid.length
				&& context.agent.driver == AgentDriver.claude)
			{
				if (auto feed = activeClaudeFeed(tid))
					if (feed.promptUuids.ambiguous(uuid))
					{
						rejectAmbiguousClaudeEcho(tid, uuid);
						return;
					}
				boundaryState[tid].liveClaudeUserUuids.insert(uuid);
			}

			if (kind == PersistedHistoryBoundaryKind.agent_turn
				&& context.agent.driver == AgentDriver.claude)
			{
				assert(identity.length > 0, "Claude live turn/stop requires the API message id");
				assert(p.api_block_count >= 0, "Claude live turn/stop requires the API block count");
				if (p.api_block_count == 0)
					return;
			}
			if (kind == PersistedHistoryBoundaryKind.user
				&& identity in boundaryState[tid].nonCanonicalLocalIdentities)
				return;
			boundaryState[tid].liveByKind[kind] ~= LiveBoundaryCandidate(seq, kind,
				ownedString(identity), historyGeneration(tid), registeredLocal, p.api_block_count);
			drainLiveBoundaries(tid, kind);
		}
		catch (ClaudeHistoryError error)
			rejectClaudeHistory(tid, error.msg);
	}

	private void registerLiveUser(int tid, string uuid, size_t seq)
	{
		auto generation = historyGeneration(tid);
		auto state = &boundaryState.require(tid);
		if (currentUser(state.liveUsers, uuid, generation))
			throw new ClaudeHistoryError("Duplicate Claude stdout user message " ~ uuid, 0, "uuid");
		state.liveUsers[ownedString(uuid)] = LiveUser(seq, generation);
		if (auto persisted = currentUser(state.persistedUsers, uuid, generation))
		{
			if (persisted.event.length && onLivePersistedUserRow !is null)
				onLivePersistedUserRow(tid, seq, persisted.event, persisted.row, generation);
			persisted.event = null;
			persisted.row = null;
		}
	}

	private void registerPersistedUser(int tid, const ref ClassifiedRow input)
	{
		auto probe = &input.probe;
		if (probe.type != "user" || !probe.uuid.length || probe.parent_tool_use_id.length || probe.isSidechain)
			return;
		auto uuid = probe.uuid;
		auto generation = historyGeneration(tid);
		auto state = &boundaryState[tid];
		const merged = probe.queue.mergeMembers.length != 0;
		Nullable!string event;
		if (!merged)
		{
			try
				event = ClaudeCodeAgent.persistedUserMessage(input.row, input.probe);
			catch (ClaudeHistoryError error)
				throw error;
			catch (Exception error)
				throw new ClaudeHistoryError("Failed to translate Claude transcript user message " ~ uuid
					~ ": " ~ error.msg, input.line, "message");
			if (event.isNull)
				return;
		}
		if (currentUser(state.persistedUsers, uuid, generation))
			throw new ClaudeHistoryError("Duplicate Claude transcript user message " ~ uuid, input.line, "uuid");
		auto live = currentUser(state.liveUsers, uuid, generation);
		if (live || merged)
		{
			state.persistedUsers[ownedString(uuid)] = PersistedUser(null, null, generation);
			if (!merged && onLivePersistedUserRow !is null)
				onLivePersistedUserRow(tid, live.seq, event.get, input.row, generation);
		}
		else
			state.persistedUsers[ownedString(uuid)] = PersistedUser(ownedString(input.row), event.get, generation);
	}

	private static T* currentUser(T)(ref T[string] users, string uuid, ulong generation)
	{
		auto entry = uuid in users;
		if (entry is null)
			return null;
		assert(entry.generation <= generation);
		if (entry.generation == generation)
			return entry;
		users.remove(uuid);
		return null;
	}

	/// PR #28 hook for the single lineage-scoped stream of persisted Claude
	/// main-transcript rows from launch baseline seeding, live mirror frames,
	/// and the exit catch-up. Within a generation,
	/// UUID-bearing rows are delivered exactly once in file order. UUID-less
	/// rows are delivered at most once and in file order. Consumers must not
	/// depend on their delivery.
	/// This runs synchronously within td.history.generation. The generation
	/// ends at invalidateLineage and td.clearSubmissionCorrelationState().
	/// An invalid row rejects boundary publication for that generation.
	bool admitClaudeQueueRowForTask(int tid, string row, int physicalLine, bool identityOnly, string promptUuid)
	{
		auto td = getTask(tid);
		if (td is null)
			return true;

		import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse;
		import cydo.agent.drivers.claude_history_user :
			claudeQueueObject, claudeQueueString, partialClaudeQueueString,
			requireClaudeQueueUuid, isClaudeRootUser;

		@JSONPartial static struct Header { @JSONOptional JSONFragment type, uuid, attachment, parent_tool_use_id, isSidechain; }
		@JSONPartial static struct Attachment { @JSONOptional JSONFragment type, source_uuid; }
		Header header;
		string canonical, rowUuid;
		bool isAttachment;
		auto generation = td.history.generation;
		try
		{
			try jsonParse(row, header);
			catch (Exception error)
			{
				// Partial fields only route or attribute the malformed-row diagnostic.
				const uuid = partialClaudeQueueString(header.uuid);
				const registered = uuid.length && td.nativeSubmission(uuid).found;
				isAttachment = partialClaudeQueueString(header.type) == "attachment";
				if (!registered && !isAttachment)
					return true; // Structural errors outside the mirror queue path belong to generic replay.
				if (registered)
					rowUuid = uuid;
				throw new ClaudeHistoryError(error.msg, physicalLine, "record");
			}

			auto rowType = header.type.json.length && header.type.json[0] == '"'
				? claudeQueueString(header.type, physicalLine, "type") : null;
			isAttachment = rowType == "attachment";
			if (header.uuid.json.length && header.uuid.json[0] == '"')
				rowUuid = claudeQueueString(header.uuid, physicalLine, "uuid");
			if (isAttachment && header.attachment.json.length
				&& header.attachment.json[0] != 'n')
			{
				auto attachment = claudeQueueObject!Attachment(header.attachment, physicalLine, "attachment");
				auto type = claudeQueueString(attachment.type, physicalLine, "attachment.type");
				if (type == "queued_command")
				{
					auto uuid = claudeQueueString(attachment.source_uuid, physicalLine, "attachment.source_uuid", false);
					if (attachment.source_uuid.json.length)
						requireClaudeQueueUuid(uuid, physicalLine, "attachment.source_uuid");
					if (identityOnly || !uuid.length || !td.nativeSubmission(uuid).found)
						return true;
					if (!td.canObserveNativeTail(uuid, SubmissionTailState.absorbed, generation)
						|| !canObserveClaudeQueueIdentity(tid, uuid, SubmissionTailState.absorbed))
						throw new ClaudeHistoryError("Conflicting absorbed Claude submission " ~ uuid,
							physicalLine, "attachment.source_uuid");
					td.observeNativeTail(uuid, SubmissionTailState.absorbed, generation);
					noteNonCanonicalLocalUser(tid, uuid, generation);
				}
				return true;
			}
			if (rowType != "user" || !rowUuid.length
				|| !isClaudeRootUser(header.parent_tool_use_id, header.isSidechain))
				return true;
			if (identityOnly || !promptUuid.length || !td.nativeSubmission(rowUuid).found)
				return true;
			canonical = rowUuid;
			if (!td.canObserveNativeTail(canonical, SubmissionTailState.canonical, generation)
				|| !canObserveClaudeQueueIdentity(tid, canonical, SubmissionTailState.canonical))
				throw new ClaudeHistoryError("Conflicting canonical Claude submission " ~ canonical,
					physicalLine, "uuid");
		}
		catch (ClaudeHistoryError error)
		{
			auto location = rowUuid.length ? "Live mirror row " ~ rowUuid
				: isAttachment ? "UUID-less attachment row" : "Live mirror row";
			rejectClaudeHistory(tid, location ~ ": " ~ error.msg);
			return false;
		}
		td.observeNativeTail(canonical, SubmissionTailState.canonical, generation);
		noteQueueCanonicalIdentity(tid, canonical, row, generation);

		return true;
	}

	/// A send can be a canonical prompt or be absorbed into the active turn.
	bool canObserveClaudeQueueIdentity(int tid, string uuid, SubmissionTailState terminal) const
	{
		auto state = tid in boundaryState;
		if (state is null)
			return true;
		return (terminal == SubmissionTailState.absorbed || uuid !in state.nonCanonicalLocalIdentities)
			&& (terminal == SubmissionTailState.canonical || uuid !in state.queueCanonicalIdentities);
	}

	/// Retire the local echo for a send absorbed into the active turn.
	void noteNonCanonicalLocalUser(int tid, string uuid, ulong generation)
	{
		assert(uuid.length > 0, "non-canonical Claude user requires a native identity");
		assert(historyGeneration(tid) == generation,
			"non-canonical Claude user belongs to a stale history lineage");
		if (tid !in boundaryState)
			boundaryState[tid] = BoundaryReconcileState.init;
		auto state = &boundaryState[tid];
		assert(uuid !in state.queueCanonicalIdentities,
			"Claude user cannot be both canonical and non-canonical");
		state.nonCanonicalLocalIdentities.insert(uuid);
		if (auto lives = PersistedHistoryBoundaryKind.user in state.liveByKind)
		{
			LiveBoundaryCandidate[] remaining;
			foreach (live; *lives)
				if (live.identity != uuid)
					remaining ~= live;
			*lives = remaining;
		}
	}

	void noteQueueCanonicalIdentity(int tid, string canonicalIdentity,
		string row, ulong generation)
	{
		assert(canonicalIdentity.length > 0,
			"canonical Claude queue echo requires a native identity");
		assert(historyGeneration(tid) == generation,
			"canonical Claude user belongs to a stale history lineage");
		if (tid !in boundaryState)
			boundaryState[tid] = BoundaryReconcileState.init;
		auto state = &boundaryState[tid];
		assert(canonicalIdentity !in state.nonCanonicalLocalIdentities,
			"Claude user cannot be both canonical and non-canonical");
		// Only the first canonical row claims the registered send's echo.
		if (canonicalIdentity !in state.queueCanonicalIdentities)
		{
			state.queueCanonicalIdentities.insert(canonicalIdentity);
			state.queueCanonicalRows[jsonlRowDigest(row)] = true;
		}
	}

	/// Rule C (task 42281): only the final indexed member can publish a live
	/// Claude stop. The stream and file order then make earlier candidates
	/// impossible to match, so retire them together with the published pair.
	private void drainClaudeMessageBoundaries(int tid)
	{
		auto state = tid in boundaryState;
		if (state is null)
			return;
		enum kind = PersistedHistoryBoundaryKind.agent_turn;
		auto lives = kind in state.liveByKind;
		auto persisted = kind in state.persistedByKind;
		auto current = historyGeneration(tid);

		void dropStale(Candidate)(ref Candidate[] candidates)
		{
			foreach (candidate; candidates)
				assert(candidate.generation <= current,
					"history boundary candidate belongs to a future generation");
			while (candidates.length > 0 && candidates[0].generation < current)
				candidates = candidates[1 .. $];
		}

		if (lives !is null)
			dropStale(*lives);
		if (persisted !is null)
			dropStale(*persisted);
		if (lives is null || persisted is null)
			return;

		while ((*lives).length > 0 && (*persisted).length > 0)
		{
			bool published;
			foreach (j, live; *lives)
			{
				foreach (i, candidate; *persisted)
				{
					if (candidate.boundary.anchor != live.identity)
						continue;
					if (!candidate.unindexedLine.isNull)
						throw new ClaudeHistoryError("Claude assistant record requires apiBlockIndex",
							candidate.unindexedLine.get, "apiBlockIndex");
					// The 2.1.330 joined-text path strips apiBlockIndex.
					// The joined-mixed probe has an indexed tool in the same ID.
					if (candidate.joined)
						break;
					if (candidate.lastBlockIndex >= live.apiBlockCount)
						throw new ClaudeHistoryError("Claude persisted block index exceeds the live message",
							candidate.lastIndexedLine, "apiBlockIndex");
					if (candidate.lastBlockIndex != live.apiBlockCount - 1)
						break;
					*lives = (*lives)[j + 1 .. $];
					*persisted = (*persisted)[i + 1 .. $];
					resolveBoundary(tid, live.seq, candidate.boundary, current);
					published = true;
					break;
				}
				if (published)
					break;
			}
			if (!published)
				return;
		}
	}

	private static void absorbClaudeMember(ref PersistedBoundaryCandidate candidate,
		int firstBlockIndex, int lastBlockIndex, bool joined, int line)
	{
		if (joined)
			candidate.joined = true;
		else if (firstBlockIndex < 0)
			candidate.unindexedLine = line;
		else
		{
			if (firstBlockIndex <= candidate.lastBlockIndex)
				throw new ClaudeHistoryError("Claude persisted block indexes must strictly increase", line, "apiBlockIndex");
			candidate.lastBlockIndex = lastBlockIndex;
			candidate.lastIndexedLine = line;
		}
	}

	private bool claudeHistoryRejected(int tid)
	{
		auto generation = tid in rejectedHistoryGenerations;
		return generation !is null && *generation == historyGeneration(tid);
	}

	private ClaudeTranscriptFeed* attachedClaudeFeed(int tid)
	{
		auto feed = tid in claudeFeeds;
		if (feed !is null && feed.attached && feed.historyGeneration == historyGeneration(tid))
			return feed;
		return null;
	}

	private ClaudeTranscriptFeed* activeClaudeFeed(int tid)
	{
		return claudeHistoryRejected(tid) ? null : attachedClaudeFeed(tid);
	}

	bool latchClaudeHistoryRejection(int tid)
	{
		if (claudeHistoryRejected(tid))
			return false;
		// Boundary validation runs after admission and context for the input.
		// Rejection freezes subsequent processing.
		rejectedHistoryGenerations[tid] = historyGeneration(tid);
		if (auto state = tid in boundaryState)
		{
			state.liveByKind = null;
			state.persistedByKind = null;
			state.liveUsers = null;
			state.persistedUsers = null;
		}
		return true;
	}

	void rejectClaudeHistory(int tid, string body)
	{
		if (latchClaudeHistoryRejection(tid) && onHistoryError !is null)
			onHistoryError(tid, body);
	}

	private void drainLiveBoundaries(int tid, PersistedHistoryBoundaryKind kind)
	{
		import std.algorithm : startsWith;

		if (claudeHistoryRejected(tid))
			return;
		if (kind == PersistedHistoryBoundaryKind.agent_turn
			&& requireLiveContext(tid).agent.driver == AgentDriver.claude)
		{
			drainClaudeMessageBoundaries(tid);
			return;
		}
		while (true)
		{
			auto state = tid in boundaryState;
			if (state is null) return;
			auto lives = kind in (*state).liveByKind;
			auto persistedCandidates = kind in (*state).persistedByKind;
			if (lives is null || persistedCandidates is null || lives.length == 0
				|| persistedCandidates.length == 0) return;
			auto liveCandidates = (*lives).dup;
			auto candidates = (*persistedCandidates).dup;
			auto current = historyGeneration(tid);
			foreach (live; liveCandidates)
				assert(live.generation <= current,
					"history boundary candidate belongs to a future generation");
			ptrdiff_t liveIndex = -1;
			ptrdiff_t persistedIndex = -1;
			foreach (i, persisted; candidates)
			{
				assert(persisted.generation <= current,
					"history boundary candidate belongs to a future generation");
				if (persisted.generation < current)
					continue;
				foreach (j, live; liveCandidates)
				{
					if (live.generation == current && live.identity.length > 0
						&& persisted.boundary.anchor == live.identity)
					{
						liveIndex = cast(ptrdiff_t) j;
						persistedIndex = cast(ptrdiff_t) i;
						break;
					}
				}
				if (persistedIndex >= 0)
					break;
			}
			if (persistedIndex < 0)
			{
				if (liveCandidates[0].generation < current)
				{
					(*state).liveByKind[kind] = liveCandidates[1 .. $];
					continue;
				}
				foreach (j, live; liveCandidates)
				{
					if (live.generation != current || live.requiresExactIdentity)
						continue;
					foreach (i, persisted; candidates)
					{
						if (persisted.generation < current || persisted.requiresExactIdentity)
							continue;
						auto nativeRecord = !persisted.boundary.anchor.startsWith("enqueue-");
						if ((nativeRecord && persisted.boundary.anchor.startsWith("line:"))
							|| (nativeRecord && requireLiveContext(tid).agent.driver == AgentDriver.claude
								&& kind == PersistedHistoryBoundaryKind.user))
						{
							liveIndex = cast(ptrdiff_t) j;
							persistedIndex = cast(ptrdiff_t) i;
							break;
						}
					}
					if (persistedIndex >= 0)
						break;
				}
			}
			if (persistedIndex < 0) return;
			auto live = liveCandidates[cast(size_t) liveIndex];
			auto persisted = (*persistedCandidates)[cast(size_t) persistedIndex];
			LiveBoundaryCandidate[] remainingLives;
			foreach (i, candidate; liveCandidates)
				if (i != liveIndex)
					remainingLives ~= candidate;
			(*state).liveByKind[kind] = remainingLives;
			PersistedBoundaryCandidate[] remaining;
			foreach (i, candidate; candidates)
				if (i != persistedIndex)
					remaining ~= candidate;
			(*state).persistedByKind[kind] = remaining;
			resolveBoundary(tid, live.seq, persisted.boundary, live.generation);
		}
	}

	void invalidateLineage(int tid)
	{
		lineageGeneration[tid]++;
		auto context = tid in liveContexts;
		if (context !is null && context.agent.driver == AgentDriver.claude)
		{
			boundaryState.remove(tid);
			if (auto feed = tid in claudeFeeds)
				feed.attached = false;
		}
		else
			stopJsonlWatch(tid);
	}

	/// `knownResolution`, when present, is the resolution ensureHistoryLoadedForExit
	/// already resolved immediately before this call while loading the task's
	/// history for the first time; it is reused here instead of re-resolving.
	/// This is exclusively an exit-path call (task_runner.d's onExit is its
	/// only production caller): the post-exit config-only reset that follows
	/// it is the sole owner of the unavailable-history diagnostic, so neither
	/// this branch nor the fresh self-resolve branch below ever reports.
	void finalReconcileJsonlIfPresent(int tid,
		Nullable!TaskHistoryResolution knownResolution = Nullable!TaskHistoryResolution.init)
	{
		auto td = getTask(tid);
		assert(td !is null && td.history.isLoaded,
			"final JSONL reconciliation requires a loaded current task history");
		TaskHistoryResolution resolution;
		if (knownResolution.isNull)
		{
			resolution = resolveTaskHistory(tid);
			final switch (resolution.kind)
			{
			case TaskHistoryResolutionKind.noSession:
			case TaskHistoryResolutionKind.orphanAgent:
			case TaskHistoryResolutionKind.missingResource:
			case TaskHistoryResolutionKind.unavailable:
				return;
			case TaskHistoryResolutionKind.access:
				break;
			}
		}
		else
		{
			resolution = knownResolution.get;
			if (resolution.kind != TaskHistoryResolutionKind.access)
				return;
		}
		auto access = resolution.requireAccess();
		if (access.agent.driver == AgentDriver.claude)
		{
			if (!claudeHistoryRejected(tid))
				finalReconcileClaudeFeed(tid, access);
			return;
		}
		auto path = tid in jsonlPaths;
		if (path is null)
		{
			attachAndCatchUp(tid, access.path, false);
			return;
		}
		assert(*path == access.path,
			"Final JSONL reconciliation path does not match resolved history access");
		attachAndCatchUp(tid, *path, false);
	}

	private void finalReconcileClaudeFeed(int tid, HistoryAccess access)
	{
		string tail;
		auto content = readCompleteJsonl(access.path, tail);
		finalReconcileClaudeFeed(tid, access, content, content.length + tail.length);
	}

	private void finalReconcileClaudeFeed(int tid, HistoryAccess access, string content, size_t observedBytes)
	{
		auto rows = classifyClaudeFileRows(content, access.path);
		bool[int] inactive;
		try inactive = access.agent.inactiveHistoryLines(content, access.path, access.target);
		catch (ClaudeHistoryError error)
		{
			rejectClaudeHistory(tid, error.msg);
			return;
		}
		auto feed = tid in claudeFeeds;
		if (feed is null || !feed.attached)
		{
			auto context = liveContexts.get(tid,
				LiveHistoryContext(access.agent, access.profile, access.sessionId, true));
			attachClaudeFeed(tid, LiveHistoryWatchTarget(context, access.path), content, rows, inactive);
			if (auto attachedFeed = tid in claudeFeeds)
				storeSettledClaudePromptVerdict(tid, access.path, getTask(tid).history.lineage,
					content.length, observedBytes, attachedFeed.promptUuids);
			return;
		}

		resetClaudePromptUuids(tid, *feed, rows);
		storeSettledClaudePromptVerdict(tid, access.path, getTask(tid).history.lineage,
			content.length, observedBytes, feed.promptUuids);
		if (claudeHistoryRejected(tid))
			return;
		auto prefix = rows[0 .. feed.deliveredPrefixLength(rows)];
		if (!rebuildClaudeBoundaries(tid, *feed, prefix, inactive))
			return;
		ClaudeHistoryRowEligibility eligibility;
		if (!rebuildClaudeContextPrefix(tid, *feed, prefix, inactive, true, eligibility))
			return;
		ingestClaudeFileRows(tid, rows[prefix.length .. $], false, inactive, eligibility, prefix);
	}


	// Claude appends UUID-bearing rows serially and mirrors each appended chunk.
	// Finding a delivered row after an undelivered one breaks the prefix contract
	// and would leave live anchors inconsistent with replay.
	private void ingestClaudeFileRows(int tid, ClassifiedRow[] inputs,
		bool admitUuidless, const bool[int] inactive, ref ClaudeHistoryRowEligibility eligibility,
		const(ClassifiedRow)[] deliveredPrefix)
	{
		import std.format : format;

		auto feed = &claudeFeeds[tid];
		string firstUndelivered;
		bool[JsonlRowDigest] readDelivered;
		ClaudeHistoryRowEligibility delivery;
		foreach (ref input; deliveredPrefix)
			delivery.remember(input.probe.uuid, input.digest);
		foreach (ref input; inputs)
		{
			auto uuid = input.probe.uuid;
			bool admit;
			if (delivery.includes(input.row, false, uuid, input.digest))
			{
				delivery.remember(uuid, input.digest);
				if (uuid.length == 0)
					admit = admitUuidless;
				else if (feed.recordNew(input.digest))
				{
					if (firstUndelivered.length == 0)
						firstUndelivered = uuid;
					readDelivered[input.digest] = true;
					admit = true;
				}
				else if (firstUndelivered.length && input.digest !in readDelivered)
				{
					rejectClaudeHistory(tid, format("Claude transcript row %s was delivered before earlier row %s",
						uuid, firstUndelivered));
					return;
				}
			}
			if (includeClaudeContextRow(eligibility, input, (input.line in inactive) !is null)
				&& !ingestClaudeRow(tid, *feed, input, admit))
				return;
		}
		feed.mirrorContextEligibility = eligibility;
	}

	/// Check ownership before changing any local submission or boundary.
	private bool admitClaudeIdentityRow(int tid, const ref ClassifiedRow input, bool deliver)
	{
		if (!input.row.length || admitClaudeQueueRow is null)
			return true;
		auto feed = tid in claudeFeeds;
		if (input.probe.uuid.length)
		{
			if (input.digest in feed.seenUuidRows)
				return true;
			feed.seenUuidRows[input.digest] = true;
		}
		auto promptUuid = input.probe.kind == ClaudeCodeAgent.HistoryRowKind.prompt ? input.probe.uuid : null;
		return admitClaudeQueueRow(tid, input.row, input.line, !deliver, promptUuid);
	}

	private static ClassifiedRow[] classifyClaudeFileRows(string content, string path)
	{
		ClassifiedRow[] rows;
		int line;
		foreach (row; content.jsonlRows)
		{
			auto probe = row.length ? ClaudeCodeAgent.parseHistoryRow(row) : ClaudeCodeAgent.HistoryRow.init;
			ClaudeCodeAgent.requireHistoryStructure(probe, path, row, ++line);
			rows ~= ClassifiedRow(row, probe, line);
		}
		return rows;
	}


	void startClaudeFeed(int tid, ClaudeLaunchBaseline baseline)
	{
		startClaudeFeed(tid, resolveLiveHistoryWatch(tid).requireTarget(), baseline);
	}

	private void startClaudeFeed(int tid, LiveHistoryWatchTarget target, ClaudeLaunchBaseline baseline)
	{
		assert(target.context.agent.driver == AgentDriver.claude);
		assert(tid !in claudeFeeds);
		assert(baseline.path is null || baseline.path == target.path);
		attachLiveContext(tid, target.context);
		forgetClaudePromptVerdict(tid);
		if (claudeHistoryRejected(tid))
			return;

		auto rows = classifyClaudeFileRows(baseline.content, target.path);
		bool[int] inactive;
		try inactive = target.context.agent.inactiveHistoryLines(baseline.content, target.path);
		catch (ClaudeHistoryError error)
		{
			rejectClaudeHistory(tid, error.msg);
			return;
		}
		attachClaudeFeed(tid, target, baseline.content, rows, inactive);
	}

	private void attachClaudeFeed(int tid, LiveHistoryWatchTarget target, string content,
		ClassifiedRow[] rows, bool[int] inactive)
	{
		import std.algorithm : count, min;

		auto previous = tid in claudeFeeds;
		auto history = &getTask(tid).history();
		auto sameHistory = previous !is null && previous.historyGeneration == history.generation
			&& requireLiveContext(tid).sessionId == target.context.sessionId;
		attachLiveContext(tid, target.context);

		size_t prefixLength;
		if (sameHistory)
			prefixLength = previous.deliveredPrefixLength(rows);
		else
		{
			auto watermark = history.watermark;
			auto pos = target.context.resuming && !watermark.isDeferred
				? content.length : min(watermark.maxBytes, content.length);
			auto baseline = completeJsonlPrefix(content[0 .. cast(size_t) pos]);
			prefixLength = baseline.count('\n');
			claudeFeeds[tid] = ClaudeTranscriptFeed.init;
			// Replay's watermark can precede a suffix that changes the verdict.
			auto replayInactive = inactive;
			if (baseline.length != content.length)
			{
				try replayInactive = target.context.agent.inactiveHistoryLines(baseline, target.path);
				catch (ClaudeHistoryError error)
				{
					rejectClaudeHistory(tid, error.msg);
					return;
				}
			}
			// Seed the watermark prefix already replayed by history load using
			// replay's row eligibility and context projection. That projection
			// consults the display projection to determine ownership. A resumed
			// feed without a watermark seeds the delivery prefix instead.
			auto seed = &claudeFeeds[tid];
			ClaudeHistoryRowEligibility replayEligibility;
			foreach (ref input; rows[0 .. prefixLength])
				if (includeClaudeContextRow(replayEligibility, input, (input.line in replayInactive) !is null))
					seed.contextDiagnostics.take(seed.chains.translate(input.row, input.probe, input.line),
						input.probe.uuid, false);
		}
		auto feed = &claudeFeeds[tid];
		feed.historyGeneration = history.generation;
		feed.attached = true;
		feed.path = target.path;
		resetClaudePromptUuids(tid, *feed, rows, !sameHistory);
		if (claudeHistoryRejected(tid))
			return;
		if (!rebuildClaudeBoundaries(tid, *feed, rows[0 .. prefixLength], inactive))
			return;
		ClaudeHistoryRowEligibility eligibility;
		if (!rebuildClaudeContextPrefix(tid, *feed, rows[0 .. prefixLength], inactive, !sameHistory, eligibility))
			return;
		ingestClaudeFileRows(tid, rows[prefixLength .. $], true, inactive, eligibility, rows[0 .. prefixLength]);
	}

	private bool rebuildClaudeContextPrefix(int tid, ref ClaudeTranscriptFeed feed,
		const(ClassifiedRow)[] prefix, const bool[int] inactive, bool reserveIdentities,
		ref ClaudeHistoryRowEligibility eligibility)
	{
		getTask(tid).history.contextOrder.clearHolds();
		feed.chains = ClaudeContextChains.init;
		foreach (ref input; prefix)
		{
			if (reserveIdentities)
				feed.noteBaseline(input);
			auto isInactive = (input.line in inactive) !is null;
			if (includeClaudeContextRow(eligibility, input, isInactive))
			{
				if (reserveIdentities && !admitClaudeIdentityRow(tid, input, false))
					return false;
				publishClaudeContextRow(tid, feed, input, false);
			}
		}
		return true;
	}

	private bool rebuildClaudeBoundaries(int tid, ref ClaudeTranscriptFeed feed,
		const(ClassifiedRow)[] prefix, const bool[int] inactive)
	{
		struct PendingRebuild
		{
			bool[ClaudeBoundaryRow] previousRows;
			bool requiresExactIdentity;
			PersistedBoundaryCandidate candidate;
			bool retained;
		}

		auto generation = historyGeneration(tid);
		auto state = tid in boundaryState;
		// A replayed span is still pending only if it retains at least one
		// member of the candidate that was waiting for a live boundary.
		ClaudeBoundaryRow rebuildKey(PersistedHistoryBoundary boundary, ClaudeBoundaryRow row)
		{
			if (boundary.kind == PersistedHistoryBoundaryKind.agent_turn)
			{
				row = ClaudeBoundaryRow.init;
				row.uuid = boundary.anchor;
			}
			return row;
		}

		PendingRebuild[ClaudeBoundaryRow][PersistedHistoryBoundaryKind] pending;
		if (state !is null)
			foreach (kind, candidates; state.persistedByKind)
				foreach (ref candidate; candidates)
					if (candidate.generation == generation && candidate.claudeRows.length)
					{
						auto rebuild = &pending.require(kind).require(rebuildKey(candidate.boundary, candidate.claudeRows[0]));
						rebuild.requiresExactIdentity = candidate.requiresExactIdentity;
						foreach (row; candidate.claudeRows)
							rebuild.previousRows[row] = true;
					}

		ClaudeCodeAgent.HistoryMessageSequence messages;
		ClaudeCodeAgent.HistoryMessageLineage lineage;
		ClaudeHistoryRowEligibility eligibility;
		try
		{
			foreach (ref input; prefix)
			{
				if (!includeClaudeContextRow(eligibility, input, (input.line in inactive) !is null))
					continue;
				auto observesMessage = ClaudeCodeAgent.observeHistoryMessageRow(messages, lineage, input.row, input.probe, input.line);
				if (!pending.length || (input.probe.kind == ClaudeCodeAgent.HistoryRowKind.assistant && !observesMessage))
					continue;
				ClaudeCodeAgent.visitPersistedHistoryRow(input.probe, input.line,
					(boundary, firstBlockIndex, lastBlockIndex, joined) {
						auto byAnchor = boundary.kind in pending;
						if (byAnchor is null)
							return;
						auto row = ClaudeBoundaryRow(input);
						auto rebuild = rebuildKey(boundary, row) in *byAnchor;
						if (rebuild is null)
							return;
						auto candidate = &rebuild.candidate;
						if (!candidate.claudeRows.length)
							*candidate = PersistedBoundaryCandidate(boundary,
								rebuild.requiresExactIdentity, generation);
						candidate.claudeRows ~= row;
						rebuild.retained |= (row in rebuild.previousRows) !is null;
						if (boundary.kind == PersistedHistoryBoundaryKind.agent_turn)
							absorbClaudeMember(*candidate, firstBlockIndex, lastBlockIndex, joined, boundary.sourceLine);
					});
			}
		}
		catch (ClaudeHistoryError error)
		{
			rejectClaudeHistory(tid, error.msg);
			return false;
		}
		feed.messages = messages;
		if (state !is null)
		{
			if (!feed.messages.continues(state.liveMessageAnchor))
				state.liveMessageAnchor = null;
			foreach (kind, ref candidates; state.persistedByKind)
			{
				PersistedBoundaryCandidate[] retained;
				if (auto byAnchor = kind in pending)
					foreach (ref previous; candidates)
						if (previous.generation == generation && previous.claudeRows.length)
							if (auto rebuild = rebuildKey(previous.boundary, previous.claudeRows[0]) in *byAnchor)
								if (rebuild.retained)
									retained ~= rebuild.candidate;
				candidates = retained;
			}
		}
		return true;
	}

	private void resetClaudePromptUuids(int tid, ref ClaudeTranscriptFeed feed,
		const(ClassifiedRow)[] rows, bool reportAll = false)
	{
		ClaudeCodeAgent.HistoryPromptUuids uuids;
		string[] newlyAmbiguous;
		foreach (ref input; rows)
			if (uuids.observe(input) && (reportAll || !feed.promptUuids.ambiguous(input.probe.uuid)))
				newlyAmbiguous ~= input.probe.uuid;
		feed.promptUuids = uuids;
		feed.promptRevision = ++claudePromptRevision;
		reportNewAmbiguousClaudePrompts(tid, newlyAmbiguous);
	}

	private void observeClaudePromptUuids(int tid, ref ClaudeTranscriptFeed feed,
		const(ClassifiedRow)[] inputs)
	{
		string[] newlyAmbiguous;
		foreach (ref input; inputs)
			if (feed.promptUuids.observe(input))
				newlyAmbiguous ~= input.probe.uuid;
		if (newlyAmbiguous.length)
			feed.promptRevision = ++claudePromptRevision;
		reportNewAmbiguousClaudePrompts(tid, newlyAmbiguous);
	}

	private ClaudeCodeAgent.HistoryPromptUuids refreshSettledClaudePromptVerdict(int tid, string path)
	{
		version (Windows) import cydo.foundation.platform.fs : isMissingPathError;
		else import core.stdc.errno : ENOENT;
		import std.exception : ErrnoException;
		import std.file : FileException;
		import cydo.foundation.platform.fs : getSize = pathSize;
		import std.utf : validate;

		auto verdict = claudePromptVerdict(tid, path);
		if (verdict is null)
		{
			storeSettledClaudePromptVerdict(tid, path, getTask(tid).history.lineage, 0, 0,
				ClaudeCodeAgent.HistoryPromptUuids.init);
			verdict = &claudePromptVerdicts[tid];
		}

		string[] newlyAmbiguous;
		string scan;
		auto completeBytes = verdict.completeBytes;
		auto observedBytes = verdict.observedBytes;
		ulong size;
		try size = getSize(path);
		catch (FileException e)
		{
			version (Windows) bool missing = isMissingPathError(e.errno);
			else bool missing = e.errno == ENOENT;
			if (!missing)
				throw e;
			forgetClaudePromptVerdict(tid);
			return ClaudeCodeAgent.HistoryPromptUuids.init;
		}
		assert(size >= observedBytes, "Claude transcript shrank without a history lineage reset");
		if (size > observedBytes)
		{
			string content;
			try
			{
				auto file = File(path, "rb");
				file.seek(completeBytes);
				version (unittest) ++claudePromptVerdictReads;
				content = cast(string) file.rawRead(new ubyte[cast(size_t) (size - completeBytes)]);
			}
			catch (ErrnoException e)
			{
				version (Windows)
					throw new ErrnoException(path, e.errno);
				else
					throw new FileException(path, e.errno);
			}
			assert(content.length == size - completeBytes,
				"Claude transcript shrank during verdict refresh");
			scan = completeJsonlPrefix(content);
			completeBytes += scan.length;
			observedBytes = cast(size_t) size;
		}
		validate(scan);
		foreach (row; scan.jsonlRows)
		{
			if (!row.length)
				continue;
			auto input = ClassifiedRow(row, ClaudeCodeAgent.parseHistoryRow(row));
			if (verdict.uuids.observe(input))
				newlyAmbiguous ~= input.probe.uuid;
		}
		verdict.revision = ++claudePromptRevision;
		verdict.completeBytes = completeBytes;
		verdict.observedBytes = observedBytes;
		auto uuids = verdict.uuids;
		if (newlyAmbiguous.length && onClaudePromptUuidsBecameAmbiguous !is null)
			onClaudePromptUuidsBecameAmbiguous(tid, newlyAmbiguous);
		return uuids;
	}

	private void reportNewAmbiguousClaudePrompts(int tid, const(string)[] newlyAmbiguous)
	{
		if (!newlyAmbiguous.length)
			return;
		if (auto state = tid in boundaryState)
			foreach (uuid; newlyAmbiguous)
			{
				if (uuid !in state.liveClaudeUserUuids)
					continue;
				rejectAmbiguousClaudeEcho(tid, uuid);
				return;
			}
		if (onClaudePromptUuidsBecameAmbiguous !is null)
			onClaudePromptUuidsBecameAmbiguous(tid, newlyAmbiguous);
	}

	private void rejectAmbiguousClaudeEcho(int tid, string uuid)
	{
		rejectClaudeHistory(tid, "Claude live prompt echoed an ambiguous transcript UUID: " ~ uuid);
	}

	ClaudeCodeAgent.HistoryPromptUuids persistedClaudeUserUuids(int tid)
	{
		auto resolution = resolveTaskHistory(tid);
		if (resolution.kind != TaskHistoryResolutionKind.access)
			return ClaudeCodeAgent.HistoryPromptUuids.init;
		auto access = resolution.requireAccess();
		if (auto feed = activeClaudeFeed(tid))
			if (feed.path == access.path)
				return feed.promptUuids;
		if (tid in liveContexts)
		{
			version (Windows) import cydo.foundation.platform.fs : isMissingPathError;
			else import core.stdc.errno : ENOENT;
			import std.file : FileException, read;

			string content;
			try content = cast(string) read(access.path);
			catch (FileException e)
			{
				version (Windows) bool missing = isMissingPathError(e.errno);
				else bool missing = e.errno == ENOENT;
				if (!missing)
					throw e;
				return ClaudeCodeAgent.HistoryPromptUuids.init;
			}
			return ClaudeCodeAgent.historyPromptUuids(completeJsonlPrefix(content));
		}
		return refreshSettledClaudePromptVerdict(tid, access.path);
	}

	private bool rebaseClaudeAtRetraction(int tid, ref ClaudeTranscriptFeed feed,
		ref ClassifiedRow input, out bool[int] inactive)
	{
		if (!input.probe.uuid.length)
		{
			rejectClaudeHistory(tid, "Claude retraction row has no UUID");
			return false;
		}

		version (unittest) ++claudeRetractionReads;
		auto content = readCompleteJsonl(feed.path);
		// The digest is new to the feed, so the first copy is the one being
		// ingested. Later copies have yet to arrive on the mirror.
		string prefix;
		foreach (line; content.jsonlRows)
		{
			if (line == input.row)
			{
				auto end = line.ptr - content.ptr + line.length;
				end += content[end] == '\r' ? 2 : 1;
				prefix = content[0 .. end];
				break;
			}
		}
		if (prefix is null)
		{
			rejectClaudeHistory(tid, "Claude retraction row is missing from its transcript");
			return false;
		}

		try inactive = requireLiveContext(tid).agent.inactiveHistoryLines(prefix, feed.path);
		catch (ClaudeHistoryError error)
		{
			rejectClaudeHistory(tid, error.msg);
			return false;
		}
		auto rows = classifyClaudeFileRows(prefix, feed.path);
		resetClaudePromptUuids(tid, feed, rows);
		if (claudeHistoryRejected(tid))
			return false;
		auto beforeRetraction = rows[0 .. $ - 1];
		if (!rebuildClaudeBoundaries(tid, feed, beforeRetraction, inactive))
			return false;
		feed.mirrorContextEligibility = ClaudeHistoryRowEligibility.init;
		if (!rebuildClaudeContextPrefix(tid, feed, beforeRetraction, inactive, false,
			feed.mirrorContextEligibility))
			return false;
		input = rows[$ - 1];
		return true;
	}

	void ingestMirrorRows(int tid, const(string)[] rows)
	{
		import std.algorithm : canFind;
		import std.exception : enforce;

		if (claudeHistoryRejected(tid))
			return;
		auto feed = tid in claudeFeeds;
		auto attached = feed !is null && feed.attached;
		ClassifiedRow[] inputs;
		foreach (row; rows)
		{
			auto probe = ClaudeCodeAgent.parseHistoryRow(row);
			enforce(!probe.invalidJson, probe.structuralError);
			inputs ~= ClassifiedRow(row, probe);
		}

		auto rewound = attached && inputs.canFind!((ref input) {
			auto rewound = input.probe.wire.rewound.json;
			return !input.probe.structuralError.length && input.probe.type == "last-prompt"
				&& rewound.length && rewound[0] == 't';
		});
		if (rewound)
		{
			rejectClaudeHistory(tid, "Claude rewound the conversation without a CyDo rewind request");
			return;
		}
		if (attached)
			observeClaudePromptUuids(tid, *feed, inputs);

		if (claudeHistoryRejected(tid))
			return;
		foreach (i, ref input; inputs)
		{
			if (!attached)
				continue;
			bool[int] inactive;
			// A repeat's withdrawal was applied at its first copy.
			if (!input.probe.structuralError.length && input.probe.retractedMessageUuids.length
				&& input.digest !in feed.fedRows)
			{
				if (!rebaseClaudeAtRetraction(tid, *feed, input, inactive))
					return;
				observeClaudePromptUuids(tid, *feed, inputs[i + 1 .. $]);
				if (claudeHistoryRejected(tid))
					return;
			}
			bool deliver = !input.probe.uuid.length || feed.recordNew(input.digest);
			auto isInactive = input.line > 0 && (input.line in inactive) !is null;
			if (deliver)
			{
				if (includeClaudeContextRow(feed.mirrorContextEligibility, input, isInactive)
					&& !ingestClaudeRow(tid, *feed, input, true))
					return;
			}
			else if (!isInactive && !admitClaudeIdentityRow(tid, input, false))
				return;
		}
	}

	private static bool includeClaudeContextRow(ref ClaudeHistoryRowEligibility eligibility,
		const ref ClassifiedRow input, bool inactive)
	{
		if (!replayHistoryRowEligible(input.row, inactive, false))
			return false;
		auto wire = &input.probe.wire;
		auto identity = ClaudeHistoryRowEligibility.contextIdentity(input.probe,
			ClaudeCodeAgent.transcriptUuid(wire.operation), ClaudeCodeAgent.transcriptUuid(wire.reason),
			ClaudeCodeAgent.transcriptUuid(wire.commandUuid));
		if (!eligibility.includes(input.row, inactive, identity, input.digest))
			return false;
		eligibility.remember(identity, input.digest);
		return true;
	}

	private void publishClaudeContextRow(int tid, ref ClaudeTranscriptFeed feed,
		const ref ClassifiedRow input, bool delivered = true)
	{
		import cydo.foundation.json : JSONOptional, JSONPartial, jsonParse;
		assert(feed.attached);
		assert(feed.historyGeneration == getTask(tid).history.generation,
			"Claude transcript feed belongs to a different history generation");
		auto events = feed.contextDiagnostics.take(feed.chains.translate(input.row, input.probe, input.line),
			input.probe.uuid, delivered);
		@JSONPartial static struct Identity
		{
			string type;
			@JSONOptional string uuid;
		}
		auto order = &getTask(tid).history.contextOrder;
		size_t count;
		foreach (ref event; events)
		{
			auto identity = jsonParse!Identity(event.translated);
			if (identity.type != "agent/context" || !order.isPublished(identity.uuid))
			{
				// Published events outlive the transcript read buffer.
				event.raw = event.raw.idup;
				events[count++] = event;
			}
		}
		events = events[0 .. count];
		if (onClaudeTranscriptRow !is null && (delivered || events.length))
			onClaudeTranscriptRow(tid, input.row, events);
	}

	/// The live stream has consumed every row through this rewind marker;
	/// later frames are appended after it.
	void attachClaudeRewindPrefix(int tid, string prefix)
	{
		import std.exception : enforce;

		auto target = resolveLiveHistoryWatch(tid).requireTarget();
		assert(target.context.agent.driver == AgentDriver.claude);
		auto rows = classifyClaudeFileRows(prefix, target.path);
		auto inactive = target.context.agent.inactiveHistoryLines(prefix, target.path);
		attachClaudeFeed(tid, target, prefix, rows, inactive);
		enforce(!claudeHistoryRejected(tid), "Claude rejected the confirmed rewind prefix");
	}

	/// Attach the live feed for file-backed boundary tracking.
	void startJsonlWatch(int tid)
	{
		import cydo.foundation.platform.fs : exists = pathExists;
		import std.path : baseName, dirName;
		import std.logger : tracef;

		if (tid in jsonlWatches)
			return;
		auto resolution = resolveLiveHistoryWatch(tid);
		if (resolution.kind == LiveHistoryWatchResolutionKind.noLiveBinding
			|| !hasPersistedBoundaryOperations(resolution.requireContext().agent.driver))
			return;
		final switch (resolution.kind)
		{
		case LiveHistoryWatchResolutionKind.noLiveBinding:
			return;
		case LiveHistoryWatchResolutionKind.awaitingPath:
			assert(resolution.requireContext().agent.driver != AgentDriver.claude);
			attachLiveContext(tid, resolution.requireContext());
			scheduleWatchRetry(tid);
			return;
		case LiveHistoryWatchResolutionKind.target:
			break;
		}
		auto target = resolution.requireTarget();
		// Claude feeds attach once at init from the launch baseline.
		if (target.context.agent.driver == AgentDriver.claude)
			return;
		attachLiveContext(tid, target.context);
		auto jsonlPath = target.path;
		tracef("[jsonl] startJsonlWatch tid=%d sessionId=%s jsonlPath=%s exists=%s",
			tid, target.context.sessionId, jsonlPath, exists(jsonlPath));

		if (auto t = tid in jsonlRetryTimers)
		{
			(*t).cancel();
			jsonlRetryTimers.remove(tid);
		}

		if (exists(jsonlPath))
		{
			watchJsonlFile(tid, target);
		}
		else
		{
			// File doesn't exist yet — watch directory for its creation.
			auto dirPath = dirName(jsonlPath);
			auto fileName = baseName(jsonlPath);
			if (!exists(dirPath))
			{
				scheduleWatchRetry(tid);
				return;
			}
			auto generation = lineageGeneration.get(tid, 0);
			jsonlWatches[tid] = watches.add(dirPath, WatchEvents.create,
				(in char[] name)
				{
					if (lineageGeneration.get(tid, 0) == generation && name == fileName)
					{
						// File appeared — switch to file watch
						if (auto h = tid in jsonlWatches)
						{
							watches.remove(*h);
							jsonlWatches.remove(tid);
						}
						watchJsonlFile(tid, target);
					}
				}
			);
		}
	}

	/// Establish the lineage cursor, register the watch, then consume every
	/// complete line visible after registration.  Watching is an optimization
	/// for later growth; this catch-up is the correctness boundary.
	private void attachAndCatchUp(int tid, string jsonlPath, bool installWatch = true)
	{
		auto context = tid in liveContexts;
		assert(context is null || context.agent.driver != AgentDriver.claude);
		jsonlPaths[tid] = jsonlPath;
		if (tid !in jsonlReadPos)
		{
			import std.file : read;
			import cydo.foundation.platform.fs : getSize = pathSize;
			auto watermark = getTask(tid).history.watermark;
			// The history store loads complete lines within a snapshot's byte
			// limit. Leave an unfinished record for the tail to read in full.
			auto pos = watermark.maxBytes;
			if (context is null || (context.resuming && !watermark.isDeferred))
				pos = getSize(jsonlPath);
			string prefix;
			if (pos > 0)
				prefix = completeJsonlPrefix(cast(string) read(jsonlPath, cast(size_t) pos));
			int lines = 0;
			foreach (_; prefix.jsonlRows)
				lines++;
			jsonlReadPos[tid] = prefix.length;
			jsonlLineCount[tid] = lines;
		}
		if (installWatch && tid !in jsonlWatches)
		{
			auto generation = lineageGeneration.get(tid, 0);
			jsonlWatches[tid] = watches.add(jsonlPath, WatchEvents.modify,
				(in char[] name)
				{
					if (lineageGeneration.get(tid, 0) == generation)
						processNewJsonlContent(tid, jsonlPath);
				}
			);
		}
		processNewJsonlContent(tid, jsonlPath);
	}

	void watchJsonlFile(int tid, LiveHistoryWatchTarget watchedTarget)
	{
		attachAndCatchUp(tid, watchedTarget.path);
	}

	/// Read new content from the JSONL file and reconcile persisted boundaries.
	void processNewJsonlContent(int tid, string jsonlPath)
	{
		import std.array : array;
		import cydo.foundation.platform.fs : exists = pathExists, getSize = pathSize;
		import std.logger : tracef;
		auto context = tid in liveContexts;
		assert(context is null || context.agent.driver != AgentDriver.claude);
		if (jsonlPath.length == 0 || !exists(jsonlPath))
		{
			tracef("[jsonl] processNewJsonlContent tid=%d: path missing/nonexistent: %s", tid, jsonlPath);
			return;
		}
		auto fileSize = getSize(jsonlPath);
		auto lastPos = jsonlReadPos.get(tid, 0);
		if (fileSize < lastPos)
		{
			tracef("[jsonl] processNewJsonlContent tid=%d: file shrank (was %d, now %d)", tid, lastPos, fileSize);
			onLineageInvalidated(tid);
			return;
		}
		if (fileSize <= lastPos)
			return;

		auto f = File(jsonlPath, "r");
		f.seek(lastPos);
		char[] buf;
		buf.length = cast(size_t)(fileSize - lastPos);
		auto got = f.rawRead(buf);
		auto newContent = cast(string) got;
		auto completeContent = completeJsonlPrefix(newContent);
		auto completeBytes = completeContent.length;
		if (completeBytes == 0)
			return;
		jsonlReadPos[tid] = lastPos + completeContent.length;
		if (tid !in boundaryState)
			boundaryState[tid] = BoundaryReconcileState.init;
		boundaryState[tid].partialLine = cast(ubyte[]) newContent[completeBytes .. $].dup;

		auto lineOffset = jsonlLineCount.get(tid, 0);
		auto rows = completeContent.jsonlRows.array;
		jsonlLineCount[tid] = lineOffset + cast(int) rows.length;
		ingestPersistedRows(tid, rows, lineOffset + 1);
	}

	private bool ingestClaudeRow(int tid, ref ClaudeTranscriptFeed feed, const ref ClassifiedRow input,
		bool delivered)
	{
		if (tid !in boundaryState)
			boundaryState[tid] = BoundaryReconcileState.init;
		try
		{
			PersistedBoundaryCandidate candidate;
			bool hasBoundary, continuation;
			if (feed.messages.endsAt(input.probe.kind))
			{
				// A persisted span can close before all live blocks are present.
				feed.messages.close();
				boundaryState[tid].liveMessageAnchor = null;
			}
			ClaudeCodeAgent.visitPersistedHistoryRow(input.probe, input.line,
				(boundary, firstBlockIndex, lastBlockIndex, joinedApiReply) {
					if (boundary.kind == PersistedHistoryBoundaryKind.provisional_user)
						return;
					candidate = PersistedBoundaryCandidate(boundary, false, historyGeneration(tid));
					candidate.claudeRows ~= ClaudeBoundaryRow(input);
					hasBoundary = true;
					if (boundary.kind == PersistedHistoryBoundaryKind.agent_turn)
					{
						continuation = feed.messages.observe(boundary.anchor, boundary.sourceLine,
							firstBlockIndex >= 0 || joinedApiReply);
						if (!delivered)
							return;
						auto state = &boundaryState[tid];
						if (continuation && state.liveMessageAnchor == boundary.anchor)
						{
							foreach (ref pending; state.persistedByKind[boundary.kind])
								if (pending.boundary.anchor == boundary.anchor
									&& pending.generation == candidate.generation)
								{
									candidate = pending;
									candidate.claudeRows ~= ClaudeBoundaryRow(input);
									absorbClaudeMember(candidate, firstBlockIndex, lastBlockIndex,
										joinedApiReply, boundary.sourceLine);
									pending = candidate;
									return;
								}
							throw new ClaudeHistoryError("Claude assistant record arrived after boundary publication",
								boundary.sourceLine, "message.id");
						}
						continuation = false;
						state.liveMessageAnchor = boundary.anchor;
						absorbClaudeMember(candidate, firstBlockIndex, lastBlockIndex,
							joinedApiReply, boundary.sourceLine);
					}
				});
			if (!admitClaudeIdentityRow(tid, input, delivered))
				return false;
			if (delivered)
				registerPersistedUser(tid, input);
			publishClaudeContextRow(tid, feed, input, delivered);
			if (delivered && input.probe.isForkable() && onUndoHistoryAppended !is null)
				onUndoHistoryAppended(tid);
			if (delivered && hasBoundary)
			{
				auto state = &boundaryState[tid];
				auto boundary = candidate.boundary;
				if (!continuation)
				{
					candidate.requiresExactIdentity = (input.digest in state.queueCanonicalRows) !is null;
					state.persistedByKind[boundary.kind] ~= candidate;
				}
				drainLiveBoundaries(tid, boundary.kind);
			}
			return !claudeHistoryRejected(tid);
		}
		catch (ClaudeHistoryError error)
		{
			rejectClaudeHistory(tid, error.msg);
			return false;
		}
	}

	private void ingestPersistedRows(int tid, const(string)[] rows, int firstLine)
	{
		import std.algorithm : any;
		import std.array : join;

		auto context = requireLiveContext(tid);
		auto agent = context.agent;
		if (onPersistedHistoryPrompt !is null && getTask(tid).agentSessionId.length == 0
			&& rows.any!(row => agent.isHistoryPrompt(row)))
			onPersistedHistoryPrompt(tid, context.sessionId);
		auto state = &boundaryState[tid];
		foreach (boundary; agent.extractPersistedHistoryBoundaries(rows.join("\n") ~ "\n", firstLine - 1))
		{
			state.persistedByKind[boundary.kind] ~= PersistedBoundaryCandidate(
				boundary, false, historyGeneration(tid));
			drainLiveBoundaries(tid, boundary.kind);
		}
		if (onUndoHistoryAppended !is null && rows.any!(row => agent.isForkableLine(row)))
			onUndoHistoryAppended(tid);
	}

	/// Stop all JSONL watches during shutdown.
	void stopAllWatches()
	{
		foreach (tid; jsonlWatches.keys)
			stopJsonlWatch(tid);
		foreach (tid; jsonlRetryTimers.keys)
			stopJsonlWatch(tid);
		foreach (tid; claudeFeeds.keys)
			stopJsonlWatch(tid);
		claudePromptVerdicts = null;
	}

	/// Stop watching the JSONL file for a task.
	void stopJsonlWatch(int tid)
	{
		if (auto t = tid in jsonlRetryTimers)
		{
			(*t).cancel();
			jsonlRetryTimers.remove(tid);
		}
		if (auto h = tid in jsonlWatches)
		{
			watches.remove(*h);
			jsonlWatches.remove(tid);
		}
		claudeFeeds.remove(tid);
		jsonlReadPos.remove(tid);
		jsonlPaths.remove(tid);
		liveContexts.remove(tid);
		jsonlLineCount.remove(tid);
		boundaryState.remove(tid);
	}

	private void resolveBoundary(int tid, size_t seq, PersistedHistoryBoundary boundary,
		ulong generation)
	{
		if (onBoundaryResolved is null)
			return;
		if (boundary.kind == PersistedHistoryBoundaryKind.user)
			if (auto feed = activeClaudeFeed(tid))
				if (feed.promptUuids.ambiguous(boundary.anchor))
				{
					// Matching has already consumed both candidates. Ambiguous
					// prompts can match but must never publish a boundary.
					if (onClaudePromptBoundaryWithheld !is null)
						onClaudePromptBoundaryWithheld(tid, seq);
					return;
				}
		if (boundaryHasCheckpoint(requireLiveContext(tid).agent.driver, boundary.kind))
			boundary.checkpointUuid = getTask(tid).visibleTurnAnchors.checkpointUuidForAnchor(boundary.anchor);
		onBoundaryResolved(tid, seq, HistoryBoundary(boundary.anchor,
			boundary.kind == PersistedHistoryBoundaryKind.user
				? HistoryBoundaryKind.user
				: boundary.kind == PersistedHistoryBoundaryKind.provisional_user
					? HistoryBoundaryKind.provisional_user : HistoryBoundaryKind.agent_turn,
			boundary.checkpointUuid), generation);
	}
}

version (unittest)
private void setTestLiveContext(ref JsonlTracker tracker, int tid,
	Agent agent, bool resuming = false)
{
	import cydo.runtime.launch.types : NativeHistoryProfile;

	tracker.liveContexts[tid] = LiveHistoryContext(agent,
		NativeHistoryProfile(agent.driver, "/tmp"), "session", resuming);
}

version (unittest)
private void startTestClaudeFeed(ref JsonlTracker tracker, int tid, string path = null)
{
	TestDir scratch;
	if (path is null)
	{
		scratch = TestDir("jt");
		path = buildPath(scratch.path, "mirror.jsonl");
	}
	auto context = tracker.liveContexts[tid];
	tracker.startClaudeFeed(tid, LiveHistoryWatchTarget(context, path), ClaudeLaunchBaseline.read(path));
}

version (unittest)
private void assertDetachedBoundaryState(const ref JsonlTracker.BoundaryReconcileState state,
	const(void)[][] forbidden)
{
	import std.traits : FieldNameTuple;
	import cydo.foundation.testing.ownership : assertDetachedSlices;

	static foreach (field; FieldNameTuple!(JsonlTracker.BoundaryReconcileState))
		static if (field != "persistedUsers")
			assertDetachedSlices(__traits(getMember, state, field), forbidden);
	foreach (uuid, ref user; state.persistedUsers)
	{
		assertDetachedSlices(uuid, forbidden);
		// Large owned D arrays may start after the GC allocation's array metadata.
		foreach (value; [user.row, user.event])
		{
			if (!value.length)
				continue;
			const begin = cast(size_t) value.ptr;
			const end = begin + value.length;
			foreach (buffer; forbidden)
			{
				const other = cast(size_t) buffer.ptr;
				assert(!buffer.length || end <= other || begin >= other + buffer.length,
					"buffered Claude user retains a transcript buffer");
			}
		}
	}
}

version (unittest)
private struct ClaudeUserEnrichmentTrackerTest
{
	enum uuid = "00000000-0000-4000-8000-000000000001";
	enum live = `{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg","uuid":"` ~ ClaudeUserEnrichmentTrackerTest.uuid ~ `","is_synthetic":true,"content":[{"type":"text","text":"Earlier conversation"}]}`;
	enum row = `{"type":"user","uuid":"` ~ ClaudeUserEnrichmentTrackerTest.uuid ~ `","isCompactSummary":true,"message":{"role":"user","content":"Earlier conversation"}}`;

	JsonlTracker tracker;
	TaskData* task;
	TestDir scratch;
	string path;
	size_t[] matched;
	string[] errors;

	void start(bool fileFirst = false)
	{
		import std.file : write;
		import cydo.foundation.json : jsonParse;
		import cydo.protocol : ItemStartedEvent;

		scratch = TestDir("jt");
		path = buildPath(scratch.path, "history.jsonl");
		write(path, fileFirst ? row ~ "\n" : "");
		task = new TaskData(1, "", "");
		task.history.reset(Watermark.none());
		tracker.getTask = (int) => task;
		tracker.historyGeneration = (int) => task.history.generation;
		tracker.onHistoryError = (int tid, string body) {
			assert(tid == 1);
			errors ~= body;
		};
		tracker.onLivePersistedUserRow = (int tid, size_t seq, string event, string raw, ulong stamp) {
			assert(tid == 1 && stamp == task.history.generation);
			assert(raw == row && jsonParse!ItemStartedEvent(event).isCompactSummary);
			matched ~= seq;
		};
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent);
		startTestClaudeFeed(tracker, 1, path);
	}

	void echo(size_t seq = 5, string event = live)
	{
		tracker.noteLiveBoundaryCandidate(1, seq, event);
	}

	void ingest(string data = row)
	{
		tracker.ingestMirrorRows(1, [data]);
	}
}

version (unittest)
@("Claude user enrichment pairs the same UUID once in either delivery order and on attach catch-up")
unittest
{
	foreach (first; ["stdout", "mirror", "file"])
	{
		ClaudeUserEnrichmentTrackerTest f;
		f.start(first == "file");
		if (first == "stdout")
			f.echo();
		if (first == "mirror")
			f.ingest();
		assert(f.matched.length == 0 && f.errors.length == 0, first);
		if (first == "stdout")
			f.ingest();
		else
			f.echo();
		assert(f.matched == [cast(size_t) 5], first);
		f.ingest();
		assert(f.matched == [cast(size_t) 5] && f.errors.length == 0, first);
	}
}

version (unittest)
@("Claude merged user rows consume matching stdout without enrichment")
unittest
{
	ClaudeUserEnrichmentTrackerTest f;
	f.start();
	f.echo();
	f.ingest(f.row[0 .. $ - 1] ~ `,"mergedSendUuids":["00000000-0000-4000-8000-000000000002","00000000-0000-4000-8000-000000000003"]}`);
	assert(f.matched.length == 0 && f.errors.length == 0);
	assert(f.tracker.boundaryState[1].persistedUsers[f.uuid].event is null);
}

version (unittest)
@("Claude nested, pending and unsequenced stdout and tool-result-only rows do not pair")
unittest
{
	foreach (field; [`"parent_tool_use_id":"tool"`, `"is_sidechain":true`, `"pending":true`, ""])
	{
		ClaudeUserEnrichmentTrackerTest f;
		f.start();
		f.echo(field.length ? 5 : size_t.max, field.length ? f.live[0 .. $ - 1] ~ "," ~ field ~ "}" : f.live);
		f.ingest();
		assert(f.matched.length == 0 && f.errors.length == 0, field);
		f.echo(6);
		assert(f.matched == [cast(size_t) 6] && f.errors.length == 0, field);
	}

	ClaudeUserEnrichmentTrackerTest f;
	f.start();
	f.ingest(`{"type":"user","uuid":"` ~ ClaudeUserEnrichmentTrackerTest.uuid ~ `","message":{"content":[{"type":"tool_result","tool_use_id":"tool","content":"ok"}]}}`);
	f.echo();
	assert(f.matched.length == 0 && f.errors.length == 0);
}

version (unittest)
@("Claude rejects a second stdout echo or distinct persisted row for a consumed user UUID")
unittest
{
	import std.algorithm : canFind;

	foreach (stdout; [false, true])
	{
		ClaudeUserEnrichmentTrackerTest f;
		f.start();
		f.echo();
		f.ingest();
		assert(f.matched.length == 1 && f.errors.length == 0);
		if (stdout)
			f.echo(6);
		else
			f.ingest(f.row[0 .. $ - 1] ~ `,"timestamp":"2026-12-19T16:08:53.047Z"}`);
		assert(f.tracker.claudeHistoryRejected(1));
		assert(f.errors.length == 1 && f.errors[0].canFind(f.uuid));
		assert(f.tracker.boundaryState[1].liveUsers.length == 0
			&& f.tracker.boundaryState[1].persistedUsers.length == 0);
		f.echo(7);
		f.ingest(`{"type":"user","uuid":"later","message":{"content":"Next"}}`);
		assert(f.errors.length == 1 && f.matched.length == 1);
	}
}

version (unittest)
@("Claude user enrichment drops stale matches and clears both directions on lineage invalidation")
unittest
{
	foreach (stdoutFirst; [false, true])
	{
		ClaudeUserEnrichmentTrackerTest f;
		f.start();
		if (stdoutFirst)
			f.echo();
		else
			f.ingest();
		f.task.history.reset(Watermark.none());
		// Attach the empty file to the new generation without invalidating the candidates.
		auto target = LiveHistoryWatchTarget(f.tracker.liveContexts[1], f.path);
		f.tracker.attachClaudeFeed(1, target, null, null, null);
		if (stdoutFirst)
			f.ingest();
		else
			f.echo();
		assert(f.matched.length == 0 && f.errors.length == 0);
		assert(f.tracker.boundaryState[1].liveUsers.length + f.tracker.boundaryState[1].persistedUsers.length == 1);
		f.tracker.invalidateLineage(1);
		assert(1 !in f.tracker.boundaryState);
	}
}

version (unittest)
@("Claude user enrichment rejects a merge mismatch without changing the stored event")
unittest
{
	import std.algorithm : canFind;
	import cydo.agent.drivers.claude_history_user : mergePersistedUserMessage;
	import cydo.domain.tasks.model : HistoryStore;

	ClaudeUserEnrichmentTrackerTest f;
	f.start();
	HistoryStore history;
	history.reset(Watermark.none());
	enum mismatched = `{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg","uuid":"` ~ ClaudeUserEnrichmentTrackerTest.uuid ~ `","is_synthetic":true,"content":[{"type":"text","text":"Different summary"}]}`;
	enum envelope = `{"event":` ~ mismatched ~ "}";
	auto seq = history.appendLive(Data(envelope), "raw");
	f.tracker.onLivePersistedUserRow = (int, size_t target, string persisted, string raw, ulong) {
		assert(target == seq);
		auto merged = mergePersistedUserMessage(mismatched, persisted);
		history.enrichUserAt(target, Data(`{"event":` ~ merged ~ "}"), raw);
	};
	f.echo(seq, mismatched);
	f.ingest();
	assert(f.tracker.claudeHistoryRejected(1));
	assert(f.errors.length == 1 && f.errors[0].canFind(f.uuid) && f.errors[0].canFind("content"));
	assert(cast(string) history[seq].toGC() == envelope && history.rawAt(seq) == "raw");
}

unittest
{
	assert(JsonlTracker.boundaryHasCheckpoint(AgentDriver.claude,
		PersistedHistoryBoundaryKind.user));
	assert(!JsonlTracker.boundaryHasCheckpoint(AgentDriver.claude,
		PersistedHistoryBoundaryKind.agent_turn));
	assert(!JsonlTracker.boundaryHasCheckpoint(AgentDriver.codex,
		PersistedHistoryBoundaryKind.user));
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.conv : to;
	auto tasks = [1: TaskData(1, "", "")];
	JsonlTracker tracker;
	tracker.getTask = (int tid) => &tasks[tid];
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.historyGeneration = (int) => 0;
	string[] resolved;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		resolved ~= boundary.anchor ~ ":" ~ to!string(seq);
	};
	tracker.boundaryState[1] = JsonlTracker.BoundaryReconcileState.init;
	tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.user] = [
		JsonlTracker.LiveBoundaryCandidate(3, PersistedHistoryBoundaryKind.user, "bootstrap", 0),
		JsonlTracker.LiveBoundaryCandidate(10, PersistedHistoryBoundaryKind.user, "second", 0),
		JsonlTracker.LiveBoundaryCandidate(17, PersistedHistoryBoundaryKind.user, "third", 0),
	];
	tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user] = [
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("second", PersistedHistoryBoundaryKind.user, null), false, 0),
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("third", PersistedHistoryBoundaryKind.user, null), false, 0),
	];
	tracker.drainLiveBoundaries(1, PersistedHistoryBoundaryKind.user);
	assert(resolved == ["second:10", "third:17"]);
	auto pending = tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.user];
	assert(pending.length == 1 && pending[0].identity == "bootstrap");
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.conv : to;
	TaskData task = TaskData(1, "", "");
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.historyGeneration = (int) => 0;
	string[] resolved;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		resolved ~= boundary.anchor ~ ":" ~ to!string(seq);
	};
	tracker.boundaryState[1] = JsonlTracker.BoundaryReconcileState.init;
	tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("line:4",
			PersistedHistoryBoundaryKind.user, null, 4), false, 0);
	tracker.noteLiveBoundaryCandidate(1, 4,
		`{"type":"item/started","item_type":"user_message","uuid":"live-user","meta":[{"label":"Session start: agentic"}]}`);
	assert(resolved == ["line:4:4"]);
}

@("Claude API request routing metadata produces no mirror events")
unittest
{
	import std.algorithm : canFind;
	import std.file : write;

	// Mirrored row from stream-348.jsonl.gz, with the credential replaced.
	enum credential = "routing-credential-sentinel";
	enum route = `{"type":"api-request-route","provider":"customEndpoint","credential":"` ~ credential
		~ `","sessionId":"f0976789-22ea-458c-8bfb-b99321fd796c"}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "mirror.jsonl");
	write(path, "");

	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, 1, path);

	string[] observedRows, published;
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[] events) {
		observedRows ~= row;
		foreach (ref event; events)
			published ~= event.translated;
	};
	write(path, route ~ "\n");
	tracker.ingestMirrorRows(1, [route]);

	assert(observedRows == [route]);
	assert(!published.canFind!(event => event.canFind(credential)));
	assert(published.length == 0);
}

@("Claude persisted prompt waits for its own stdout after a meta user")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.conv : to;

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	startTestClaudeFeed(tracker, 1);
	string[] resolved;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		resolved ~= boundary.anchor ~ ":" ~ to!string(seq);
	};

	tracker.noteLiveBoundaryCandidate(1, 4,
		`{"type":"item/started","item_type":"user_message","uuid":"M","is_meta":true}`);
	tracker.ingestMirrorRows(1, [
		`{"type":"user","uuid":"M","isMeta":true,"message":{"role":"user","content":"Meta user"}}`]);
	assert(resolved.length == 0, "Mirroring M must leave the boundary unresolved");

	tracker.ingestMirrorRows(1, [
		`{"type":"user","uuid":"P","message":{"role":"user","content":"Canonical prompt"}}`]);
	auto beforePromptStdout = resolved.dup;
	tracker.noteLiveBoundaryCandidate(1, 9,
		`{"type":"item/started","item_type":"user_message","uuid":"P"}`);

	assert(beforePromptStdout.length == 0,
		"Resolution before P stdout: " ~ beforePromptStdout.to!string
		~ "; resolutions after P stdout: " ~ resolved.to!string);
	assert(resolved == ["P:9"], "P must resolve exactly once at its own stdout sequence");
}

@("Fresh Claude attachment waits for the mirror of an already persisted prompt")
unittest
{
	import std.file : remove, write;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-attach.jsonl");
	enum initRow = `{"type":"system","subtype":"init"}`;
	enum prompt = `{"type":"user","uuid":"df9fe96a-5ba5-4188-8ad9-ef654a518202","message":{"role":"user","content":"saved"}}`;
	write(path, initRow ~ "\n" ~ prompt ~ "\n");
	scope(exit) remove(path);
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.historyGeneration = (int) => task.history.generation;
	string[] resolved;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary b, ulong) { resolved ~= b.anchor; };
	string[] lines;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { lines ~= row; };
	tracker.noteLiveBoundaryCandidate(1, 0,
		`{"type":"item/started","item_type":"user_message","uuid":"df9fe96a-5ba5-4188-8ad9-ef654a518202"}`);
	tracker.startClaudeFeed(1, LiveHistoryWatchTarget(tracker.liveContexts[1], path),
		ClaudeLaunchBaseline.fresh());
	assert(!resolved.length && !lines.length);
	tracker.ingestMirrorRows(1, [initRow, prompt]);
	assert(lines == [initRow, prompt]);
	tracker.stopJsonlWatch(1);
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent(), true);
	startTestClaudeFeed(tracker, 1, path);
	tracker.ingestMirrorRows(1, [prompt]);
	assert(lines == [initRow, prompt]);
	assert(resolved == ["df9fe96a-5ba5-4188-8ad9-ef654a518202"]);
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-fresh-claude.jsonl");
	write(path, `{"type":"queue-operation","operation":"enqueue"}` ~ "\n"
		~ `{"type":"user","uuid":"first-user","message":{"role":"user","content":"hello"}}` ~ "\n");
	scope(exit) remove(path);

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	string[] published;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		assert(seq == 4);
		assert(boundary.kind == HistoryBoundaryKind.user);

		published ~= boundary.anchor;
	};

	startTestClaudeFeed(tracker, 1, path);
	assert(published.length == 0);
	tracker.noteLiveBoundaryCandidate(1, 4,
		`{"type":"item/started","item_type":"user_message","uuid":"first-user"}`);
	assert(published == ["first-user"]);
}

@("Claude publishes the user checkpoint UUID in either arrival order")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum uuid = "2f9b69a2-fb3d-4d54-b5ce-169ea80ebfd9";
	enum row = `{"type":"user","uuid":"` ~ uuid ~ `","message":{"role":"user","content":"hello"}}`;
	foreach (transcriptFirst; [false, true])
	{
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		startTestClaudeFeed(tracker, 1);
		string[] publishedCheckpoints;
		tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
			assert(seq == 4);
			assert(boundary.kind == HistoryBoundaryKind.user);
			assert(boundary.anchor == uuid);

			publishedCheckpoints ~= boundary.checkpoint_uuid;
		};

		if (transcriptFirst)
			tracker.ingestMirrorRows(1, [row]);
		assert(publishedCheckpoints.length == 0);

		task.visibleTurnAnchors.registerVisibleTurnAnchor(4, true, false, uuid, uuid, false);
		tracker.noteLiveBoundaryCandidate(1, 4,
			`{"type":"item/started","item_type":"user_message","uuid":"` ~ uuid ~ `"}`);
		if (!transcriptFirst)
		{
			assert(publishedCheckpoints.length == 0);
			tracker.ingestMirrorRows(1, [row]);
		}

		tracker.ingestMirrorRows(1, [row]);
		assert(publishedCheckpoints.length == 1);
		assert(publishedCheckpoints[0] == uuid, transcriptFirst
			? "Transcript-first boundary must publish the Claude checkpoint UUID"
			: "Stdout-first boundary must publish the Claude checkpoint UUID");
	}
}

@("Resumed Claude attachment deduplicates its baseline against the mirror")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-resumed.jsonl");
	enum oldUser = `{"type":"user","uuid":"old-user","message":{"role":"user","content":"hi"}}`;
	enum newRow = `{"type":"attachment","uuid":"new-attachment","attachment":{"type":"queued_command"}}`;
	write(path, `{"type":"system","subtype":"init"}` ~ "\n" ~ oldUser ~ "\n");
	scope(exit) remove(path);

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent(), true);
	string[] rows;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { rows ~= row; };
	tracker.onBoundaryResolved = (int, size_t, HistoryBoundary, ulong) {
		assert(false, "resumed attachment must not resolve a pre-existing boundary");
	};
	tracker.noteLiveBoundaryCandidate(1, 4,
		`{"type":"item/started","item_type":"user_message","uuid":"live-user"}`);

	startTestClaudeFeed(tracker, 1, path);
	assert(rows.length == 0);
	tracker.ingestMirrorRows(1, [oldUser, newRow]);
	assert(rows == [newRow]);
}

@("Resumed reload loads the deferred prefix and ingests the rest")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.workflow.history.jsonl_store : loadTaskHistory, translateTestHistoryRow;
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-reload-watermark.jsonl");
	auto persisted = `{"type":"system","subtype":"init"}` ~ "\n\n";
	auto user = `{"type":"user","uuid":"old-user","message":{"role":"user","content":"hi"}}`;
	write(path, persisted ~ user ~ "\n");
	scope(exit) remove(path);

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.atBytes(persisted.length));
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent(), true);
	string[] publishedRows;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { publishedRows ~= row; };

	startTestClaudeFeed(tracker, 1, path);
	assert(publishedRows == [user]);
	task.history.load((ulong maxBytes) {
		auto loaded = loadTaskHistory(1, path, translateTestHistoryRow, maxBytes);
		assert(loaded.rawSource == [persisted[0 .. $ - 2]]);
		return loaded;
	});
}

@("Resumed attachment ingests the whole file when it appears after an unreadable snapshot")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.file : exists, remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-unreadable-watermark.jsonl");
	assert(!exists(path));
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.unreadable());

	auto first = `{"type":"system","uuid":"init-row","subtype":"init"}`;
	auto second = `{"type":"user","uuid":"old-user","message":{"role":"user","content":"hi"}}`;
	write(path, first ~ "\n" ~ second ~ "\n");
	scope(exit) remove(path);

	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent(), true);
	string[] lines;
	tracker.onClaudeTranscriptRow = (int, string line, TranslatedEvent[]) { lines ~= line; };

	startTestClaudeFeed(tracker, 1, path);
	assert(lines == [first, second]);
}

version (unittest)
private void checkSplitRecordAttachment(string path, Watermark watermark,
	string firstPrefix, string[] expectedLines)
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.file : remove, write;

	write(path, firstPrefix);
	scope(exit) remove(path);
	TaskData task = TaskData(1, "", "");
	task.history.reset(watermark);
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent(), true);
	string[] lines;
	tracker.onClaudeTranscriptRow = (int, string line, TranslatedEvent[]) { lines ~= line; };

	startTestClaudeFeed(tracker, 1, path);
	assert(lines.length == 0);
	tracker.ingestMirrorRows(1, expectedLines);
	assert(lines == expectedLines);
}

@("Resumed attachment leaves a partial record for the mirror when split at attach-time EOF")
unittest
{
	auto prefix = `{"type":"system","uuid":"init-row","subtype":`;
	auto suffix = `"init"}`;
	auto second = `{"type":"user","uuid":"old-user","message":{"role":"user","content":"hi"}}`;
	auto scratch = TestDir("jt");
	checkSplitRecordAttachment(buildPath(scratch.path, "history.jsonl"),
		Watermark.none(), prefix, [prefix ~ suffix, second]);
}

@("Resumed attachment leaves a partial record for the mirror when split by a deferred watermark")
unittest
{
	auto prefix = `{"type":"system","uuid":"init-row",`;
	auto atAttach = prefix ~ `"subtype":`;
	auto suffix = `"init"}`;
	auto second = `{"type":"user","uuid":"old-user","message":{"role":"user","content":"hi"}}`;
	auto scratch = TestDir("jt");
	checkSplitRecordAttachment(buildPath(scratch.path, "history.jsonl"),
		Watermark.atBytes(prefix.length), atAttach,
		[atAttach ~ suffix, second]);
}

@("Deferred load excludes a record whose newline falls beyond the watermark")
unittest
{
	import cydo.workflow.history.jsonl_store : loadTaskHistory, translateTestHistoryRow;
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-deferred-partial.jsonl");
	auto first = `{"type":"system","subtype":"init"}`;
	auto second = `{"type":"user","uuid":"old-user","message":{"role":"user","content":"hi"}}`;
	auto prefix = first ~ "\n" ~ second;
	write(path, prefix ~ "\n");
	scope(exit) remove(path);

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.atBytes(prefix.length));
	task.history.load((ulong maxBytes) {
		auto loaded = loadTaskHistory(1, path, translateTestHistoryRow, maxBytes);
		assert(loaded.rawSource == [first]);
		return loaded;
	});
}

unittest
{
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.resolveTaskHistory = (int) => TaskHistoryResolution.noSession();
	tracker.finalReconcileJsonlIfPresent(1);
	assert(1 !in tracker.jsonlPaths);
}

@("Claude attach deduplicates its baseline and suffix before visiting physical boundaries")
unittest
{
	import std.json : parseJSON;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.file : getSize, remove, write;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.agent.contract : HistoryAccess;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-attach-duplicates.jsonl");
	enum baseline = `{"type":"user","uuid":"baseline","message":{"content":"old"}}`;
	enum attachment = `{"type":"attachment","uuid":"attachment","parentUuid":"baseline","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum legacy = `{"type":"user","message":{"content":"legacy prompt"}}`;
	enum torn = `{"type":"user","message":{"content":"` ~ "\xC3";
	write(path, baseline ~ "\n" ~ baseline ~ "\n" ~ attachment ~ "\n"
		~ attachment ~ "\n" ~ legacy ~ "\n" ~ torn);
	scope(exit) remove(path);

	auto agent = new ClaudeCodeAgent();
	TaskData replayTask = TaskData(1, "", "");
	replayTask.history.reset(Watermark.atBytes(getSize(path)));
	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &replayTask,
		resolveTaskHistory: (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, NativeHistoryProfile(agent.driver, "/tmp"), "session", path)),
		normalizeKnownSystemMessageMeta: (string translated, int) => translated,
		broadcastHistoryOperations: (int) {},
		makeTaskDiagnosticEventJson: delegate string(string subject, string body) {
			assert(0, subject ~ ": " ~ body);
		},
	));
	pipeline.ensureHistoryLoaded(1);
	ClaudeContextKey[] replayed;
	foreach (ref const(Data) entry; replayTask.history)
		replayed ~= claudeContextKeys(parseJSON(cast(string) entry.toGC())["event"]);
	assert(replayed == [ClaudeContextKey("attachment", "message", "baseline", "baseline")]);

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.atBytes(baseline.length + 1));
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, agent, true);
	string[] rows;
	string[] resolved;
	size_t duplicateDiagnostics;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[] events) {
		if (row == attachment)
		{
			assert(events.length == 1);
			auto event = parseJSON(events[0].translated);
			if (event["type"].str == "agent/unrecognized")
			{
				++duplicateDiagnostics;
				return;
			}
			assert(claudeContextKeys(event) == replayed,
				"attached context must retain the owner and setup anchor from stored replay");
		}
		rows ~= row;
	};
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		assert(rows == [attachment, legacy]);
		assert(seq == 7);
		resolved ~= boundary.anchor;
	};
	tracker.noteLiveBoundaryCandidate(1, 7,
		`{"type":"item/started","item_type":"user_message","uuid":"line:5"}`);

	startTestClaudeFeed(tracker, 1, path);
	tracker.ingestMirrorRows(1, [baseline, attachment]);
	assert(rows == [attachment, legacy]);
	assert(resolved == ["line:5"]);
	assert(duplicateDiagnostics == 1);
}

@("Claude exit reconciles unmirrored UUIDs and resolves pending boundaries")
unittest
{
	import std.json : parseJSON;
	import std.file : remove, write;
	import std.conv : to;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.agent.contract : HistoryAccess;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-final-flush.jsonl");
	enum baseline = `{"type":"user","uuid":"baseline","message":{"content":"old"}}`;
	enum mirrored = `{"type":"attachment","uuid":"mirrored","attachment":{"type":"queued_command"}}`;
	enum uuidless = `{"type":"user","message":{"content":"legacy prompt"}}`;
	enum prompt = `{"type":"user","uuid":"saved","message":{"content":"saved"}}`;
	enum assistant = `{"type":"assistant","uuid":"block","apiBlockIndex":0,"message":{"id":"reply","content":[{"type":"text","text":"fixture"}]}}`;
	write(path, baseline ~ "\n");
	scope(exit) remove(path);

	TaskData task = TaskData(1, "", "");
	task.agentSessionId = "session";
	task.history.reset(Watermark.none());
	auto agent = new ClaudeCodeAgent();
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	setTestLiveContext(tracker, 1, agent, true);
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
		HistoryAccess(agent, NativeHistoryProfile(agent.driver, "/tmp"), "session", path));
	string[] rows;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { rows ~= row; };
	string[] resolved;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {

		resolved ~= boundary.anchor ~ ":" ~ to!string(seq);
	};

	startTestClaudeFeed(tracker, 1, path);
	tracker.ingestMirrorRows(1, [mirrored]);
	tracker.noteLiveBoundaryCandidate(1, 3,
		`{"type":"item/started","item_type":"user_message","uuid":"saved"}`);
	tracker.noteLiveBoundaryCandidate(1, 7,
		`{"type":"turn/stop","uuid":"reply","api_block_count":1}`);
	File(path, "a").write(mirrored ~ "\n" ~ uuidless ~ "\n" ~ prompt ~ "\n" ~ assistant
		~ "\n" ~ `{"type":"user","message":{"content":"` ~ "\xC3");
	assert(rows == [mirrored]);
	assert(resolved.length == 0);

	foreach (_; 0 .. 2)
	{
		tracker.finalReconcileJsonlIfPresent(1);
		assert(rows == [mirrored, prompt, assistant]);
		assert(resolved == ["saved:3", "reply:7"]);
	}

	tracker.stopJsonlWatch(1);
	setTestLiveContext(tracker, 1, agent, true);
	auto nextBaseline = prompt ~ "\n" ~ assistant ~ "\n";
	write(path, nextBaseline);
	startTestClaudeFeed(tracker, 1, path);
	enum child = `{"type":"attachment","uuid":"exit-child","parentUuid":"saved","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[] events) {
		assert(row == child);
		assert(events.length == 1);
		auto event = parseJSON(events[0].translated);
		assert(event["type"].str == "agent/context");
		assert(event["owner"]["kind"].str == "message" && event["owner"]["id"].str == "saved");
		rows ~= row;
	};
	tracker.ingestMirrorRows(1, [child]);
	assert(rows == [mirrored, prompt, assistant, child]);
}

// Regression for the onExit sequence in task_runner.d: ensureHistoryLoadedForExit
// followed immediately by finalReconcileJsonlIfPresent(tid, itsReturnValue),
// for a task whose history was never loaded during its live session and
// whose native JSONL is unavailable at exit, must never report — that is the
// exclusive job of the post-exit config-only reset that runs after this pair
// (HistoryLineage.resetHistoryWatermark), which is the sole owner of the diagnostic for
// the exit sequence.
unittest
{
	import cydo.agent.contract : UnavailableHistory, UnavailableHistoryKind;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

	TaskData task = TaskData(1, "", "");

	auto unavailable = TaskHistoryResolution.unavailable(UnavailableHistory(
		UnavailableHistoryKind.context, "claude", "session-1",
		"The derived history file does not exist"));
	task.history.reset(Watermark.unreadable());

	import cydo.domain.storage.persistence : LoadedHistory;
	int reportCount;
	void reportUnavailableHistory(int tid, const ref TaskHistoryResolution resolution)
	{
		reportCount++;
		task.history.reset(Watermark.unreadable());
		task.history.load((ulong) => LoadedHistory.init);
	}

	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task,
		resolveTaskHistory: (int) => unavailable,
		reportUnavailableHistory: &reportUnavailableHistory,
	));

	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.resolveTaskHistory = (int) => unavailable;

	assert(!task.history.isLoaded);
	auto historyResolution = pipeline.ensureHistoryLoadedForExit(1);
	assert(task.history.isLoaded);
	assert(reportCount == 0, "ensureHistoryLoadedForExit must not report; the "
		~ "post-exit reset owns the diagnostic");

	// Mirrors task_runner.d's onExit: finalReconcileJsonlIfPresent receives
	// the resolution ensureHistoryLoadedForExit just resolved, and must not
	// report it either.
	tracker.finalReconcileJsonlIfPresent(1, historyResolution);
	assert(reportCount == 0, "finalReconcileJsonlIfPresent must not report a "
		~ "resolution reused from ensureHistoryLoadedForExit");
}

// Positive-contract counterpart to the exit-path regression above:
// ensureHistoryLoaded (the reporting variant, used outside the exit sequence
// by handleRequestHistory and the edit-message flows) must still report an
// unavailable resolution exactly once, since it is the sole reporter for
// those callers.
unittest
{
	import cydo.domain.storage.persistence : LoadedHistory;
	import cydo.agent.contract : UnavailableHistory, UnavailableHistoryKind;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

	TaskData task = TaskData(1, "", "");

	auto unavailable = TaskHistoryResolution.unavailable(UnavailableHistory(
		UnavailableHistoryKind.context, "claude", "session-1",
		"The derived history file does not exist"));
	task.history.reset(Watermark.unreadable());

	int reportCount;
	void reportUnavailableHistory(int tid, const ref TaskHistoryResolution resolution)
	{
		reportCount++;
		task.history.reset(Watermark.unreadable());
		task.history.load((ulong) => LoadedHistory.init);
	}

	auto pipeline = new HistoryEventPipeline(HistoryEventPipelineHost(
		getTask: (int) => &task,
		resolveTaskHistory: (int) => unavailable,
		reportUnavailableHistory: &reportUnavailableHistory,
	));

	assert(!task.history.isLoaded);
	auto historyResolution = pipeline.ensureHistoryLoaded(1);
	assert(task.history.isLoaded);
	assert(reportCount == 1, "ensureHistoryLoaded should report exactly once");
	assert(!historyResolution.isNull);
	assert(historyResolution.get.kind == TaskHistoryResolutionKind.unavailable);
}

// A task whose history was already loaded before onExit runs (ensureHistoryLoadedForExit
// short-circuits, returning no resolution) must still have finalReconcileJsonlIfPresent
// resolve fresh, but — being exit-path exclusive — must not report it either;
// JsonlTracker has no reportUnavailableHistory delegate at all, so a report
// here would be a null-delegate crash rather than a silently swallowed call.
unittest
{
	import cydo.domain.storage.persistence : LoadedHistory;
	import cydo.agent.contract : UnavailableHistory, UnavailableHistoryKind;

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.unreadable());
	task.history.load((ulong) => LoadedHistory.init);
	assert(task.history.isLoaded);

	auto unavailable = TaskHistoryResolution.unavailable(UnavailableHistory(
		UnavailableHistoryKind.context, "claude", "session-1",
		"The derived history file does not exist"));

	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.resolveTaskHistory = (int) => unavailable;

	auto generationBefore = task.history.generation;
	tracker.finalReconcileJsonlIfPresent(1);
	assert(task.history.isLoaded);
	assert(task.history.generation == generationBefore,
		"the unavailable arm must leave history untouched");
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.exception : assertThrown;
	import core.exception : AssertError;
	import std.conv : to;
	auto tasks = [1: TaskData(1, "", ""), 2: TaskData(2, "", ""), 3: TaskData(3, "", "")];
	JsonlTracker tracker;
	tracker.getTask = (int tid) => &tasks[tid];
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	setTestLiveContext(tracker, 2, new ClaudeCodeAgent());
	setTestLiveContext(tracker, 3, new ClaudeCodeAgent());
	ulong current = 2;
	tracker.historyGeneration = (int) => current;
	string[] resolved;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		resolved ~= boundary.anchor ~ ":" ~ to!string(seq);
	};
	tracker.boundaryState[1] = JsonlTracker.BoundaryReconcileState.init;
	auto staleLive = JsonlTracker.LiveBoundaryCandidate(1, PersistedHistoryBoundaryKind.user, "old", 1);
	auto currentLive = JsonlTracker.LiveBoundaryCandidate(2, PersistedHistoryBoundaryKind.user, "new", 2);
	auto stalePersisted = JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("old", PersistedHistoryBoundaryKind.user, null), false, 1);
	auto currentPersisted = JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("new", PersistedHistoryBoundaryKind.user, null), false, 2);
	tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.user] ~= [staleLive, currentLive];
	tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user] ~= [stalePersisted, currentPersisted];
	tracker.drainLiveBoundaries(1, PersistedHistoryBoundaryKind.user);
	assert(resolved == ["new:2"]);
	tracker.boundaryState[2] = JsonlTracker.BoundaryReconcileState.init;
	tracker.boundaryState[2].liveByKind[PersistedHistoryBoundaryKind.user] ~= currentLive;
	tracker.boundaryState[2].persistedByKind[PersistedHistoryBoundaryKind.user] ~= stalePersisted;
	tracker.boundaryState[2].persistedByKind[PersistedHistoryBoundaryKind.user] ~= currentPersisted;
	tracker.drainLiveBoundaries(2, PersistedHistoryBoundaryKind.user);
	assert(resolved == ["new:2", "new:2"]);
	tracker.boundaryState[3] = JsonlTracker.BoundaryReconcileState.init;
	tracker.boundaryState[3].liveByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.LiveBoundaryCandidate(3, PersistedHistoryBoundaryKind.user, "future", 3);
	tracker.boundaryState[3].persistedByKind[PersistedHistoryBoundaryKind.user] ~= currentPersisted;
	assertThrown!AssertError(tracker.drainLiveBoundaries(3, PersistedHistoryBoundaryKind.user));
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.conv : to;
	// A boundary pair can be captured before a reset but resolved only after it.
	// Publication must reject that old lineage and accept a replacement pair.
	TaskData task = TaskData(1, "", "");
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	task.history.reset(Watermark.none());
	tracker.historyGeneration = (int) => task.history.generation;
	string[] resolved;
	tracker.onBoundaryResolved = (int tid, size_t seq, HistoryBoundary boundary, ulong generation) {
		if (tracker.historyGeneration(tid) == generation)
			resolved ~= boundary.anchor ~ ":" ~ to!string(seq);
	};
	auto stale = task.history.generation;
	tracker.boundaryState[1] = JsonlTracker.BoundaryReconcileState.init;
	tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.LiveBoundaryCandidate(12, PersistedHistoryBoundaryKind.user, "stale", stale);
	tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("stale",
			PersistedHistoryBoundaryKind.user, null), false, stale);
	task.history.reset(Watermark.none());
	tracker.drainLiveBoundaries(1, PersistedHistoryBoundaryKind.user);
	assert(resolved.length == 0);

	auto current = task.history.generation;
	tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.LiveBoundaryCandidate(1, PersistedHistoryBoundaryKind.user, "current", current);
	tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("current",
			PersistedHistoryBoundaryKind.user, null), false, current);
	tracker.drainLiveBoundaries(1, PersistedHistoryBoundaryKind.user);
	assert(resolved == ["current:1"]);
}

unittest
{
	import std.conv : to;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	string[] resolved;
	auto tasks = [1: TaskData(1, "", ""), 3: TaskData(3, "", ""), 5: TaskData(5, "", "")];
	JsonlTracker tracker;
	tracker.getTask = (int tid) => &tasks[tid];
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.historyGeneration = (int) => 0;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		resolved ~= boundary.anchor ~ ":" ~ to!string(seq);
	};
	// Live callback first: the canonical persisted identity resolves the queued live event.
	tracker.noteLiveBoundaryCandidate(1, 7,
		`{"type":"item/started","item_type":"user_message","uuid":"u"}`);
	assert(tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.user].length == 1);
	tracker.invalidateLineage(1);
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.historyGeneration = (int) => 0;
	tracker.noteLiveBoundaryCandidate(1, 7,
		`{"type":"item/started","item_type":"user_message","uuid":"u","meta":null}`);
	assert(tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.user].length == 1);
	tracker.invalidateLineage(1);
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.historyGeneration = (int) => 0;

	// Live callback first: the canonical persisted identity resolves the queued live event.
	tracker.noteLiveBoundaryCandidate(1, 7,
		`{"type":"item/started","item_type":"user_message","uuid":"u"}`);
	tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("u", PersistedHistoryBoundaryKind.user, null), false, 0);
	tracker.drainLiveBoundaries(1, PersistedHistoryBoundaryKind.user);
	assert(resolved == ["u:7"]);
	assert(tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.user].length == 0);
	assert(tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user].length == 0);

	// Persisted callback first: noteLiveBoundaryCandidate drains the matching canonical queue.
	setTestLiveContext(tracker, 2, new ClaudeCodeAgent());
	tracker.boundaryState[2] = JsonlTracker.BoundaryReconcileState.init;
	tracker.boundaryState[2].persistedByKind[PersistedHistoryBoundaryKind.agent_turn] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("turn", PersistedHistoryBoundaryKind.agent_turn, null), false, 0, 0);
	tracker.noteLiveBoundaryCandidate(2, 8, `{"type":"turn/stop","uuid":"turn","api_block_count":1}`);
	assert(resolved == ["u:7", "turn:8"]);
	assert(tracker.boundaryState[2].liveByKind[PersistedHistoryBoundaryKind.agent_turn].length == 0);
	assert(tracker.boundaryState[2].persistedByKind[PersistedHistoryBoundaryKind.agent_turn].length == 0);

	// Line anchors have no shared identity and drain FIFO in either callback order.
	setTestLiveContext(tracker, 3, new ClaudeCodeAgent());
	tracker.boundaryState[3] = JsonlTracker.BoundaryReconcileState.init;
	tracker.boundaryState[3].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("line:10", PersistedHistoryBoundaryKind.user, null), false, 0);
	tracker.noteLiveBoundaryCandidate(3, 9,
		`{"type":"item/started","item_type":"user_message"}`);
	assert(resolved == ["u:7", "turn:8", "line:10:9"]);

	// Claude turn stops require a message id and cannot pair with another id.
	setTestLiveContext(tracker, 4, new ClaudeCodeAgent());
	tracker.boundaryState[4] = JsonlTracker.BoundaryReconcileState.init;
	import core.exception : AssertError;
	bool rejectedEmptyIdentity;
	try tracker.noteLiveBoundaryCandidate(4, 10, `{"type":"turn/stop"}`);
	catch (AssertError) rejectedEmptyIdentity = true;
	assert(rejectedEmptyIdentity);
	tracker.boundaryState[4].liveByKind[PersistedHistoryBoundaryKind.agent_turn] ~=
		JsonlTracker.LiveBoundaryCandidate(10, PersistedHistoryBoundaryKind.agent_turn, "X", 0);
	tracker.boundaryState[4].persistedByKind[PersistedHistoryBoundaryKind.agent_turn] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("Y", PersistedHistoryBoundaryKind.agent_turn, null), false, 0);
	tracker.drainLiveBoundaries(4, PersistedHistoryBoundaryKind.agent_turn);
	assert(tracker.boundaryState[4].liveByKind[PersistedHistoryBoundaryKind.agent_turn].length == 1);
	assert(tracker.boundaryState[4].persistedByKind[PersistedHistoryBoundaryKind.agent_turn].length == 1);

	setTestLiveContext(tracker, 5, new ClaudeCodeAgent());
	tracker.boundaryState[5] = JsonlTracker.BoundaryReconcileState.init;
	tracker.boundaryState[5].liveByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.LiveBoundaryCandidate(11, PersistedHistoryBoundaryKind.user, "user-a", 0);
	tracker.boundaryState[5].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("user-b", PersistedHistoryBoundaryKind.user, null), false, 0);
	tracker.drainLiveBoundaries(5, PersistedHistoryBoundaryKind.user);
	assert(resolved[$ - 1] == "user-b:11");
}

unittest
{
	import core.exception : AssertError;
	import std.conv : to;
	import std.exception : assertThrown;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto tasks = [1: TaskData(1, "", ""), 2: TaskData(2, "", ""),
		4: TaskData(4, "", ""), 6: TaskData(6, "", "")];
	JsonlTracker tracker;
	tracker.getTask = (int tid) => &tasks[tid];
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.historyGeneration = (int) => 0;
	string[] resolved;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		resolved ~= boundary.anchor ~ ":" ~ to!string(seq);
	};

	// A registered local candidate cannot consume an unrelated ordinary user;
	// that ordinary pair remains eligible for Claude's existing FIFO path.
	tracker.noteLiveBoundaryCandidate(1, 7,
		`{"type":"item/started","item_type":"user_message","uuid":"echo-native"}`,
		null, 0, true);
	tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("ordinary",
			PersistedHistoryBoundaryKind.user, null), false, 0);
	tracker.noteLiveBoundaryCandidate(1, 8,
		`{"type":"item/started","item_type":"user_message","uuid":"other"}`);
	assert(resolved == ["ordinary:8"]);

	// Live-first and tail-first association require the canonical UUID and
	// each candidate resolves exactly once.
	tracker.noteQueueCanonicalIdentity(1, "echo-native", "row-echo-native", 0);
	tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("echo-native",
			PersistedHistoryBoundaryKind.user, null), true, 0);
	tracker.drainLiveBoundaries(1, PersistedHistoryBoundaryKind.user);
	assert(resolved == ["ordinary:8", "echo-native:7"]);
	tracker.drainLiveBoundaries(1, PersistedHistoryBoundaryKind.user);
	assert(resolved == ["ordinary:8", "echo-native:7"]);

	setTestLiveContext(tracker, 2, new ClaudeCodeAgent());
	tracker.noteQueueCanonicalIdentity(2, "echo-native-2", "row-echo-native-2", 0);
	tracker.boundaryState[2].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("echo-native-2",
			PersistedHistoryBoundaryKind.user, null), true, 0);
	tracker.noteLiveBoundaryCandidate(2, 9,
		`{"type":"item/started","item_type":"user_message","uuid":"echo-native-2"}`,
		null, 0, true);
	assert(resolved == ["ordinary:8", "echo-native:7", "echo-native-2:9"]);

	// A protected queue-derived persisted identity cannot fall back to FIFO.
	setTestLiveContext(tracker, 3, new ClaudeCodeAgent());
	tracker.noteQueueCanonicalIdentity(3, "echo-empty", "row-echo-empty", 0);
	tracker.boundaryState[3].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("echo-empty",
			PersistedHistoryBoundaryKind.user, null), true, 0);
	tracker.noteLiveBoundaryCandidate(3, 10,
		`{"type":"item/started","item_type":"user_message","uuid":"display-empty"}`,
		null, 0, true);
	assert(resolved.length == 3);

	// Steering is presentation metadata: an ordinary event retains FIFO.
	setTestLiveContext(tracker, 4, new ClaudeCodeAgent());
	tracker.boundaryState[4] = JsonlTracker.BoundaryReconcileState.init;
	tracker.boundaryState[4].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("ordinary-steering",
			PersistedHistoryBoundaryKind.user, null), false, 0);
	tracker.noteLiveBoundaryCandidate(4, 11,
		`{"type":"item/started","item_type":"user_message","is_steering":true}`);
	assert(resolved[$ - 1] == "ordinary-steering:11");

	tracker.noteNonCanonicalLocalUser(1, "different-native", 0);
	assertThrown!AssertError(tracker.noteQueueCanonicalIdentity(1,
		"different-native", "row-different-native", 0));

	// Absorption is exact: it removes an already-live local candidate and its
	// tombstone suppresses a late echo without disturbing ordinary FIFO users.
	setTestLiveContext(tracker, 6, new ClaudeCodeAgent());
	tracker.noteLiveBoundaryCandidate(6, 12,
		`{"type":"item/started","item_type":"user_message","uuid":"absorbed-live"}`,
		null, 0, true);
	tracker.noteNonCanonicalLocalUser(6, "absorbed-live", 0);
	assert(tracker.boundaryState[6].liveByKind[PersistedHistoryBoundaryKind.user].length == 0);
	tracker.noteNonCanonicalLocalUser(6, "absorbed-before-echo", 0);
	tracker.noteLiveBoundaryCandidate(6, 13,
		`{"type":"item/started","item_type":"user_message","uuid":"absorbed-before-echo"}`,
		null, 0, true);
	assert(tracker.boundaryState[6].liveByKind[PersistedHistoryBoundaryKind.user].length == 0);
	tracker.boundaryState[6].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("ordinary-peer",
			PersistedHistoryBoundaryKind.user, null), false, 0);
	tracker.noteLiveBoundaryCandidate(6, 14,
		`{"type":"item/started","item_type":"user_message","uuid":"ordinary-peer"}`);
	assert(resolved[$ - 1] == "ordinary-peer:14");
}

unittest
{
	JsonlTracker tracker;
	tracker.historyGeneration = (int) => 0;
	tracker.boundaryState[1] = JsonlTracker.BoundaryReconcileState.init;
	tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.LiveBoundaryCandidate(4, PersistedHistoryBoundaryKind.user, "user", 0);
	tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
		JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("user",
			PersistedHistoryBoundaryKind.user, null), false, 0);
	tracker.jsonlReadPos[1] = 42;
	tracker.jsonlLineCount[1] = 3;

	tracker.stopJsonlWatch(1);

	assert(1 !in tracker.boundaryState);
	assert(1 !in tracker.jsonlReadPos);
	assert(1 !in tracker.jsonlLineCount);

	// Invalidation advances the watch generation, so a callback captured by the
	// old watch cannot process the replacement lineage.
	tracker.lineageGeneration[2] = 4;
	auto staleGeneration = tracker.lineageGeneration[2];
	tracker.invalidateLineage(2);
	assert(tracker.lineageGeneration[2] != staleGeneration);
}

unittest
{
	auto firstNotification = `{"type":"user.message","id":"u"}`;
	assert(completeJsonlPrefix(firstNotification).length == 0);
	int incompleteLines;
	foreach (_; firstNotification.jsonlRows)
		incompleteLines++;
	assert(incompleteLines == 1);

	auto completedNotification = firstNotification ~ "\n";
	auto completeBytes = completeJsonlPrefix(completedNotification).length;
	assert(completeBytes == completedNotification.length);
	auto completeContent = completedNotification[0 .. completeBytes];
	int completeLines;
	foreach (_; completeContent.jsonlRows)
		completeLines++;
	assert(completeLines == 1);
}

unittest
{
	import std.conv : to;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.file : remove, write;

	// Attach can see only part of a row whose stdout candidate already exists.
	// Once the mirror delivers the complete row, resolve its boundary once.
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-split-tail.jsonl");
	enum preamble = `{"type":"system","uuid":"init-row","subtype":"init"}`;
	auto line = `{"type":"user","uuid":"df9fe96a-5ba5-4188-8ad9-ef654a518202","message":{"role":"user","content":"saved"}}`;
	write(path, preamble ~ "\n" ~ line[0 .. 20]);

	scope(exit) remove(path);
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	string[] resolved;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		resolved ~= boundary.anchor ~ ":" ~ to!string(seq);
	};
	string[] lines;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { lines ~= row; };
	tracker.noteLiveBoundaryCandidate(1, 12,
		`{"type":"item/started","item_type":"user_message","uuid":"df9fe96a-5ba5-4188-8ad9-ef654a518202"}`);

	startTestClaudeFeed(tracker, 1, path);
	assert(resolved.length == 0);
	assert(lines == [preamble]);
	tracker.ingestMirrorRows(1, [preamble, line]);
	tracker.ingestMirrorRows(1, [line]);
	assert(lines == [preamble, line]);
	assert(resolved.length == 1);
	assert(resolved[0] == "df9fe96a-5ba5-4188-8ad9-ef654a518202:12");
}

unittest
{
	import std.conv : to;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	// When both queues already contain consecutive compatible boundaries, one
	// reconciliation pass preserves their full FIFO order.
	auto tasks = [1: TaskData(1, "", "")];
	JsonlTracker tracker;
	tracker.getTask = (int tid) => &tasks[tid];
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.historyGeneration = (int) => 0;
	string[] resolved;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		resolved ~= boundary.anchor ~ ":" ~ to!string(seq);
	};
	tracker.boundaryState[1] = JsonlTracker.BoundaryReconcileState.init;
	foreach (i; 0 .. 2)
	{
		tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.user] ~=
			JsonlTracker.LiveBoundaryCandidate(10 + i, PersistedHistoryBoundaryKind.user, "", 0);
		tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
			JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("line:" ~ to!string(i + 1),
				PersistedHistoryBoundaryKind.user, null), false, 0);
	}

	tracker.drainLiveBoundaries(1, PersistedHistoryBoundaryKind.user);
	assert(resolved == ["line:1:10", "line:2:11"]);
	assert(tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.user].length == 0);
	assert(tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.user].length == 0);
}

unittest
{
	import cydo.agent.drivers.codex : computeRollbackSkipLines;
	auto jsonl =
		`{"type":"event_msg","payload":{"type":"task_started"}}` ~ "\n" ~
		`{"type":"response_item","payload":{"type":"message","role":"user","content":[]}}` ~ "\n" ~
		`{"type":"response_item","payload":{"type":"message","role":"assistant","content":[]}}` ~ "\n" ~
		`{"type":"response_item","payload":{"type":"message","role":"user","content":[]}}` ~ "\n" ~
		`{"type":"response_item","payload":{"type":"message","role":"assistant","content":[]}}` ~ "\n" ~
		`{"type":"event_msg","payload":{"type":"thread_rolled_back","num_turns":1}}`;
	auto skipped = computeRollbackSkipLines(jsonl);
	assert(4 in skipped && 5 in skipped);
}

unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum assistant1 = `{"type":"assistant","uuid":"a1","apiBlockIndex":0,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`;
	enum assistant2 = `{"type":"assistant","uuid":"a2","apiBlockIndex":1,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`;
	enum toolResult = `{"type":"user","uuid":"tool-result","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_fixture_01","content":"ok"}]}}`;
	foreach (liveFirst; [true, false])
	{
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		startTestClaudeFeed(tracker, 1);
		string[] resolved;
		tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
			assert(seq == 1);
			resolved ~= boundary.anchor;
		};
		if (liveFirst) tracker.noteLiveBoundaryCandidate(1, 1, `{"type":"turn/stop","uuid":"X","api_block_count":2}`);
		tracker.ingestMirrorRows(1, [assistant1, toolResult, assistant2]);
		if (!liveFirst) assert(resolved.length == 0);
		if (!liveFirst) tracker.noteLiveBoundaryCandidate(1, 1, `{"type":"turn/stop","uuid":"X","api_block_count":2}`);
		tracker.ingestMirrorRows(1, [assistant1, assistant2]);
		assert(resolved == ["X"]);
		assert(tracker.boundaryState[1].liveByKind[PersistedHistoryBoundaryKind.agent_turn].length == 0);
		assert(tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.agent_turn].length == 0);
	}
}

@("Claude exit reconciliation applies the replay verdict across a rewind marker")
unittest
{
	import std.array : join;
	import std.file : remove, write;
	import cydo.domain.storage.persistence : LoadedHistory;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum initial = `{"type":"user","uuid":"root","message":{"content":"first"}}` ~ "\n"
		~ `{"type":"assistant","uuid":"retained","parentUuid":"root","message":{"id":"M","content":[{"type":"text","text":"retained"}]}}` ~ "\n";
	enum abandoned = `{"type":"user","uuid":"dead","parentUuid":"retained","message":{"content":"abandoned"}}`;
	enum repeated = `{"type":"assistant","uuid":"sibling","parentUuid":"dead","message":{"id":"M","content":[{"type":"text","text":"abandoned"}]}}`;
	enum marker = `{"type":"last-prompt","leafUuid":"retained","rewound":true,"cutUuid":"dead"}`;
	enum active = `{"type":"user","uuid":"active","parentUuid":"retained","message":{"content":"replacement"}}`;
	enum cost = `{"type":"cost-state"}`;
	auto suffix = [abandoned, cost, repeated, marker, active, cost];

	scope(exit) remove(path);
	write(path, initial);
	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.atBytes(initial.length));
	task.history.load((ulong) => LoadedHistory.init);
	auto agent = new ClaudeCodeAgent;
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, agent, true);
	tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
		HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
	startTestClaudeFeed(tracker, 1, path);
	string[] admitted, published;
	tracker.onHistoryError = (int t, string body) { assert(false, body); };
	tracker.admitClaudeQueueRow = (int t, string row, int line, bool identityOnly, string uuid) {
		if (!identityOnly)
			admitted ~= row;
		return true;
	};
	tracker.onClaudeTranscriptRow = (int t, string row, TranslatedEvent[]) { published ~= row; };
	write(path, initial ~ suffix.join("\n") ~ "\n");
	tracker.finalReconcileJsonlIfPresent(1);
	assert(admitted == [active] && published == [active]);
}

@("An unsolicited Claude rewind marker rejects the history")
unittest
{
	import ae.net.asockets : socketManager;
	import cydo.foundation.json : JSONPartial, jsonParse, toJson;
	import std.algorithm : canFind;
	import std.array : join;
	import std.file : remove, write;
	import cydo.agent.drivers.claude : ClaudeCodeSession;
	import cydo.protocol : TaskDiagnosticEvent;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "session.jsonl");
	enum root = `{"type":"user","uuid":"root","message":{"content":"first"}}` ~ "\n";
	enum abandoned = `{"type":"user","uuid":"dead","parentUuid":"root","message":{"content":"abandoned"}}`;
	enum marker = `{"type":"last-prompt","leafUuid":"root","rewound":true,"cutUuid":"dead","lastPrompt":"<PROBE>"}`;
	enum active = `{"type":"user","uuid":"active","parentUuid":"root","message":{"content":"replacement"}}`;
	auto suffix = [abandoned, marker, active];
	write(path, root);

	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.atBytes(root.length));
	auto agent = new ClaudeCodeAgent;
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, agent, true);
	startTestClaudeFeed(tracker, 1, path);
	string[] admitted, published, historyErrors;
	tracker.onHistoryError = (int tid, string body) {
		assert(tid == 1);
		historyErrors ~= body;
	};
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { published ~= row; };
	tracker.admitClaudeQueueRow = (int, string row, int, bool identityOnly, string) {
		if (!identityOnly)
			admitted ~= row;
		return true;
	};

	// The marker must reject even when there is no transcript to read.
	remove(path);
	auto frame = `{"type":"transcript_mirror","filePath":` ~ toJson(path)
		~ `,"entries":[` ~ suffix.join(",") ~ "]}";
	enum init = `{"type":"system","subtype":"init","session_id":"session","claude_code_version":"fixture"}`;
	auto laterFrame = `{"type":"transcript_mirror","filePath":` ~ toJson(path)
		~ `,"entries":[{"type":"cost-state"}]}`;
	auto session = new ClaudeCodeSession("true", "session", wrapperPrefix:
		["sh", "-c", `printf '%s\n' "$1" "$2" "$3"`, "claude-mirror-test", init, frame, laterFrame]);
	size_t deliveredFrames;
	session.onTranscriptRows = (const(string)[] rows) {
		++deliveredFrames;
		tracker.ingestMirrorRows(1, rows);
	};
	@JSONPartial static struct EventType { string type; }
	string[] stdoutErrors;
	session.onOutput = (TranslatedEvent event) {
		if (jsonParse!EventType(event.translated).type != "cydo/task_diagnostic")
			return;
		auto diagnostic = jsonParse!TaskDiagnosticEvent(event.translated);
		if (diagnostic.body.canFind("Failed to process agent stdout"))
			stdoutErrors ~= diagnostic.body;
	};
	socketManager.loop();

	assert(stdoutErrors.length == 0, stdoutErrors.join("\n"));
	assert(deliveredFrames == 2);
	assert(historyErrors == ["Claude rewound the conversation without a CyDo rewind request"]);
	assert(admitted.length == 0 && published.length == 0);
}

@("Claude rewind prefix waits for the mirror before delivering later queue rows")
unittest
{
	import std.file : write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum prefix = `{"type":"user","uuid":"root","message":{"content":"first"}}` ~ "\n"
		~ `{"type":"user","uuid":"dead","parentUuid":"root","message":{"content":"abandoned"}}` ~ "\n"
		~ `{"type":"last-prompt","leafUuid":"root","rewound":true,"cutUuid":"dead"}` ~ "\n";
	enum queued = `{"type":"queue-operation","operation":"enqueue","content":"after rewind"}`;
	write(path, prefix ~ queued ~ "\n");

	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.atBytes(prefix.length));
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent, true);
	tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(
		LiveHistoryWatchTarget(tracker.liveContexts[1], path));
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	bool[] queueAdmissions;
	string[] publishedQueueRows;
	tracker.admitClaudeQueueRow = (int, string row, int, bool identityOnly, string) {
		if (row == queued)
			queueAdmissions ~= identityOnly;
		return true;
	};
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) {
		if (row == queued)
			publishedQueueRows ~= row;
	};

	tracker.attachClaudeRewindPrefix(1, prefix);
	assert(queueAdmissions.length == 0 && publishedQueueRows.length == 0);
	tracker.ingestMirrorRows(1, [queued]);
	assert(queueAdmissions == [false]);
	assert(publishedQueueRows == [queued]);
}

@("Claude rewind prefix reserves only active steering removals")
unittest
{
	import std.array : join;
	import std.file : write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum activeRemove = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"retained steering","commandUuid":"00000000-0000-4000-8000-000000000001"}`;
	enum rewoundRemove = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"abandoned steering","commandUuid":"00000000-0000-4000-8000-000000000002"}`;
	auto prefix = [
		`{"type":"user","uuid":"root","message":{"content":"first"}}`,
		`{"type":"queue-operation","operation":"enqueue","content":"retained steering"}`,
		activeRemove,
		`{"type":"assistant","uuid":"retained","parentUuid":"root","message":{"id":"m","content":[{"type":"text","text":"retained"}]}}`,
		`{"type":"user","uuid":"dead","parentUuid":"retained","message":{"content":"abandoned"}}`,
		`{"type":"queue-operation","operation":"enqueue","content":"abandoned steering"}`,
		rewoundRemove,
		`{"type":"last-prompt","leafUuid":"retained","rewound":true,"cutUuid":"dead"}`,
	].join("\n") ~ "\n";
	write(path, prefix);

	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.atBytes(prefix.length));
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent, true);
	tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(
		LiveHistoryWatchTarget(tracker.liveContexts[1], path));
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	string[] admittedRemovals;
	tracker.admitClaudeQueueRow = (int, string row, int, bool identityOnly, string) {
		if (row == activeRemove || row == rewoundRemove)
		{
			assert(identityOnly);
			admittedRemovals ~= row;
		}
		return true;
	};

	tracker.attachClaudeRewindPrefix(1, prefix);
	assert(admittedRemovals == [activeRemove]);
}

@("Claude rewind replaces an unpublished assistant boundary with its active span")
unittest
{
	import std.array : join;
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum root = `{"type":"user","uuid":"root","message":{"content":"first"}}`;
	enum dead = `{"type":"user","uuid":"dead","parentUuid":"root","message":{"content":"abandoned"}}`;
	enum stale = `{"type":"assistant","uuid":"stale","parentUuid":"dead","apiBlockIndex":2,"message":{"id":"M","content":[{"type":"text","text":"old"}]}}`;
	enum marker = `{"type":"last-prompt","leafUuid":"root","rewound":true,"cutUuid":"dead"}`;
	enum replacement = `{"type":"user","uuid":"replacement","parentUuid":"root","message":{"content":"new prompt"}}`;
	enum active = `{"type":"assistant","uuid":"active","parentUuid":"replacement","apiBlockIndex":0,"message":{"id":"M","content":[{"type":"text","text":"new"}]}}`;
	auto prefix = [root, dead, stale];
	auto suffix = [marker, replacement, active];

	scope(exit) remove(path);
	foreach (nativeRewind; [true, false])
	{
		write(path, "");
		auto task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		auto agent = new ClaudeCodeAgent;
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, agent);
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
		tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(
			LiveHistoryWatchTarget(tracker.liveContexts[1], path));
		tracker.startClaudeFeed(1, ClaudeLaunchBaseline.read(path));
		string[] published;
		tracker.onHistoryError = (int t, string body) { assert(false, body); };
		tracker.onBoundaryResolved = (int t, size_t seq, HistoryBoundary boundary, ulong generation) {

			published ~= boundary.anchor;
		};

		write(path, prefix.join("\n") ~ "\n");
		tracker.ingestMirrorRows(1, prefix);
		assert(published.length == 0);
		write(path, (prefix ~ suffix).join("\n") ~ "\n");
		if (nativeRewind)
		{
			auto rewindPrefix = (prefix ~ [marker]).join("\n") ~ "\n";
			task.history.reset(Watermark.atBytes(rewindPrefix.length));
			tracker.invalidateLineage(1);
			tracker.attachClaudeRewindPrefix(1, rewindPrefix);
			tracker.ingestMirrorRows(1, suffix[1 .. $]);
		}
		else
			tracker.finalReconcileJsonlIfPresent(1);
		tracker.noteLiveBoundaryCandidate(1, 1, `{"type":"turn/stop","uuid":"M","api_block_count":1}`);
		assert(published == ["M"]);
	}
}

@("Claude stops mirror and disk batches at the first noncontiguous message")
unittest
{
	import std.array : join;
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum first = `{"type":"assistant","uuid":"first","message":{"id":"M","content":[{"type":"text","text":"first"}]}}`;
	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"prompt"}}`;
	enum repeated = `{"type":"assistant","uuid":"repeated","parentUuid":"prompt","message":{"id":"M","content":[{"type":"text","text":"repeated"}]}}`;
	enum later = `{"type":"user","uuid":"later","parentUuid":"repeated","message":{"content":"must not be seen"}}`;
	enum attachment = `{"type":"attachment","uuid":"attachment","parentUuid":"later","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	auto rows = [first, prompt, repeated, later, attachment];

	scope(exit) remove(path);
	foreach (mirror; [true, false])
	{
		write(path, "");
		auto task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		auto agent = new ClaudeCodeAgent;
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, agent);
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
		startTestClaudeFeed(tracker, 1, path);
		string[] admitted, published, diagnostics;
		tracker.onHistoryError = (int t, string body) { diagnostics ~= body; };
		tracker.admitClaudeQueueRow = (int t, string row, int line, bool identityOnly, string uuid) {
			admitted ~= row;
			return true;
		};
		tracker.onClaudeTranscriptRow = (int t, string row, TranslatedEvent[]) { published ~= row; };
		write(path, rows.join("\n") ~ "\n");
		if (mirror)
			tracker.ingestMirrorRows(1, rows);
		else
			tracker.finalReconcileJsonlIfPresent(1);
		assert(admitted == rows[0 .. 2] && published == rows[0 .. 2]);
		assert(diagnostics == [mirror
			? "Claude API message records must be contiguous among boundaries [field message.id]"
			: "Claude API message records must be contiguous among boundaries [line 3, field message.id]"]);
	}
}

version (unittest)
private string[] trackLegacyClaudeQueueRows(bool interrupted, bool removeBeforeTool = false)
{
	import std.array : join;
	import std.file : write;

	enum first = `{"type":"assistant","uuid":"head","message":{"id":"X","content":[{"type":"text","text":"first"}]}}`;
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","content":"queued"}`;
	enum prompt = `{"type":"user","uuid":"prompt","parentUuid":"head","message":{"content":"new prompt"}}`;
	enum repeated = `{"type":"assistant","uuid":"tail","parentUuid":"prompt","message":{"id":"X","content":[{"type":"text","text":"repeated"}]}}`;
	enum tool = `{"type":"assistant","uuid":"tool","parentUuid":"head","message":{"id":"X","content":[{"type":"tool_use","id":"tool-1","name":"Bash","input":{}}]}}`;
	enum remove = `{"type":"queue-operation","operation":"remove"}`;
	enum result = `{"type":"user","uuid":"result","parentUuid":"tool","message":{"content":[{"type":"tool_result","tool_use_id":"tool-1","content":"ok"}]}}`;
	auto rows = interrupted ? [first, enqueue, prompt, repeated]
		: removeBeforeTool ? [first, enqueue, remove, tool, result]
		: [first, enqueue, tool, remove, result];
	auto content = rows.join("\n") ~ "\n";
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");

	enum Delivery { attach, mirror, disk }
	string[] diagnostics;
	foreach (delivery; [Delivery.attach, Delivery.mirror, Delivery.disk])
	{
		auto attaching = delivery == Delivery.attach;
		write(path, attaching ? content : "");
		auto task = TaskData(1, "", "");
		task.history.reset(attaching ? Watermark.atBytes(content.length) : Watermark.none());
		auto agent = new ClaudeCodeAgent;
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, agent);
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
		tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
		startTestClaudeFeed(tracker, 1, path);
		if (attaching)
			continue;

		write(path, content);
		if (delivery == Delivery.mirror)
			tracker.ingestMirrorRows(1, rows);
		else
			tracker.finalReconcileJsonlIfPresent(1);
	}
	return diagnostics;
}

@("Claude tracker attaches a legacy transcript with a queue row inside a message")
unittest
{
	import std.array : join;

	foreach (removeBeforeTool; [false, true])
	{
		auto diagnostics = trackLegacyClaudeQueueRows(false, removeBeforeTool);
		assert(diagnostics.length == 0, diagnostics.join("\n"));
	}
}

@("Claude tracker rejects a legacy message that reappears after a queue row and a prompt")
unittest
{
	enum detail = "Claude API message records must be contiguous among boundaries";
	assert(trackLegacyClaudeQueueRows(true) == [
		detail ~ " [line 4, field message.id]",
		detail ~ " [field message.id]",
		detail ~ " [line 4, field message.id]",
	]);
}

@("Claude live ingest rejects undecodable classification fields")
unittest
{
	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent);
	string[] diagnostics;
	tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
	startTestClaudeFeed(tracker, 1);
	tracker.ingestMirrorRows(1, [
		`{"type":"assistant","uuid":"block","apiBlockIndex":0,"joinedApiReply":"t","message":{"id":"reply","content":[{"type":"text","text":"reply"}]}}`]);
	assert(diagnostics == ["Claude history row has an undecodable classification field [field joinedApiReply]"]);
}

@("Claude tracker freezes the rejected task history generation")
unittest
{
	enum first = `{"type":"assistant","uuid":"a1","apiBlockIndex":0,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`;
	enum second = `{"type":"assistant","uuid":"a2","apiBlockIndex":1,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`;
	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"hello"}}`;
	enum next = `{"type":"assistant","uuid":"next","apiBlockIndex":0,"message":{"id":"Y","content":[{"type":"text","text":"next reply"}]}}`;
	enum stop = `{"type":"turn/stop","uuid":"Y","api_block_count":1}`;

	auto tasks = [1: TaskData(1, "", ""), 2: TaskData(2, "", "")];
	JsonlTracker tracker;
	tracker.getTask = (int tid) => &tasks[tid];
	tracker.historyGeneration = (int tid) => tasks[tid].history.generation;
	foreach (tid; [1, 2])
	{
		tasks[tid].history.reset(Watermark.none());
		setTestLiveContext(tracker, tid, new ClaudeCodeAgent);
		startTestClaudeFeed(tracker, tid);
	}
	int[] diagnosedTasks, publishedTasks, admittedTasks, contextTasks;
	tracker.admitClaudeQueueRow = (int tid, string row, int line, bool identityOnly, string promptUuid) {
		admittedTasks ~= tid;
		return true;
	};
	tracker.onClaudeTranscriptRow = (int tid, string, TranslatedEvent[]) { contextTasks ~= tid; };
	string[] diagnostics;
	tracker.onHistoryError = (int tid, string body) {
		diagnosedTasks ~= tid;
		diagnostics ~= body;
	};
	tracker.onBoundaryResolved = (int tid, size_t, HistoryBoundary boundary, ulong) {
		assert(boundary.anchor == "Y");
		publishedTasks ~= tid;
	};

	tracker.ingestMirrorRows(1, [first, prompt, second]);
	assert(diagnosedTasks == [1]);
	assert(diagnostics == ["Claude API message records must be contiguous among boundaries [field message.id]"]);

	admittedTasks = null;
	contextTasks = null;
	tracker.noteLiveBoundaryCandidate(1, 1, stop);
	tracker.ingestMirrorRows(1, [next]);
	assert(publishedTasks.length == 0 && admittedTasks.length == 0 && contextTasks.length == 0);
	assert(diagnosedTasks == [1]);

	tracker.noteLiveBoundaryCandidate(2, 1, stop);
	tracker.ingestMirrorRows(2, [next]);
	assert(publishedTasks == [2]);

	tracker.stopJsonlWatch(1);
	tasks[1].history.reset(Watermark.none());
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, 1);
	tracker.noteLiveBoundaryCandidate(1, 1, stop);
	tracker.ingestMirrorRows(1, [next]);
	assert(publishedTasks == [2, 1] && admittedTasks == [2, 1] && contextTasks == [2, 1]);
	assert(diagnosedTasks == [1]);
}

unittest
{
	import cydo.agent.drivers.codex : CodexAgent;

	JsonlTracker tracker;
	setTestLiveContext(tracker, 1, new CodexAgent());
	tracker.historyGeneration = (int) => 0;
	tracker.noteLiveBoundaryCandidate(1, 1,
		`{"type":"item/started","item_type":"user_message","item_id":"codex-id"}`);
	tracker.noteLiveBoundaryCandidate(1, 2, `{"type":"turn/stop"}`);
	auto state = 1 in tracker.boundaryState;
	foreach (kind; [PersistedHistoryBoundaryKind.user, PersistedHistoryBoundaryKind.agent_turn])
		assert(state is null || kind !in state.liveByKind || state.liveByKind[kind].length == 0,
			"Codex supplies its own anchors and must leave no live JSONL boundary candidates");
}

@("Copilot supplies its own boundaries without JSONL candidates")
unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent;

	JsonlTracker tracker;
	setTestLiveContext(tracker, 1, new CopilotAgent());
	tracker.historyGeneration = (int) => 0;
	tracker.noteLiveBoundaryCandidate(1, 1,
		`{"type":"item/started","item_type":"user_message","uuid":"copilot-prompt"}`);
	tracker.noteLiveBoundaryCandidate(1, 2, `{"type":"turn/stop","uuid":"copilot-reply"}`);
	assert(1 !in tracker.boundaryState);
}

@("Claude live reconciliation absorbs history rows belonging to one root message")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent, claudeHistoryAgreementFixture;

	foreach (toolInputType; ["ordinary", "user", "queue-operation"])
	{
		auto rows = claudeHistoryAgreementFixture(toolInputType);

		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		startTestClaudeFeed(tracker, 1);
		string[] resolved;
		tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
			resolved ~= boundary.anchor;
		};
		tracker.noteLiveBoundaryCandidate(1, 1, `{"type":"turn/stop","uuid":"X","api_block_count":2}`);
		tracker.ingestMirrorRows(1, rows[0 .. 9]);
		assert(resolved.length == 0, "first member must not publish the boundary");
		tracker.ingestMirrorRows(1, rows[9 .. $]);
		assert(resolved == ["X"]);
		assert(tracker.boundaryState[1].persistedByKind[PersistedHistoryBoundaryKind.agent_turn].length == 0);
		assert(PersistedHistoryBoundaryKind.user !in tracker.boundaryState[1].persistedByKind);

		tracker.invalidateLineage(1);
		tracker.ingestMirrorRows(1, [rows[3], rows[10]]);
		assert(resolved == ["X"]);
		assert(1 !in tracker.boundaryState, "already-delivered rows must not reach boundary reconciliation");

		// A fresh history generation admits the same records again. The
		// terminal row must close X across chunks so its reappearance fails.
		string[] diagnostics;
		tracker.onHistoryError = (int tid, string body) {
			assert(tid == 1);
			diagnostics ~= body;
		};
		tracker.stopJsonlWatch(1);
		task.history.reset(Watermark.none());
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		startTestClaudeFeed(tracker, 1);
		tracker.ingestMirrorRows(1, [rows[3], rows[13]]);
		tracker.ingestMirrorRows(1, [rows[10]]);
		assert(diagnostics == ["Claude API message records must be contiguous among boundaries [field message.id]"]);
	}
}

@("Claude boundaries wait for the final complete persisted block")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum member0 = `{"type":"assistant","uuid":"block-0","apiBlockIndex":0,"message":{"id":"X","content":[{"type":"tool_use"}]}}`;
	enum member1 = `{"type":"assistant","uuid":"block-1","apiBlockIndex":1,"message":{"id":"X","content":[{"type":"text","text":""}]}}`;
	enum toolResult = `{"type":"user","uuid":"tool-result","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_fixture_01","content":"ok"}]}}`;
	enum stop = `{"type":"turn/stop","uuid":"X","api_block_count":2}`;
	string[] earlyPublication;
	foreach (scenario; ["split frames", "mirror first", "closed short"])
	{
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		startTestClaudeFeed(tracker, 1);
		size_t[] resolved;
		tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
			assert(boundary.anchor == "X");
			resolved ~= seq;
		};

		auto rows = [member0, toolResult];
		if (scenario == "closed short")
			rows ~= `{"type":"system","subtype":"compact_boundary"}`;
		if (scenario == "mirror first")
			rows ~= member1;
		if (scenario != "mirror first")
			tracker.noteLiveBoundaryCandidate(1, 7, stop);
		tracker.ingestMirrorRows(1, rows);
		if (resolved.length > 0)
			earlyPublication ~= scenario;
		if (scenario == "closed short")
			continue;
		if (scenario == "mirror first")
			tracker.noteLiveBoundaryCandidate(1, 7, stop);
		else
			tracker.ingestMirrorRows(1, [member1]);
		assert(resolved == [7]);
	}
	import std.array : join;
	assert(earlyPublication.length == 0,
		"Claude published prematurely for " ~ earlyPublication.join(", "));
}

@("An empty Claude block resolves and a message without rows does not block its successor")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.format : format;

	foreach (absentCount; [0, 1])
	{
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		string[] resolved;
		tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
			resolved ~= boundary.anchor;
		};
		startTestClaudeFeed(tracker, 1);
		tracker.noteLiveBoundaryCandidate(1, 1,
			format!`{"type":"turn/stop","uuid":"X","api_block_count":%d}`(absentCount));
		if (absentCount == 0)
		{
			enum kind = PersistedHistoryBoundaryKind.agent_turn;
			auto state = 1 in tracker.boundaryState;
			assert(state is null || kind !in state.liveByKind || state.liveByKind[kind].length == 0,
				"a zero-block Claude stop must register no live candidate");
		}
		assert(resolved.length == 0);
		tracker.noteLiveBoundaryCandidate(1, 2, `{"type":"turn/stop","uuid":"Y","api_block_count":1}`);
		tracker.ingestMirrorRows(1, [`{"type":"assistant","uuid":"block-0","apiBlockIndex":0,"message":{"id":"Y","content":[{"type":"text","text":""}]}}`]);
		assert(resolved == ["Y"]);
	}
}

@("Claude boundary reconciliation rejects inconsistent persisted indexes")
unittest
{
	import std.algorithm : endsWith;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum member0 = `{"type":"assistant","uuid":"block-0","apiBlockIndex":0,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`;
	enum member1 = `{"type":"assistant","uuid":"block-1","apiBlockIndex":1,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`;
	enum member2 = `{"type":"assistant","uuid":"block-2","apiBlockIndex":2,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`;
	enum repeatedIndex = `{"type":"assistant","uuid":"repeated-index","apiBlockIndex":0,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`;
	enum stop1 = `{"type":"turn/stop","uuid":"X","api_block_count":1}`;
	enum stop2 = `{"type":"turn/stop","uuid":"X","api_block_count":2}`;
	foreach (testCase; [
		[stop2, "", member2, "apiBlockIndex"],
		[stop2, member0, repeatedIndex, "apiBlockIndex"],
		[stop1, member0, member1, "message.id"],
		[stop2, "", `{"type":"assistant","uuid":"unindexed","message":{"id":"X"}}`, "apiBlockIndex"],
	])
	{
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		string[] diagnostics;
		tracker.onHistoryError = (int tid, string body) {
			assert(tid == 1);
			diagnostics ~= body;
		};
		tracker.noteLiveBoundaryCandidate(1, 1, testCase[0]);
		startTestClaudeFeed(tracker, 1);
		if (testCase[1].length)
			tracker.ingestMirrorRows(1, [testCase[1]]);
		assert(diagnostics.length == 0);
		tracker.ingestMirrorRows(1, [testCase[2]]);
		assert(diagnostics.length == 1);
		assert(diagnostics[0].endsWith("[field " ~ testCase[3] ~ "]"), diagnostics[0]);
	}
}

@("Claude joined text replies stay unpublished without blocking the next message")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	// Pinned CLI with CLAUDE_CODE_WEBSEARCH_CITATIONS=1, simplified to
	// the fields relevant to reconciliation. The second probe mixes in a tool.
	enum joined = `{"type":"assistant","uuid":"404c6bdd-8831-451b-9278-28d2e9239942","message":{"id":"msg_mock_00001","content":[{"type":"text","text":"steering-probe-first-blocksteering-probe-second-block","citations":null}]},"joinedApiReply":true}`;
	enum tool = `{"type":"assistant","uuid":"block-2","apiBlockIndex":2,"message":{"id":"msg_mock_00001","content":[{"type":"tool_use","name":"Bash"}]}}`;
	enum next = `{"type":"assistant","uuid":"329e3779-df0b-45d0-80b4-c267c0089ad8","apiBlockIndex":0,"message":{"id":"msg_mock_00002","content":[{"type":"text","text":"steering-probe-second"}]}}`;
	string[] retained;
	foreach (mixed; [false, true])
	{
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		int[] appends;
		tracker.onUndoHistoryAppended = (int tid) { appends ~= tid; };
		string[] resolved;
		tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
			resolved ~= boundary.anchor;
		};
		startTestClaudeFeed(tracker, 1);
		tracker.noteLiveBoundaryCandidate(1, 1, mixed
			? `{"type":"turn/stop","uuid":"msg_mock_00001","api_block_count":3}`
			: `{"type":"turn/stop","uuid":"msg_mock_00001","api_block_count":2}`);
		tracker.ingestMirrorRows(1, [joined]);
		assert(appends == [1] && resolved.length == 0);
		if (mixed)
			tracker.ingestMirrorRows(1, [tool]);
		assert(resolved.length == 0);
		tracker.noteLiveBoundaryCandidate(1, 2,
			`{"type":"turn/stop","uuid":"msg_mock_00002","api_block_count":1}`);
		tracker.ingestMirrorRows(1, [next]);
		assert(resolved == ["msg_mock_00002"]);
		enum kind = PersistedHistoryBoundaryKind.agent_turn;
		auto state = &tracker.boundaryState[1];
		auto live = kind in state.liveByKind;
		auto persisted = kind in state.persistedByKind;
		if ((live !is null && (*live).length != 0) || (persisted !is null && (*persisted).length != 0))
			retained ~= mixed ? "joined reply with tool retained candidates" : "joined reply retained candidates";
	}
	import std.array : join;
	assert(retained.length == 0, retained.join("\n"));
}

@("Claude tracker rejects a message that reappears after a parent-linked queue operation")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent, claudeParentLinkedQueueFixture;

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	startTestClaudeFeed(tracker, 1);
	tracker.ingestMirrorRows(1, [
		`{"type":"assistant","uuid":"head","apiBlockIndex":0,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`,
		claudeParentLinkedQueueFixture("queue-operation")]);
	string[] diagnostics;
	tracker.onHistoryError = (int tid, string body) {
		assert(tid == 1);
		diagnostics ~= body;
	};
	tracker.ingestMirrorRows(1, [
		`{"type":"assistant","uuid":"tail","apiBlockIndex":1,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`]);
	assert(diagnostics == ["Claude API message records must be contiguous among boundaries [field message.id]"]);
}

@("Claude tracker reconciles the full span of a packed assistant row")
unittest
{
	import std.format : format;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum packedRow = `{"parentUuid":"c7a629c2-7ec3-4cf2-830d-10aee543cefa","isSidechain":false,"message":{"id":"msg_mock_00011","type":"message","role":"assistant","model":"claude-opus-5-5","content":[{"type":"thinking","thinking":"Completed thinking before disconnect.","signature":"CAQSEgoQCBMYAjgBQgh0aGlua2luZxgB"},{"type":"text","text":"fallback-thinking-answer"}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":10,"output_tokens_details":{"thinking_tokens":0},"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier":"standard","cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0},"inference_geo":"","iterations":[],"speed":"standard","fallback_credit":null}},"apiBlockIndex":0,"requestRef":"cafcfec9-c578-4e15-9e1c-0cad87906d8c","requestedModel":"claude-opus-5-5","promptCacheRequested":"5m","type":"assistant","uuid":"5f38d797-c80a-42a8-be1d-7f6a0c370392","timestamp":"2026-11-25T14:37:03.708Z","effort":"medium","perTurnEffort":"medium","madeBy":"model","userType":"external","entrypoint":"sdk-cli","cwd":"/tmp/cydo-test-workspace","sessionId":"36d95b4d-959c-445a-a663-d47b2a8c9130","version":"2.1.330","gitBranch":"master"}`;
	enum overlappingRow = `{"type":"assistant","uuid":"overlapping-row","apiBlockIndex":1,"message":{"id":"msg_mock_00011","content":[{"type":"text","text":"overlap"}]}}`;
	foreach (liveFirst; [true, false])
	{
		foreach (liveCount; [2, 3, 1])
		{
			TaskData task = TaskData(1, "", "");
			task.history.reset(Watermark.none());
			JsonlTracker tracker;
			setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
			tracker.getTask = (int) => &task;
			tracker.historyGeneration = (int) => task.history.generation;
			startTestClaudeFeed(tracker, 1);
			string[] resolved;
			tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
				resolved ~= boundary.anchor;
			};

			auto stop = format!`{"type":"turn/stop","uuid":"msg_mock_00011","api_block_count":%s}`(liveCount);
			void noteStop() { tracker.noteLiveBoundaryCandidate(1, 1, stop); }
			void readRows() { tracker.ingestMirrorRows(1, [packedRow]); }

			if (liveFirst) noteStop();
			else readRows();
			assert(resolved.length == 0, "one arrival alone must not publish a boundary");

			string[] diagnostics;
			tracker.onHistoryError = (int tid, string body) {
				assert(tid == 1);
				diagnostics ~= body;
			};
			if (liveFirst) readRows();
			else noteStop();
			if (liveCount == 1)
				assert(diagnostics == ["Claude persisted block index exceeds the live message [field apiBlockIndex]"]);
			else
				assert(diagnostics.length == 0);

			if (liveCount == 2)
				assert(resolved == ["msg_mock_00011"]);
			else
				assert(resolved.length == 0);

			// Keep the candidate pending so the next row is checked against its span.
			if (liveCount == 3)
			{
				tracker.ingestMirrorRows(1, [overlappingRow]);
				assert(diagnostics == ["Claude persisted block indexes must strictly increase [field apiBlockIndex]"]);
				assert(resolved.length == 0);
			}
		}
	}
}

@("Claude tracker rejects a missing block index in both arrival orders")
unittest
{
	import std.array : join;
	import std.format : format;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum stop = `{"type":"turn/stop","uuid":"X","api_block_count":2}`;
	string[] mismatches;
	foreach (liveFirst; [true, false])
	{
		auto rows = [
			`{"type":"assistant","uuid":"head","message":{"id":"X"}}`,
			`{"type":"assistant","uuid":"tail","apiBlockIndex":1,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`];

		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		string[] resolved;
		tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
			resolved ~= boundary.anchor;
		};

		startTestClaudeFeed(tracker, 1);
		string[] diagnostics;
		tracker.onHistoryError = (int tid, string body) {
			assert(tid == 1);
			diagnostics ~= body;
		};
		if (liveFirst)
		{
			tracker.noteLiveBoundaryCandidate(1, 1, stop);
			tracker.ingestMirrorRows(1, rows);
		}
		else
		{
			tracker.ingestMirrorRows(1, rows);
			tracker.noteLiveBoundaryCandidate(1, 1, stop);
		}
		if (diagnostics != ["Claude assistant record requires apiBlockIndex [field apiBlockIndex]"]
			|| resolved.length != 0)
			mismatches ~= format!"%s first: diagnostics=%s, published=%s"(
				liveFirst ? "stop" : "mirror", diagnostics, resolved);
	}
	assert(mismatches.length == 0, mismatches.join("\n"));
}

@("Claude publication retires older unmatched message candidates")
unittest
{
	import std.array : join;
	import std.format : format;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum kind = PersistedHistoryBoundaryKind.agent_turn;
	enum successor = `{"type":"assistant","uuid":"successor","apiBlockIndex":0,"message":{"id":"Z","content":[{"type":"text","text":"fixture"}]}}`;
	enum successorStop = `{"type":"turn/stop","uuid":"Z","api_block_count":1}`;
	struct Scenario
	{
		string name;
		string[] stops;
		string[] rows;
	}
	auto scenarios = [
		Scenario("refusal", [
			`{"type":"turn/stop","uuid":"R1","api_block_count":1}`,
			`{"type":"turn/stop","uuid":"R2","api_block_count":1}`,
		], []),
		Scenario("interrupted stream", [`{"type":"turn/stop","uuid":"X","api_block_count":2}`],
			[`{"type":"assistant","uuid":"block-0","apiBlockIndex":0,"message":{"id":"X","content":[{"type":"text","text":"fixture"}]}}`]),
		Scenario("synthetic reply", [],
			[`{"type":"assistant","uuid":"synthetic","message":{"id":"535a0cf3-a555-4b47-a2db-e41463b473df","model":"<synthetic>"}}`]),
	];
	string[] mismatches;
	foreach (scenario; scenarios)
		foreach (liveFirst; [true, false])
		{
			TaskData task = TaskData(1, "", "");
			task.history.reset(Watermark.none());
			JsonlTracker tracker;
			setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
			tracker.getTask = (int) => &task;
			tracker.historyGeneration = (int) => task.history.generation;
			string[] resolved;
			tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
				resolved ~= boundary.anchor;
			};

			void sendStops()
			{
				foreach (i, stop; scenario.stops)
					tracker.noteLiveBoundaryCandidate(1, i + 1, stop);
				tracker.noteLiveBoundaryCandidate(1, scenario.stops.length + 1, successorStop);
			}
			startTestClaudeFeed(tracker, 1);
			if (liveFirst) sendStops();
			tracker.ingestMirrorRows(1, scenario.rows ~ successor);
			if (!liveFirst) sendStops();

			auto state = &tracker.boundaryState[1];
			auto live = kind in state.liveByKind;
			auto persisted = kind in state.persistedByKind;
			auto liveCount = live is null ? 0 : (*live).length;
			auto persistedCount = persisted is null ? 0 : (*persisted).length;
			if (resolved != ["Z"] || liveCount != 0 || persistedCount != 0)
				mismatches ~= format!"%s, %s first: published=%s, retained live=%s persisted=%s"(
					scenario.name, liveFirst ? "stop" : "mirror", resolved, liveCount, persistedCount);
		}
	assert(mismatches.length == 0, mismatches.join("\n"));
}

@("Claude transcript payloads never invalidate the lineage")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum row = `{"type":"assistant","uuid":"block-0","apiBlockIndex":0,"message":{"id":"X","content":[{"type":"tool_use","input":{"type":"thread_rolled_back"}}]}}`;

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.onLineageInvalidated = (int) { assert(false, "a quoted rollback event is not a lineage change"); };
	string[] received;
	tracker.onClaudeTranscriptRow = (int, string value, TranslatedEvent[]) { received ~= value; };
	startTestClaudeFeed(tracker, 1);
	tracker.ingestMirrorRows(1, [row]);
	assert(received == [row]);
}

@("Claude resume joins pre-init mirror rows to the launch baseline")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.agent.contract : HistoryAccess;
	import std.array : join;
	import std.file : remove, write;
	import cydo.domain.storage.persistence : LoadedHistory;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-pre-init.jsonl");
	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"hello"}}`;
	enum attachment = `{"type":"attachment","uuid":"attachment"}`;
	enum cost = `{"type":"cost-state","sessionId":"session"}`;
	string[] preInit = [
		`{"type":"mode","mode":"normal","sessionId":"session"}`,
		`{"type":"queue-operation","operation":"enqueue","sessionId":"session","content":"hello"}`,
		`{"type":"queue-operation","operation":"dequeue","sessionId":"session"}`,
		`{"type":"tools-used","sessionId":"session","tools":[]}`,
	];
	enum prior = `{"type":"user","uuid":"prior","message":{"content":"baseline"}}`;
	auto appended = preInit ~ [prompt, attachment, cost];
	foreach (scenario; ["exit", "resume", "deferred"])
	{
		write(path, prior ~ "\n");
		auto baseline = ClaudeLaunchBaseline.read(path);
		File(path, "a").write(appended.join("\n") ~ "\n");
		scope(exit) remove(path);

		TaskData task = TaskData(1, "", "");
		task.history.reset(scenario == "resume" ? Watermark.none()
			: Watermark.atBytes(scenario == "exit" ? baseline.content.length : 0));
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		auto agent = new ClaudeCodeAgent();
		auto context = LiveHistoryContext(agent, NativeHistoryProfile(agent.driver, "/tmp"),
			"session", true);
		tracker.resolveLiveHistoryWatch = (int) =>
			LiveHistoryWatchResolution.target(LiveHistoryWatchTarget(context, path));
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, context.profile, context.sessionId, path));
		string[] received;
		tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { received ~= row; };
		tracker.onBoundaryResolved = (int, size_t, HistoryBoundary, ulong) {
			assert(false, "Resume bookkeeping cannot resolve a live boundary");
		};

		tracker.ingestMirrorRows(1, preInit[0 .. 1]);
		tracker.ingestMirrorRows(1, preInit[1 .. $]);
		assert(1 !in tracker.claudeFeeds && received.length == 0);
		if (scenario == "exit")
		{
			task.history.load((ulong) => LoadedHistory.init);
			tracker.finalReconcileJsonlIfPresent(1);
			assert(received == appended);
			tracker.stopJsonlWatch(1);
			assert(1 !in tracker.claudeFeeds);
			continue;
		}

		tracker.startClaudeFeed(1, baseline);
		string[] expected = scenario == "deferred" ? [prior] : [];
		assert(received == expected);
		tracker.ingestMirrorRows(1, preInit);
		assert(received == expected ~ preInit);
		tracker.ingestMirrorRows(1, [prompt, attachment]);
		tracker.ingestMirrorRows(1, [cost]);
		assert(received == expected ~ appended);
	}
}

@("Claude interrupted resume ignores unmirrored startup bookkeeping")
unittest
{
	import std.array : join;
	import std.file : write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "session.jsonl");
	enum prior = `{"type":"user","uuid":"prior","message":{"role":"user","content":"Use a tool"}}`;
	enum tool = `{"type":"assistant","uuid":"tool","parentUuid":"prior","message":{"id":"m1","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"true"}}]}}`;
	enum latch = `{"type":"atis-latch","atis":"","sessionId":"session"}`;
	enum route = `{"type":"api-request-route","provider":"customEndpoint","sessionId":"session"}`;
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","sessionId":"session","content":"continue"}`;
	enum dequeue = `{"type":"queue-operation","operation":"dequeue","sessionId":"session"}`;
	enum recovery = `{"type":"user","uuid":"recovery","parentUuid":"tool","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"Tool ran without output"}]}}`;
	enum reply = `{"type":"assistant","uuid":"reply","parentUuid":"recovery","isApiErrorMessage":false,"message":{"id":"m2","model":"<synthetic>","content":[{"type":"text","text":"Recovered"}]}}`;
	foreach (mirrorReply; [false, true])
	{
		auto prefix = [prior, tool].join("\n") ~ "\n";
		write(path, prefix);
		auto baseline = ClaudeLaunchBaseline.read(path);
		enum cost = `{"type":"cost-state","sessionId":"session"}`;
		auto mirrored = [enqueue, dequeue, recovery];
		if (mirrorReply)
			mirrored ~= reply;
		auto disk = [latch, route, enqueue, dequeue, recovery, reply, cost];
		File(path, "a").write(disk.join("\n") ~ "\n");

		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		auto agent = new ClaudeCodeAgent;
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, agent, true);
		auto target = LiveHistoryWatchTarget(tracker.liveContexts[1], path);
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, target.context.profile, "session", path));
		string[] errors;
		string[] received;
		tracker.onHistoryError = (int, string error) { errors ~= error; };
		tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { received ~= row; };
		tracker.startClaudeFeed(1, target, baseline);
		assert(received.length == 0);
		tracker.ingestMirrorRows(1, mirrored[0 .. 2]);
		tracker.ingestMirrorRows(1, mirrored[2 .. $]);
		assert(received == mirrored);
		tracker.finalReconcileJsonlIfPresent(1);
		auto expected = mirrorReply ? mirrored : mirrored ~ [reply];
		assert(received == expected && errors.length == 0);
	}
}

@("Claude file-fork first resume preserves the source rows' context and boundaries")
unittest
{
	import std.array : join;
	import std.file : write;
	import std.json : parseJSON;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "fork.jsonl");
	enum prior = `{"type":"user","uuid":"prior","sessionId":"source","message":{"role":"user","content":"Seeded prompt"}}`;
	enum latch = `{"type":"atis-latch","atis":"","sessionId":"fork"}`;
	enum route = `{"type":"api-request-route","provider":"customEndpoint","sessionId":"fork"}`;
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","sessionId":"fork","content":"Follow up"}`;
	enum prompt = `{"type":"user","uuid":"prompt","parentUuid":"prior","sessionId":"fork","message":{"role":"user","content":"Follow up"}}`;
	enum attachment = `{"type":"attachment","uuid":"hook","parentUuid":"prior","sessionId":"fork","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum reply = `{"type":"assistant","uuid":"block","parentUuid":"prompt","sessionId":"fork","apiBlockIndex":0,"message":{"id":"reply","content":[{"type":"text","text":"Done"}]}}`;
	write(path, prior ~ "\n");
	auto baseline = ClaudeLaunchBaseline.read(path);
	auto rows = [prior, latch, route, attachment, enqueue, prompt, reply];
	auto content = rows.join("\n") ~ "\n";
	write(path, content);

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.atBytes(baseline.content.length));
	auto agent = new ClaudeCodeAgent;
	auto target = LiveHistoryWatchTarget(
		LiveHistoryContext(agent, NativeHistoryProfile(agent.driver, scratch.path), "fork", true), path);
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	ClaudeContextKey[] liveContext;
	tracker.onClaudeTranscriptRow = (int, string, TranslatedEvent[] events) {
		foreach (event; events)
			liveContext ~= claudeContextKeys(parseJSON(event.translated));
	};
	string[] liveBoundaries;
	tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
		liveBoundaries ~= boundary.anchor;
	};

	tracker.startClaudeFeed(1, target, baseline);
	tracker.noteLiveBoundaryCandidate(1, 1,
		`{"type":"item/started","item_type":"user_message","uuid":"prompt"}`);
	tracker.ingestMirrorRows(1, rows[3 .. $]);
	tracker.noteLiveBoundaryCandidate(1, 2,
		`{"type":"turn/stop","uuid":"reply","api_block_count":1}`);

	ClaudeContextKey[] replayContext;
	auto replay = agent.createHistoryReplay();
	foreach (i, row; rows)
		foreach (event; replay.translateHistoryLine(row, cast(int) i + 1))
			replayContext ~= claudeContextKeys(parseJSON(event.translated));
	foreach (event; replay.finishHistoryReplay())
		replayContext ~= claudeContextKeys(parseJSON(event.translated));
	string[] replayBoundaries;
	foreach (boundary; agent.extractPersistedHistoryBoundaries(content))
		if (boundary.kind != PersistedHistoryBoundaryKind.provisional_user)
			replayBoundaries ~= boundary.anchor;
	assert(liveContext.length == 1 && liveContext == replayContext);
	assert(replayBoundaries == ["prior", "prompt", "reply"]);
	assert(liveBoundaries == replayBoundaries[1 .. $]);
}

@("Claude attaches one feed per process")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	auto scratch = TestDir("jt");
	auto agent = new ClaudeCodeAgent;
	auto target = LiveHistoryWatchTarget(
		LiveHistoryContext(agent, NativeHistoryProfile(agent.driver, scratch.path), "session"),
		buildPath(scratch.path, "session.jsonl"));
	tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(target);
	auto baseline = ClaudeLaunchBaseline.fresh();
	tracker.startClaudeFeed(1, baseline);
	assertThrown!AssertError(tracker.startClaudeFeed(1, baseline));
}

@("A detached Claude feed stays detached until exit")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.domain.storage.persistence : LoadedHistory;
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-detached.jsonl");
	enum baseline = `{"type":"user","uuid":"baseline","message":{"content":"retained"}}`;
	enum next = `{"type":"user","uuid":"next","message":{"content":"new"}}`;
	write(path, baseline ~ "\n");
	scope(exit) remove(path);

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent(), true);
	auto target = LiveHistoryWatchTarget(tracker.liveContexts[1], path);
	tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(target);
	string[] rows;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { rows ~= row; };

	tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
		HistoryAccess(target.context.agent, target.context.profile, "session", path));
	tracker.startClaudeFeed(1, ClaudeLaunchBaseline.read(path));
	tracker.invalidateLineage(1);
	File(path, "a").write(next ~ "\n");
	task.history.reset(Watermark.atBytes(baseline.length + 1));
	tracker.ingestMirrorRows(1, [next]);
	assert(rows.length == 0);

	tracker.startJsonlWatch(1);
	tracker.ingestMirrorRows(1, [next]);
	assert(rows.length == 0);
	task.history.load((ulong) => LoadedHistory.init);
	tracker.finalReconcileJsonlIfPresent(1);
	tracker.finalReconcileJsonlIfPresent(1);
	assert(rows == [next]);
}

@("Claude live history ignores file growth until the mirror delivers the row")
unittest
{
	import core.time : msecs;
	import ae.net.asockets : socketManager;
	import ae.sys.timing : setTimeout;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-no-claude-watch.jsonl");
	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"hello"}}`;
	write(path, "");
	scope(exit) remove(path);

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	auto target = LiveHistoryWatchTarget(tracker.liveContexts[1], path);
	tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(target);
	string[] rows;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { rows ~= row; };

	tracker.startClaudeFeed(1, ClaudeLaunchBaseline.read(path));
	scope(exit) tracker.stopJsonlWatch(1);
	assert(1 !in tracker.jsonlWatches);
	File(path, "a").write(prompt ~ "\n");
	bool dispatched;
	setTimeout({ dispatched = true; }, 1.msecs);
	socketManager.loop();
	assert(dispatched && rows.length == 0);

	tracker.ingestMirrorRows(1, [prompt]);
	assert(rows == [prompt]);
}

@("Claude mirror UUIDs and live candidates are scoped to the current generation")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum row = `{"type":"assistant","uuid":"block","apiBlockIndex":0,"message":{"id":"reply","content":[{"type":"text","text":"fixture"}]}}`;
	enum stop = `{"type":"turn/stop","uuid":"reply","api_block_count":1}`;
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	size_t[] resolved;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong generation) {
		assert(boundary.anchor == "reply");
		assert(generation == task.history.generation);
		resolved ~= seq;
	};

	startTestClaudeFeed(tracker, 1);
	tracker.ingestMirrorRows(1, [row]);
	tracker.noteLiveBoundaryCandidate(1, 2, stop);
	assert(resolved == [2]);
	tracker.noteLiveBoundaryCandidate(1, 3, stop);

	tracker.stopJsonlWatch(1);
	task.history.reset(Watermark.none());
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, 1);
	tracker.ingestMirrorRows(1, [row]);
	assert(resolved == [2]);
	tracker.noteLiveBoundaryCandidate(1, 5, stop);
	assert(resolved == [2, 5]);
}

@("Copilot served history does not start a JSONL watch")
unittest
{
	import cydo.agent.drivers.copilot : CopilotAgent;

	JsonlTracker tracker;
	setTestLiveContext(tracker, 1, new CopilotAgent());
	auto target = LiveHistoryWatchTarget(tracker.liveContexts[1], "/unused/events.jsonl");
	tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(target);
	tracker.startJsonlWatch(1);
	assert(1 !in tracker.jsonlWatches && 1 !in tracker.jsonlPaths && 1 !in tracker.jsonlRetryTimers);
}

@("Claude catches up across consecutive invalidations and a torn exit row")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.agent.contract : HistoryAccess;
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-verifier-mirror-cross-source.jsonl");
	enum base = `{"type":"user","uuid":"old","message":{"content":"baseline"}}`;
	enum head = `{"type":"assistant","uuid":"head","apiBlockIndex":0,"message":{"id":"reply","content":[{"type":"text","text":"fixture"}]}}`;
	enum tailStart = `{"type":"assistant","uuid":"tail","apiBlockIndex":1,"message":{"id":"reply","content":[{"type":"text","text":"`;
	enum torn = tailStart ~ "\xF0\x9F";
	enum tail = torn ~ "\xA7\xAA" ~ `"}]}}`;
	write(path, base ~ "\n");
	scope(exit) remove(path);

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.atBytes(base.length + 1));
	auto agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, "/tmp");
	auto context = LiveHistoryContext(agent, profile, "session", true);
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.resolveLiveHistoryWatch = (int) =>
		LiveHistoryWatchResolution.target(LiveHistoryWatchTarget(context, path));
	tracker.resolveTaskHistory = (int) =>
		TaskHistoryResolution.access(HistoryAccess(agent, profile, "session", path));
	string[] received;
	size_t[] published;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { received ~= row; };
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong generation) {
		assert(generation == task.history.generation && boundary.anchor == "reply");
		published ~= seq;
	};
	tracker.startClaudeFeed(1, ClaudeLaunchBaseline.read(path));
	tracker.invalidateLineage(1);
	tracker.ingestMirrorRows(1, [base, head, head]);
	tracker.invalidateLineage(1);
	task.history.reset(Watermark.atBytes(base.length + 1));
	write(path, base ~ "\n" ~ head ~ "\n" ~ torn);
	import cydo.domain.storage.persistence : LoadedHistory;
	task.history.load((ulong) => LoadedHistory.init);
	tracker.finalReconcileJsonlIfPresent(1);
	assert(received == [head]);
	tracker.noteLiveBoundaryCandidate(1, 7,
		`{"type":"turn/stop","uuid":"reply","api_block_count":2}`);
	tracker.finalReconcileJsonlIfPresent(1);
	assert(received == [head] && published.length == 0);
	File(path, "a").write("\xA7\xAA" ~ `"}]}}` ~ "\n" ~ tail ~ "\n");
	tracker.finalReconcileJsonlIfPresent(1);
	tracker.finalReconcileJsonlIfPresent(1);
	assert(received == [head, tail] && published == [7]);
	assert(1 !in tracker.jsonlWatches && 1 !in tracker.jsonlRetryTimers);
}

@("Delayed consumption delivers a split reply once")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.array : join;
	import std.file : write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-delayed-consumption.jsonl");
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","content":"prompt"}`;
	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"prompt"}}`;
	enum head = `{"type":"assistant","uuid":"head","apiBlockIndex":0,"message":{"id":"reply","content":[{"type":"text","text":"fixture"}]}}`;
	enum tail = `{"type":"assistant","uuid":"tail","apiBlockIndex":1,"message":{"id":"reply","content":[{"type":"text","text":"fixture"}]}}`;
	enum cost = `{"type":"cost-state","sessionId":"session"}`;

	auto initialRows = [enqueue, prompt, head, tail, cost];
	write(path, initialRows.join("\n") ~ "\n");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	string[] received;
	string[] published;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { received ~= row; };
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		assert(seq == 7);
		published ~= boundary.anchor;
	};
	tracker.startClaudeFeed(1, LiveHistoryWatchTarget(tracker.liveContexts[1], path),
		ClaudeLaunchBaseline.fresh());
	assert(received.length == 0);
	tracker.noteLiveBoundaryCandidate(1, 7,
		`{"type":"turn/stop","uuid":"reply","api_block_count":2}`);
	tracker.ingestMirrorRows(1, initialRows[0 .. 3]);
	assert(received == initialRows[0 .. 3] && published.length == 0);
	tracker.ingestMirrorRows(1, [tail]);
	tracker.ingestMirrorRows(1, [cost]);
	assert(received == initialRows && published == ["reply"]);

	File(path, "a").write(enqueue ~ "\n");
	tracker.ingestMirrorRows(1, [enqueue]);
	assert(received == initialRows ~ [enqueue] && published == ["reply"]);
}

@("Claude attach over an empty or missing transcript delivers the whole first frame")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import std.array : join;
	import std.file : exists, remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "cydo-jsonl-tracker-empty-attach.jsonl");
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","content":"hello"}`;
	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"hello"}}`;
	enum attachment = `{"type":"attachment","uuid":"attachment"}`;
	string[] frame = [enqueue, enqueue, prompt, attachment];

	foreach (filePresent; [false, true])
	{
		assert(!exists(path));
		if (filePresent)
			write(path, "");
		scope(exit) if (exists(path)) remove(path);
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		string[] received;
		tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { received ~= row; };

		startTestClaudeFeed(tracker, 1, path);
		assert(received.length == 0);
		write(path, frame.join("\n") ~ "\n");
		tracker.ingestMirrorRows(1, frame);
		assert(received == frame);
	}
}

@("an absorbed Claude send cannot claim the next persisted user boundary in either order")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto tasks = [1: TaskData(1, "", ""), 2: TaskData(2, "", "")];
	JsonlTracker tracker;
	tracker.getTask = (int tid) => &tasks[tid];
	tracker.historyGeneration = (int) => 0;
	size_t[] resolved;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		assert(boundary.anchor == "later-user");
		resolved ~= seq;
	};

	enum member = `{"type":"item/started","item_type":"user_message","uuid":"absorbed-member"}`;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.noteLiveBoundaryCandidate(1, 1, member, null, 0, true);
	tracker.noteNonCanonicalLocalUser(1, "absorbed-member", 0);

	setTestLiveContext(tracker, 2, new ClaudeCodeAgent());
	tracker.noteNonCanonicalLocalUser(2, "absorbed-member", 0);
	tracker.noteLiveBoundaryCandidate(2, 1, member);

	foreach (tid; [1, 2])
	{
		assert(tracker.boundaryState[tid].liveByKind.get(
			PersistedHistoryBoundaryKind.user, null).length == 0);
		tracker.boundaryState[tid].persistedByKind[PersistedHistoryBoundaryKind.user] ~=
			JsonlTracker.PersistedBoundaryCandidate(PersistedHistoryBoundary("later-user",
				PersistedHistoryBoundaryKind.user, null), false, 0);
		tracker.noteLiveBoundaryCandidate(tid, 2,
			`{"type":"item/started","item_type":"user_message","uuid":"later-user"}`);
	}
	assert(resolved == [2, 2]);
}

@("Claude exit reattachment preserves delivered user rows and catches up unread user rows")
unittest
{
	import std.file : remove, write;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import cydo.agent.contract : HistoryAccess;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum prior = `{"type":"user","uuid":"prior","message":{"content":"prior"}}`;
	enum unread = `{"type":"user","uuid":"unread","message":{"content":"unread"}}`;
	string[][] results;
	foreach (resuming; [false, true])
	{
		write(path, "");
		scope(exit) remove(path);
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		auto agent = new ClaudeCodeAgent();
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		setTestLiveContext(tracker, 1, agent, resuming);
		tracker.historyGeneration = (int) => task.history.generation;
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, NativeHistoryProfile(agent.driver, "/tmp"), "session", path));
		string[] rows;
		tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { rows ~= row; };
		startTestClaudeFeed(tracker, 1, path);
		write(path, prior ~ "\n");
		tracker.ingestMirrorRows(1, [prior]);
		assert(rows == [prior]);
		auto generation = task.history.generation;
		tracker.invalidateLineage(1);
		write(path, prior ~ "\n" ~ unread ~ "\n");
		tracker.ingestMirrorRows(1, [unread]);
		assert(rows == [prior]);
		assert(task.history.generation == generation);
		tracker.finalReconcileJsonlIfPresent(1);
		tracker.finalReconcileJsonlIfPresent(1);
		results ~= rows;
	}
	import std.conv : to;
	assert(results == [[prior, unread], [prior, unread]],
		"fresh and resumed delivery outcomes: " ~ results.to!string);
}

@("Claude feed treats malformed UUID kinds as identity-less")
unittest
{
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum head = `{"type":"system","uuid":"head"}`;
	enum tail = `{"type":"system","uuid":"tail"}`;
	foreach (value; ["{}", "false", "[]", "42", "null"])
	{
		auto malformed = `{"type":"attachment","uuid":` ~ value ~ `}`;
		write(path, head ~ "\n" ~ malformed ~ "\n");
		scope(exit) remove(path);
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		auto agent = new ClaudeCodeAgent;
		setTestLiveContext(tracker, 1, agent);
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
		string[] rows;
		tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { rows ~= row; };
		startTestClaudeFeed(tracker, 1, path);
		assert(rows == [head, malformed]);
		File(path, "a").write(malformed ~ "\n" ~ tail ~ "\n" ~ malformed ~ "\n");
		tracker.ingestMirrorRows(1, [malformed]);
		assert(rows == [head, malformed, malformed]);
		tracker.ingestMirrorRows(1, [tail, malformed]);
		assert(rows == [head, malformed, malformed, tail, malformed]);
		tracker.finalReconcileJsonlIfPresent(1);
		tracker.invalidateLineage(1);
		tracker.finalReconcileJsonlIfPresent(1);
		assert(rows == [head, malformed, malformed, tail, malformed]);
	}
	foreach (row; [
		`{"uuid":"saved"}`,
		`{"uuid":"saved","type":null}`,
	])
	{
		write(path, "");
		scope(exit) remove(path);
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		auto agent = new ClaudeCodeAgent;
		setTestLiveContext(tracker, 1, agent);
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
		string[] rows;
		tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { rows ~= row; };
		startTestClaudeFeed(tracker, 1, path);
		write(path, row ~ "\n");
		tracker.finalReconcileJsonlIfPresent(1);
		tracker.ingestMirrorRows(1, [row]);
		tracker.invalidateLineage(1);
		tracker.finalReconcileJsonlIfPresent(1);
		assert(rows == [row]);
	}
}

@("Claude mirror ingestion rejects corrupt JSON documents")
unittest
{
	import std.exception : assertThrown;
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, "");
	scope (exit) remove(path);
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	string[] received;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { received ~= row; };

	void checkCorruptRows()
	{
		foreach (row; [
			"",
			`{"type":"system","uuid":"test"`,
			`{"type":"system","uuid":"test"} trailing`,
		])
			assertThrown(tracker.ingestMirrorRows(1, [row]));
		assert(received.length == 0);
	}

	checkCorruptRows();
	startTestClaudeFeed(tracker, 1, path);
	checkCorruptRows();
	tracker.invalidateLineage(1);
	checkCorruptRows();
}

@("Claude whole-file reads reject a delivered row after an undelivered one")
unittest
{
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum prompt = `{"type":"user","uuid":"prior","message":{"content":"prior"}}`;
	enum first = `{"type":"attachment","uuid":"first","parentUuid":"prior","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum second = `{"type":"attachment","uuid":"second","parentUuid":"first","timestamp":"2026-11-25T15:44:37.686Z","attachment":{"type":"hook_success"}}`;
	enum message = "Claude transcript row second was delivered before earlier row first";
	foreach (resuming; [false, true])
	{
		foreach (reattach; [false, true])
		{
			write(path, "");
			scope(exit) remove(path);
			TaskData task = TaskData(1, "", "");
			task.history.reset(Watermark.none());
			JsonlTracker tracker;
			tracker.getTask = (int) => &task;
			tracker.historyGeneration = (int) => task.history.generation;
			auto agent = new ClaudeCodeAgent;
			setTestLiveContext(tracker, 1, agent, resuming);
			tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
				HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
			tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(
				LiveHistoryWatchTarget(tracker.liveContexts[1], path));
			startTestClaudeFeed(tracker, 1, path);
			write(path, prompt ~ "\n" ~ first ~ "\n" ~ second ~ "\n");
			tracker.ingestMirrorRows(1, [prompt, second]);

			string[] diagnostics;
			tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
			if (reattach)
			{
				tracker.invalidateLineage(1);
				tracker.finalReconcileJsonlIfPresent(1);
			}
			else
				tracker.finalReconcileJsonlIfPresent(1);
			assert(diagnostics == [message]);
		}

		write(path, "");
		scope(exit) remove(path);
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		auto agent = new ClaudeCodeAgent;
		setTestLiveContext(tracker, 1, agent, resuming);
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
		string[] delivered;
		tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[] events) {
			delivered ~= row;
			recordTestContextPublication(task, events);
		};
		startTestClaudeFeed(tracker, 1, path);
		write(path, prompt ~ "\n" ~ first ~ "\n" ~ second ~ "\n");
		tracker.ingestMirrorRows(1, [prompt, first]);
		tracker.finalReconcileJsonlIfPresent(1);
		tracker.finalReconcileJsonlIfPresent(1);
		assert(delivered == [prompt, first, second]);
	}
}

@("Claude exit after detaching retains the chain from mirrored rows")
unittest
{
	import std.json : parseJSON;
	import std.file : remove, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum unread = `{"type":"system","uuid":"unread","subtype":"informational","level":"info","content":"Unread fixture row"}`;
	enum prior = `{"type":"user","uuid":"prior","message":{"content":"prior"}}`;
	enum child = `{"type":"attachment","uuid":"child","parentUuid":"prior","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	foreach (resuming; [false, true])
	{
		write(path, "");
		scope(exit) remove(path);
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		auto agent = new ClaudeCodeAgent;
		setTestLiveContext(tracker, 1, agent, resuming);
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
		string[] delivered;
		string contextEvent;
		tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[] events) {
			delivered ~= row;
			recordTestContextPublication(task, events);
			foreach (event; events)
				contextEvent = event.translated;
		};
		startTestClaudeFeed(tracker, 1, path);
		write(path, unread ~ "\n" ~ prior ~ "\n");
		tracker.ingestMirrorRows(1, [unread, prior]);
		tracker.invalidateLineage(1);
		write(path, unread ~ "\n" ~ prior ~ "\n" ~ child ~ "\n");
		tracker.finalReconcileJsonlIfPresent(1);
		assert(delivered == [unread, prior, child]);
		auto event = parseJSON(contextEvent);
		assert(event["type"].str == "agent/context");
		assert(event["owner"]["kind"].str == "message" && event["owner"]["id"].str == "prior");
		assert(event["setup_anchor"].str == "unread");

		auto replay = agent.createHistoryReplay();
		replay.translateHistoryLine(unread, 1);
		replay.translateHistoryLine(prior, 2);
		assert(contextEvent == replay.translateHistoryLine(child, 3)[0].translated);
	}
}

@("Claude feed seeds only active rows and starts a new chain after stop or reset")
unittest
{
	import std.json : parseJSON;
	import std.array : join;
	import std.file : remove, write;
	import cydo.agent.drivers.claude_branches : attachmentRewindRows;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum reappearing = `{"type":"attachment","uuid":"later","parentUuid":"u2","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	enum newPrompt = `{"type":"user","uuid":"u2","message":{"content":"replacement"}}`;
	foreach (stop; [false, true])
	{
		auto fixtureRows = attachmentRewindRows.dup;
		fixtureRows[3] = `{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"id":"m1","content":[{"type":"text","text":"first reply"}]}}`;
		fixtureRows[17] = `{"type":"assistant","uuid":"a3","parentUuid":"u3","message":{"id":"m3","content":[{"type":"text","text":"third reply"}]}}`;
		fixtureRows[4] = `{"type":"attachment","uuid":"at1","parentUuid":"a1","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
		auto content = fixtureRows.join("\n") ~ "\n";
		write(path, content);
		scope(exit) remove(path);
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.atBytes(content.length));
		task.history.contextOrder.notePublished("at1");
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		auto agent = new ClaudeCodeAgent;
		setTestLiveContext(tracker, 1, agent);
		string[] events;
		tracker.onClaudeTranscriptRow = (int, string, TranslatedEvent[] translated) {
			recordTestContextPublication(task, translated);
			foreach (event; translated)
				events ~= event.translated;
		};
		startTestClaudeFeed(tracker, 1, path);
		enum afterRewind = `{"type":"attachment","uuid":"after-rewind","parentUuid":"u1","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
		tracker.ingestMirrorRows(1, [reappearing, afterRewind]);
		assert(events.length == 1);
		auto retained = parseJSON(events[0]);
		assert(retained["type"].str == "agent/context" && retained["uuid"].str == "after-rewind");
		assert(retained["owner"]["kind"].str == "message" && retained["owner"]["id"].str == "u1");
		assert(retained["setup_anchor"].str == "u1");

		tracker.stopJsonlWatch(1);
		if (!stop)
			task.history.reset(Watermark.atBytes(newPrompt.length + 1));
		setTestLiveContext(tracker, 1, agent, stop);
		write(path, newPrompt ~ "\n");
		startTestClaudeFeed(tracker, 1, path);
		tracker.ingestMirrorRows(1, [reappearing]);
		assert(events.length == 2);
		auto afterReset = parseJSON(events[1]);
		assert(afterReset["type"].str == "agent/context" && afterReset["uuid"].str == "later");
		assert(afterReset["owner"]["kind"].str == "message" && afterReset["owner"]["id"].str == "u2");
		assert(afterReset["setup_anchor"].str == "u2");
	}
}

@("Claude delivery rejects a feed from a different history generation")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent);
	startTestClaudeFeed(tracker, 1);
	task.history.reset(Watermark.none());
	assertThrown!AssertError(tracker.ingestMirrorRows(1,
		[`{"type":"user","uuid":"prompt","message":{"content":"prompt"}}`]));
}

version (unittest)
private void recordTestContextPublication(ref TaskData task, TranslatedEvent[] events)
{
	import cydo.foundation.json : JSONOptional, JSONPartial, jsonParse;
	@JSONPartial static struct Identity
	{
		string type;
		@JSONOptional string uuid;
	}
	foreach (event; events)
	{
		auto body = jsonParse!Identity(event.translated);
		if (body.type == "agent/context")
			task.history.contextOrder.notePublished(body.uuid);
	}
}

version (unittest)
{
	private enum ClaudeRewindCompletion { exit, detachedExit, nativeBarrier }

	private struct ClaudeContextKey
	{
		string uuid;
		string ownerKind;
		string ownerId;
		string setupAnchor;
	}

	private import std.json : JSONValue;

	private ClaudeContextKey[] claudeContextKeys(const JSONValue event)
	{
		import std.json : JSONType;

		if (event["type"].str != "agent/context")
			return null;
		auto anchor = "setup_anchor" in event.object;
		return [ClaudeContextKey(event["uuid"].str, event["owner"]["kind"].str,
			event["owner"]["id"].str, anchor && anchor.type == JSONType.string ? anchor.str : null)];
	}

	private enum rewindAttachment = `"timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}`;
	private enum rewindOrphan = `{"type":"attachment","uuid":"orphan","parentUuid":null,` ~ rewindAttachment ~ "}";
	private enum rewindOwnerRows = [
		rewindOrphan,
		`{"type":"user","uuid":"u2","parentUuid":"orphan","message":{"content":"abandoned"}}`,
		`{"type":"last-prompt","leafUuid":"orphan","rewound":true,"cutUuid":"u2"}`,
		`{"type":"user","uuid":"u3","parentUuid":"orphan","message":{"content":"replacement"}}`,
		`{"type":"attachment","uuid":"child","parentUuid":"orphan",` ~ rewindAttachment ~ "}",
	];
	private enum rewindSetupRows = [
		`{"type":"attachment","uuid":"old-setup","parentUuid":null,` ~ rewindAttachment ~ "}",
		`{"type":"user","uuid":"u1","parentUuid":null,"message":{"content":"first"}}`,
		`{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"id":"m1","content":[{"type":"text","text":"first response"}]}}`,
		`{"type":"last-prompt","leafUuid":null,"rewound":true,"cutUuid":"u1"}`,
		`{"type":"attachment","uuid":"new-setup","parentUuid":null,` ~ rewindAttachment ~ "}",
		`{"type":"user","uuid":"u2","parentUuid":"new-setup","message":{"content":"again"}}`,
	];

	private enum rewindTwoRootRows = [
		`{"type":"user","uuid":"p0","parentUuid":null,"message":{"content":"first"}}`,
		`{"type":"last-prompt","leafUuid":null,"rewound":true,"cutUuid":"p0"}`,
		`{"type":"user","uuid":"p1","parentUuid":null,"message":{"content":"second"}}`,
		`{"type":"attachment","uuid":"abandoned","parentUuid":"p1",` ~ rewindAttachment ~ "}",
		`{"type":"last-prompt","leafUuid":null,"rewound":true,"cutUuid":"p1"}`,
		`{"type":"user","uuid":"p2","parentUuid":null,"message":{"content":"third"}}`,
	];
	private enum rewindNestedRows = [
		`{"type":"user","uuid":"n0","parentUuid":null,"message":{"content":"first"}}`,
		`{"type":"last-prompt","leafUuid":null,"rewound":true,"cutUuid":"n0"}`,
		`{"type":"user","uuid":"n1","parentUuid":null,"message":{"content":"branch root"}}`,
		`{"type":"user","uuid":"n2","parentUuid":"n1","message":{"content":"nested turn"}}`,
		`{"type":"attachment","uuid":"nested-abandoned","parentUuid":"n2",` ~ rewindAttachment ~ "}",
		`{"type":"last-prompt","leafUuid":"n1","rewound":true,"cutUuid":"n2"}`,
		`{"type":"user","uuid":"n3","parentUuid":"n1","message":{"content":"nested replacement"}}`,
		`{"type":"attachment","uuid":"branch-abandoned","parentUuid":"n3",` ~ rewindAttachment ~ "}",
		`{"type":"last-prompt","leafUuid":null,"rewound":true,"cutUuid":"n1"}`,
		`{"type":"user","uuid":"n4","parentUuid":null,"message":{"content":"final turn"}}`,
		`{"type":"attachment","uuid":"visible","parentUuid":"n4",` ~ rewindAttachment ~ "}",
	];

	private enum rewindRevivalRows = [
		`{"type":"user","uuid":"first","parentUuid":null,"message":{"content":"first"}}`,
		`{"type":"last-prompt","leafUuid":null,"rewound":true,"cutUuid":"first"}`,
		`{"type":"user","uuid":"p","parentUuid":null,"message":{"content":"prior"}}`,
		`{"type":"assistant","uuid":"a","parentUuid":"p","message":{"id":"m","content":[{"type":"text","text":"response"}]}}`,
		`{"type":"attachment","uuid":"retained","parentUuid":"a",` ~ rewindAttachment ~ "}",
		`{"type":"user","uuid":"cut","parentUuid":"retained","message":{"content":"undone"}}`,
		`{"type":"last-prompt","leafUuid":"a","rewound":true}`,
		`{"type":"user","uuid":"replacement","parentUuid":"retained","message":{"content":"replacement"}}`,
		`{"type":"attachment","uuid":"after","parentUuid":"retained",` ~ rewindAttachment ~ "}",
	];

	private string[] rewindRevivalLiveRows()
	{
		auto rows = rewindRevivalRows.dup;
		// The cut retains its ancestors, including attachments after the leaf.
		rows[6] = `{"type":"last-prompt","leafUuid":"a","cutUuid":"cut","rewound":true}`;
		return rows;
	}

	private string[] rewindOrphanRows()
	{
		import cydo.agent.drivers.claude_branches : attachmentRewindRows;

		auto rows = attachmentRewindRows[0 .. 11] ~ [rewindOrphan] ~ attachmentRewindRows[11 .. 17]
			~ [`{"type":"attachment","uuid":"child","parentUuid":"u3",` ~ rewindAttachment ~ "}"];
		rows[3] = rewindSetupRows[2];
		rows[4] = `{"type":"attachment","uuid":"at1","parentUuid":"a1",` ~ rewindAttachment ~ "}";
		rows[10] = `{"type":"assistant","uuid":"a2","parentUuid":"u2","message":{"id":"m2","content":[{"type":"text","text":"abandoned response"}]}}`;
		return rows;
	}

	private struct ClaudeRewindRun
	{
		ClaudeContextKey[] published;
		ClaudeContextKey[] replayed;
		JSONValue[] broadcastEvents;
		ClaudeContextKey[] publicationsAtSplit;
		ClaudeContextKey[] publicationsAtMarker;
		bool[string] inactiveUuids;
	}

	private void assertOwnedPublishedRaw(string row, const(TranslatedEvent)[] events)
	{
		import core.memory : GC;
		import cydo.foundation.testing.ownership : assertDetachedSlices;

		foreach (ref event; events)
		{
			auto block = GC.query(event.raw.ptr);
			assert(block.base !is null, "published Claude raw must be GC-owned");
			// Large arrays can start after the GC allocation's array header.
			auto allocation = (cast(const(ubyte)*) block.base)[0 .. block.size];
			assertDetachedSlices(allocation, cast(const(void)[]) row);
			assert(event.raw.ptr - cast(const(char)*) block.base <= 16,
				"published Claude raw starts inside a larger allocation");
			assert(block.size < 2 * event.raw.length + 4096,
				"published Claude raw retains a larger allocation");
		}
	}

	private ClaudeRewindRun runClaudeRewind(const(string)[] rows, size_t split,
		ClaudeRewindCompletion completion, bool reconcileAfterDelivery = true,
		bool everyPrefix = false,
		bool freshAttach = false, size_t initialDiskEnd = 0, string missingOwner = null)
	{
		import core.memory : GC;
		import std.algorithm : canFind, splitter;
		import std.array : array, join;
		import std.file : remove, tempDir, write;
		import std.json : parseJSON;
		import std.path : buildPath;
		import std.uuid : randomUUID;
		import ae.sys.data : Data;
		import cydo.agent.drivers.claude_queue : classifyClaudeQueueRecords, replayHistoryRowEligible;
		import cydo.domain.storage.persistence : LoadedHistory;
		import cydo.foundation.testing.ownership : assertDetachedSlices;
		import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

		auto scratch = TestDir("jt");
		auto path = buildPath(scratch.path, "history.jsonl");
		auto baseline = freshAttach ? rows[0 .. split].join("\n") ~ "\n" : "";
		auto attachContent = freshAttach && initialDiskEnd
			? rows[0 .. initialDiskEnd].join("\n") ~ "\n" : baseline;
		write(path, attachContent);
		scope(exit) remove(path);
		auto task = TaskData(1, "", "");
		task.history.reset(freshAttach ? Watermark.atBytes(baseline.length) : Watermark.none());
		if (freshAttach)
			task.history.load((ulong) => LoadedHistory.init);
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		auto agent = new ClaudeCodeAgent;
		setTestLiveContext(tracker, 1, agent);
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
		tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(
			LiveHistoryWatchTarget(tracker.liveContexts[1], path));

		ClaudeRewindRun run;
		bool verdictKnown = everyPrefix || freshAttach;
		bool[int] knownInactive;
		HistoryEventPipelineHost host;
		host.getTask = tracker.getTask;
		host.sendToSubscribed = (int, Data data, Nullable!ulong generation, scope void delegate() onEnqueued) {
			auto event = parseJSON(cast(string) data.toGC())["event"];
			run.broadcastEvents ~= event;
			run.published ~= claudeContextKeys(event);
		};
		auto pipeline = new HistoryEventPipeline(host);
		import cydo.protocol.context_order : ContextOrder, ContextTarget;
		TranslatedEvent[][string] fixtureOutput;
		foreach (row; rows)
		{
			if (!row.length)
				continue;
			auto replay = agent.createHistoryReplay();
			fixtureOutput[row] = replay.translateHistoryLine(row, 1) ~ replay.finishHistoryReplay();
		}
		bool[ContextTarget] simulatedStdout;
		void publishOwners(string row)
		{
			foreach (event; fixtureOutput.get(row, null))
			{
				auto body = parseJSON(event.translated);
				auto type = body["type"].str;
				auto itemType = "item_type" in body.object;
				auto itemId = "item_id" in body.object;
				auto uuid = "uuid" in body.object;
				auto target = ContextOrder.target(type, itemType ? itemType.str : null,
					itemId ? itemId.str : null, uuid ? uuid.str : null);
				if (!target.id.length || target.id == missingOwner || target in simulatedStdout)
					continue;
				simulatedStdout[target] = true;
				pipeline.appendAndBroadcastTaskEvent(1, event);
			}
		}
		if (freshAttach)
			foreach (row; rows[0 .. split])
				publishOwners(row);
		const(void)[][const(void)*] transcriptBuffers;
		tracker.onClaudeTranscriptRow = (int tid, string row, TranslatedEvent[] events) {
			assertOwnedPublishedRaw(row, events);
			// A delivered row exposes the backing allocation of an internal read.
			auto block = GC.query(row.ptr);
			if (block.base !is null && block.base !in transcriptBuffers)
				transcriptBuffers[block.base] = (cast(const(ubyte)*) block.base)[0 .. block.size];
			publishOwners(row);
			foreach (event; events)
				pipeline.appendAndBroadcastTaskEvent(tid, event);
		};

		void replayThrough(size_t through, const bool[int] inactive,
			void delegate(TranslatedEvent[] events) collect)
		{
			auto prefix = rows[0 .. through];
			auto classification = classifyClaudeQueueRecords(prefix.join("\n") ~ "\n", inactive);
			auto replay = agent.createHistoryReplay();
			foreach (i, row; prefix)
			{
				auto line = cast(int) i + 1;
				if (replayHistoryRowEligible(row, (line in inactive) !is null,
					(line in classification.duplicateRows) !is null))
					collect(replay.translateHistoryLine(row, line));
			}
			collect(replay.finishHistoryReplay());
		}

		ClaudeContextKey[] replayActive(size_t through, const bool[int] inactive)
		{
			ClaudeContextKey[] keys;
			replayThrough(through, inactive, (TranslatedEvent[] events) {
				foreach (event; events)
					keys ~= claudeContextKeys(parseJSON(event.translated));
			});
			return keys;
		}

		void checkPublications(size_t start, size_t through)
		{
			import std.algorithm : canFind;
			import std.format : format;

			if (!verdictKnown || start == run.published.length)
				return;
			auto replayed = replayActive(through, knownInactive);
			foreach (key; run.published[start .. $])
				assert(replayed.canFind(key), format("publication differs from known verdict at split %s, %s: %s",
					split, completion, key));
		}

		void checkHistory()
		{
			assert(task.history.length == run.broadcastEvents.length, "stored and broadcast counts differ");
			foreach (i, event; run.broadcastEvents)
				assert(parseJSON(cast(string) task.history[i].toGC())["event"] == event,
					"stored and broadcast events differ in content or order");
		}

		// Mirror rows share one GC allocation, as they do in a decoded stdout frame.
		auto frameBuffer = rows.join("\n");
		auto mirrorRows = frameBuffer.splitter('\n').array;
		void mirrorBatch(size_t begin, size_t end)
		{
			if (begin == end)
				return;
			auto content = rows[0 .. end].join("\n") ~ "\n";
			write(path, content);
			void send(size_t through)
			{
				if (begin == through)
					return;
				auto published = run.published.length;
				auto frame = mirrorRows[begin .. through];
				auto before = ClaudeCodeAgent.historyRowClassifications;
				tracker.ingestMirrorRows(1, frame);
				assert(ClaudeCodeAgent.historyRowClassifications - before == frame.length,
					"mirror classifies only the rows in the frame");
				checkPublications(published, through);
				checkHistory();
				begin = through;
			}
			foreach (i; begin .. end)
			{
				auto row = parseJSON(rows[i]);
				auto rewound = "rewound" in row.object;
				if (row["type"].str != "last-prompt" || !rewound || !rewound.boolean)
					continue;
				send(i);
				auto prefix = rows[0 .. i + 1].join("\n") ~ "\n";
				knownInactive = agent.inactiveHistoryLines(prefix);
				verdictKnown = true;
				task.history.reset(Watermark.atBytes(prefix.length));
				tracker.invalidateLineage(1);
				task.history.load((ulong) => LoadedHistory.init);
				run.broadcastEvents = null;
				run.published = null;
				simulatedStdout = null;
				replayThrough(i + 1, knownInactive, (TranslatedEvent[] events) {
					foreach (event; events)
						pipeline.appendAndBroadcastTaskEvent(1, event);
				});
				tracker.attachClaudeRewindPrefix(1, prefix);
				checkPublications(0, i + 1);
				checkHistory();
				run.publicationsAtMarker = run.published;
				begin = i + 1;
			}
			send(end);
		}

		void mirror(size_t begin, size_t end)
		{
			if (everyPrefix)
				foreach (i; begin .. end)
				{
					mirrorBatch(i, i + 1);
					auto published = run.published.length;
					auto prefix = rows[0 .. i + 1].join("\n") ~ "\n";
					knownInactive = agent.inactiveHistoryLines(prefix);
					tracker.finalReconcileJsonlIfPresent(1);
					checkPublications(published, i + 1);
					checkHistory();
				}
			else
				mirrorBatch(begin, end);
		}

		if (freshAttach)
		{
			knownInactive = agent.inactiveHistoryLines(baseline);
			replayThrough(split, knownInactive, (TranslatedEvent[] events) {
				foreach (event; events)
					pipeline.appendAndBroadcastTaskEvent(1, event);
			});
			checkPublications(0, split);
			knownInactive = agent.inactiveHistoryLines(attachContent);
		}
		auto replayPublications = run.published.length;
		tracker.startClaudeFeed(1, ClaudeLaunchBaseline.read(path));
		if (freshAttach)
			checkPublications(replayPublications, initialDiskEnd ? initialDiskEnd : split);
		else
			mirror(0, split);
		checkHistory();
		run.publicationsAtSplit = run.published;
		auto mirroredBroadcasts = run.broadcastEvents.length;
		if (completion == ClaudeRewindCompletion.nativeBarrier)
			mirror(split, rows.length);
		auto content = rows.join("\n") ~ "\n";
		write(path, content);
		auto inactive = agent.inactiveHistoryLines(content);
		auto publishedBeforeRead = run.published.length;
		knownInactive = inactive;
		verdictKnown = true;
		if (completion == ClaudeRewindCompletion.detachedExit)
		{
			auto generation = task.history.generation;
			tracker.invalidateLineage(1);
			tracker.finalReconcileJsonlIfPresent(1);
			assert(task.history.generation == generation);
			checkHistory();
			if (!inactive.length && split == rows.length)
				assert(run.broadcastEvents.length == mirroredBroadcasts);
		}
		if (completion == ClaudeRewindCompletion.exit || (completion == ClaudeRewindCompletion.nativeBarrier && reconcileAfterDelivery))
			tracker.finalReconcileJsonlIfPresent(1);
		if (!inactive.length && split == rows.length)
			assert(run.broadcastEvents.length == mirroredBroadcasts);
		checkPublications(publishedBeforeRead, rows.length);

		checkHistory();

		run.replayed = replayActive(rows.length, inactive);
		foreach (i, row; rows)
			if (cast(int) i + 1 in inactive)
			{
				auto record = parseJSON(row);
				if (auto uuid = "uuid" in record.object)
					run.inactiveUuids[uuid.str] = true;
			}
		auto forbidden = transcriptBuffers.values ~ [cast(const(void)[]) frameBuffer];
		assertDetachedSlices(tracker.claudeFeeds[1], forbidden);
		if (auto boundary = 1 in tracker.boundaryState)
			assertDetachedBoundaryState(*boundary, forbidden);
		return run;
	}

	private void assertRewindOrphanParity(ClaudeRewindCompletion completion)
	{
		auto run = runClaudeRewind(rewindOrphanRows(), 12, completion, false);
		assert("orphan" in run.inactiveUuids);
		assert(run.replayed == [ClaudeContextKey("at1", "message", "m1"),
			ClaudeContextKey("child", "message", "u3")]);
		assert(run.published == run.replayed, "deferred attachment from the abandoned turn was published");
	}
}

@("Claude feed publishes context raw that does not retain the transcript read")
unittest
{
	import core.memory : GC;
	import std.file : append, write;
	import std.json : parseJSON;
	import ae.sys.data : Data;
	import cydo.domain.storage.persistence : LoadedHistory;
	import cydo.foundation.testing.ownership : assertDetachedSlices;
	import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventPipelineHost;

	enum tid = 1;
	enum prompt = rewindSetupRows[1];
	enum baseline = prompt ~ "\n";
	enum bound = `{"type":"attachment","uuid":"bound","parentUuid":"u1",` ~ rewindAttachment ~ "}";
	enum malformed = `{"type":"attachment","uuid":"bad","parentUuid":"u1","timestamp":"bogus","attachment":{"type":"hook_success"}}`;
	enum deferred = rewindSetupRows[4];
	enum setup = rewindSetupRows[5];
	enum reconciled = `{"type":"attachment","uuid":"exit","parentUuid":"u2",` ~ rewindAttachment ~ "}";
	enum rewind = `{"type":"last-prompt","leafUuid":"u1","rewound":true,"cutUuid":"u2"}`;
	enum prefixAttachment = `{"type":"attachment","uuid":"prefix","parentUuid":"u1",` ~ rewindAttachment ~ "}";

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, baseline ~ bound ~ "\n" ~ malformed ~ "\n" ~ deferred ~ "\n" ~ setup ~ "\n");
	auto task = TaskData(tid, "", "");
	task.history.reset(Watermark.atBytes(baseline.length));
	task.history.load((ulong) => LoadedHistory.init);
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	auto agent = new ClaudeCodeAgent;
	setTestLiveContext(tracker, tid, agent, true);
	tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
		HistoryAccess(agent, tracker.liveContexts[tid].profile, "session", path));
	tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(
		LiveHistoryWatchTarget(tracker.liveContexts[tid], path));

	HistoryEventPipelineHost host;
	host.getTask = tracker.getTask;
	host.sendToSubscribed = (int, Data, Nullable!ulong, scope void delegate()) {};
	auto pipeline = new HistoryEventPipeline(host);
	void publishPrompt(string row)
	{
		auto replay = agent.createHistoryReplay();
		foreach (event; replay.translateHistoryLine(row, 1) ~ replay.finishHistoryReplay())
			pipeline.appendAndBroadcastTaskEvent(tid, event);
	}

	string[] sourceRows, rawRows, eventTypes;
	const(void)[][const(void)*] transcriptBuffers;
	tracker.onClaudeTranscriptRow = (int taskId, string row, TranslatedEvent[] events) {
		auto block = GC.query(row.ptr);
		assert(block.base !is null, "expected a GC-backed transcript read");
		transcriptBuffers[block.base] = (cast(const(ubyte)*) block.base)[0 .. block.size];
		assertOwnedPublishedRaw(row, events);
		foreach (event; events)
		{
			sourceRows ~= row;
			rawRows ~= event.raw;
			eventTypes ~= parseJSON(event.translated)["type"].str;
			pipeline.appendAndBroadcastTaskEvent(taskId, event);
		}
	};

	void checkStoredRaw(string[] expected)
	{
		string[] stored;
		foreach (i; 0 .. task.history.length)
		{
			auto raw = task.history.rawAt(i);
			assert(GC.addrOf(raw.ptr) !in transcriptBuffers, "stored raw retains a transcript read");
			// Prompt events come from the separate replay used to establish owners.
			if (raw != prompt && raw != setup)
				stored ~= raw;
		}
		assert(stored == expected);
	}

	tracker.startClaudeFeed(tid, ClaudeLaunchBaseline.read(path));
	assert(sourceRows == [bound, malformed, setup]);
	assert(rawRows == [bound, malformed, deferred]);
	assert(eventTypes == ["agent/context", "agent/unrecognized", "agent/context"]);
	// The tracker knows the owners from the transcript. The pipeline holds
	// their context until the corresponding prompt events have arrived.
	checkStoredRaw([malformed]);
	assertDetachedSlices(task.history.contextOrder, transcriptBuffers.values);
	publishPrompt(prompt);
	publishPrompt(setup);

	append(path, reconciled ~ "\n");
	tracker.finalReconcileJsonlIfPresent(tid);
	assert(sourceRows[$ - 1] == reconciled);
	assert(rawRows == [bound, malformed, deferred, reconciled]);
	checkStoredRaw([malformed, bound, deferred, reconciled]);
	assertDetachedSlices(task.history.contextOrder, transcriptBuffers.values);

	task.history.reset(Watermark.atBytes(baseline.length));
	task.history.load((ulong) => LoadedHistory.init);
	publishPrompt(prompt);
	auto prefix = (baseline ~ setup ~ "\n" ~ rewind ~ "\n" ~ prefixAttachment ~ "\n").idup;
	tracker.attachClaudeRewindPrefix(tid, prefix);
	assert(sourceRows[$ - 1] == prefixAttachment);
	assert(rawRows == [bound, malformed, deferred, reconciled, prefixAttachment]);
	checkStoredRaw([prefixAttachment]);
	assertDetachedSlices(task.history.contextOrder, transcriptBuffers.values);
}

@("A-T1 Claude exit reconciliation drops abandoned deferred context")
unittest
{
	assertRewindOrphanParity(ClaudeRewindCompletion.exit);
}

@("A-T2 Claude detached exit drops abandoned deferred context")
unittest
{
	assertRewindOrphanParity(ClaudeRewindCompletion.detachedExit);
}

@("A-T3 Claude native rewind drops abandoned deferred context")
unittest
{
	assertRewindOrphanParity(ClaudeRewindCompletion.nativeBarrier);
}

@("A-T4 Claude rewind rebuilds attachment ownership and preserves earlier publication")
unittest
{
	auto run = runClaudeRewind(rewindOwnerRows, 2, ClaudeRewindCompletion.exit);
	assert(run.replayed == [ClaudeContextKey("orphan", "message", "u3", "u3"),
		ClaudeContextKey("child", "message", "u3", "u3")]);
	assert(run.published == [ClaudeContextKey("orphan", "message", "u2", "u2"), run.replayed[1]],
		"the retained attachment must appear once and its child must follow replay");
}

@("A-T4 Claude rebinds unpublished context on a new rewind verdict")
unittest
{
	auto run = runClaudeRewind(rewindOwnerRows, 2, ClaudeRewindCompletion.nativeBarrier,
		false, false, false, 0, "u2");
	assert(run.publicationsAtSplit.length == 0);
	assert(run.publicationsAtMarker.length == 0);
	assert(run.published == [ClaudeContextKey("orphan", "message", "u3", "u3"),
		ClaudeContextKey("child", "message", "u3", "u3")]);
	size_t ownerIndex = size_t.max, contextIndex = size_t.max;
	foreach (i, event; run.broadcastEvents)
		if (auto uuid = "uuid" in event.object)
		{
			if (uuid.str == "u3")
				ownerIndex = i;
			if (uuid.str == "orphan")
				contextIndex = i;
		}
	assert(ownerIndex < contextIndex && contextIndex < run.broadcastEvents.length);
}

version (unittest)
private void assertRewindSetupParity(ClaudeRewindCompletion completion)
{
	auto run = runClaudeRewind(rewindSetupRows, 3, completion, false);
	assert("old-setup" in run.inactiveUuids);
	assert(run.replayed == [ClaudeContextKey("new-setup", "message", "u2", "u2")]);
	assert(run.publicationsAtSplit.length == 1, "initial setup context must publish before rewind");
	auto expected = completion == ClaudeRewindCompletion.nativeBarrier
		? run.replayed : [ClaudeContextKey("old-setup", "message", "u1", "u1"), run.replayed[0]];
	assert(run.published == expected, "replacement setup context did not follow replay");
}

@("A-T5 Claude rewind to the root reopens the setup epoch on exit")
unittest
{
	assertRewindSetupParity(ClaudeRewindCompletion.exit);
}

@("A-T5 Claude rewind to the root reopens the setup epoch at the native barrier")
unittest
{
	assertRewindSetupParity(ClaudeRewindCompletion.nativeBarrier);
}

@("A-T6 Claude attached and detached exit publish nothing new without rewind")
unittest
{
	auto rows = rewindSetupRows[0 .. 3];
	foreach (completion; [ClaudeRewindCompletion.exit, ClaudeRewindCompletion.detachedExit])
	{
		auto run = runClaudeRewind(rows, rows.length, completion);
		assert(run.replayed == [ClaudeContextKey("old-setup", "message", "u1", "u1")]);
		assert(run.published == run.replayed);
	}
}

@("A-T7 Claude context follows replay across every rewind delivery split")
unittest
{
	import std.array : array;
	import std.format : format;
	import cydo.agent.drivers.claude_branches : claudeLegacyQueueRewindRows, claudeQueueRewindRows;
	import cydo.agent.drivers.claude_transcript_fixtures : nativeRewind;

	auto duplicatePromptRows = rewindSetupRows[0 .. 2] ~ [rewindSetupRows[1],
		`{"type":"attachment","uuid":"after-duplicate","parentUuid":"u1",` ~ rewindAttachment ~ "}"]
		~ rewindSetupRows[2 .. $];
	enum attachment = `{"type":"attachment","uuid":"after-assistant","parentUuid":"a1",` ~ rewindAttachment ~ "}";
	enum malformed = `{"type":"attachment","uuid":"after-assistant","parentUuid":"a1","attachment":{"type":"hook_success"}}`;
	auto duplicateAfterAssistantRows = rewindSetupRows[1 .. 3] ~ [rewindSetupRows[1], attachment];
	auto duplicateAttachmentRows = rewindSetupRows[1 .. 3] ~ [attachment, attachment];
	auto malformedThenValidRows = rewindSetupRows[1 .. 3] ~ [malformed, attachment];
	auto fixtures = [
		rewindOrphanRows(), rewindOwnerRows.dup, rewindSetupRows.dup,
		claudeQueueRewindRows.dup, claudeLegacyQueueRewindRows.dup,
		nativeRewind.jsonlRows.array, rewindTwoRootRows.dup,
		rewindNestedRows.dup, rewindRevivalLiveRows(), duplicatePromptRows,
		duplicateAfterAssistantRows, duplicateAttachmentRows, malformedThenValidRows,
	];
	foreach (fixture, rows; fixtures)
		foreach (split; 0 .. rows.length + 1)
			foreach (completion; [ClaudeRewindCompletion.exit, ClaudeRewindCompletion.detachedExit,
				ClaudeRewindCompletion.nativeBarrier])
			{
				auto run = runClaudeRewind(rows, split, completion, true, true);
				auto scenario = format("fixture %s, split %s, %s", fixture, split, completion);
				bool[string] expected;
				foreach (key; run.replayed)
					expected[key.uuid] = true;

				bool[string] seen;
				foreach (key; run.published)
				{
					assert(key.uuid !in seen, format("%s: duplicate %s", scenario, key.uuid));
					seen[key.uuid] = true;
					// Every new publication was checked against the verdict in force.
					// Earlier publications retain their owner and position in history.
					expected.remove(key.uuid);
				}
				assert(!expected.length, format("%s: missing replay keys %s", scenario, expected));
			}
}

version (unittest)
private void assertRetainedContextAcrossRewind(ClaudeRewindCompletion completion)
{
	auto run = runClaudeRewind(rewindRevivalRows, 6, completion);
	assert(run.publicationsAtSplit.length == 1 && run.publicationsAtSplit[0].uuid == "retained");
	assert(run.replayed.length == 2 && run.replayed[0].uuid == "retained"
		&& run.replayed[1].uuid == "after");
	assert(run.published == [run.publicationsAtSplit[0], run.replayed[1]],
		"exit must preserve the published attachment and deliver the post-marker attachment");
}

@("Claude native barrier restores retained context after the marker")
unittest
{
	import std.algorithm : map;
	import std.array : array;

	auto run = runClaudeRewind(rewindRevivalLiveRows(), 6, ClaudeRewindCompletion.nativeBarrier, false);
	assert(run.publicationsAtSplit.map!(key => key.uuid).array == ["retained"]);
	assert(run.publicationsAtMarker.map!(key => key.uuid).array == ["retained"]);
	assert(run.published.map!(key => key.uuid).array == ["retained", "after"]);
	assert(run.published == run.replayed);
}

@("Claude detached exit preserves retained context")
unittest
{
	assertRetainedContextAcrossRewind(ClaudeRewindCompletion.detachedExit);
}

@("Claude attached exit preserves retained context")
unittest
{
	assertRetainedContextAcrossRewind(ClaudeRewindCompletion.exit);
}

@("Claude fresh attach publishes one UUID-bearing diagnostic across a same-generation rebuild")
unittest
{
	import std.algorithm : count;
	import std.json : JSONValue;

	enum malformed = `{"type":"attachment","uuid":"malformed","parentUuid":"a1","timestamp":"bogus","attachment":{"type":"hook_success"}}`;
	auto rows = rewindSetupRows[0 .. 3] ~ [malformed];
	auto run = runClaudeRewind(rows, rows.length, ClaudeRewindCompletion.detachedExit,
		false, false, true);
	assert(run.replayed == [ClaudeContextKey("old-setup", "message", "u1", "u1")]);
	assert(run.publicationsAtSplit.length == 1 && run.published == run.replayed);
	assert(run.broadcastEvents.count!((JSONValue event) => event["type"].str == "agent/unrecognized") == 1);
}

@("Claude fresh attach publishes a baseline record revived by the suffix")
unittest
{
	auto run = runClaudeRewind(rewindRevivalRows, 7, ClaudeRewindCompletion.detachedExit,
		false, false, true, rewindRevivalRows.length);
	assert(run.publicationsAtSplit.length == 2 && run.published == run.replayed);
}

@("Claude fresh attach retains the ledger for baseline records made inactive by the suffix")
unittest
{
	auto run = runClaudeRewind(rewindRevivalRows, 5, ClaudeRewindCompletion.detachedExit,
		false, false, true, 7);
	assert(run.publicationsAtSplit.length == 1 && run.published == run.replayed);
}

@("Claude live and replay agree on row eligibility")
unittest
{
	import std.array : join;
	import cydo.agent.drivers.claude_queue : classifyClaudeQueueRecords, replayHistoryRowEligible;

	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"prompt"}}`;
	enum enqueue = `{"type":"queue-operation","operation":"enqueue","content":"steer"}`;
	enum remove = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","commandUuid":"00000000-0000-4000-8000-000000000001","content":"steer"}`;
	auto rows = [prompt, "", prompt, prompt, enqueue, remove, remove, remove, ""];
	bool[int] inactive = [1: true, 6: true];
	auto replay = classifyClaudeQueueRecords(rows.join("\n") ~ "\n", inactive);
	ClaudeHistoryRowEligibility live;
	bool[] decisions;
	foreach (i, row; rows)
	{
		auto line = cast(int) i + 1;
		auto isInactive = (line in inactive) !is null;
		auto input = ClaudeCodeAgent.ClassifiedRow(row, row.length ? ClaudeCodeAgent.parseHistoryRow(row)
			: ClaudeCodeAgent.HistoryRow.init, line);
		auto keep = JsonlTracker.includeClaudeContextRow(live, input, isInactive);
		assert(keep == replayHistoryRowEligible(row, isInactive, (line in replay.duplicateRows) !is null));
		decisions ~= keep;
	}
	assert(decisions == [false, false, true, false, true, false, true, false, false]);
}

@("Claude catch-up accepts a previously delivered exact duplicate")
unittest
{
	import std.array : join;
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum prompt = `{"type":"user","uuid":"p","message":{"content":"prior"}}`;
	enum assistant = `{"type":"assistant","uuid":"a","parentUuid":"p","message":{"id":"m","content":[{"type":"text","text":"reply"}]}}`;
	enum attachment = `{"type":"attachment","uuid":"at","parentUuid":"a","timestamp":"2026-11-25T15:44:37.685Z","attachment":{"type":"hook_success"}}`;
	foreach (reattach; [false, true])
		foreach (duplicate; [false, true])
		{
			auto scratch = TestDir("jt");
			auto path = buildPath(scratch.path, "history.jsonl");
			write(path, "");
			scope(exit) remove(path);
			TaskData task = TaskData(1, "", "");
			task.history.reset(Watermark.none());
			JsonlTracker tracker;
			tracker.getTask = (int) => &task;
			tracker.historyGeneration = (int) => task.history.generation;
			auto agent = new ClaudeCodeAgent;
			setTestLiveContext(tracker, 1, agent);
			tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
				HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
			tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(
				LiveHistoryWatchTarget(tracker.liveContexts[1], path));
			startTestClaudeFeed(tracker, 1, path);
			write(path, prompt ~ "\n");
			tracker.ingestMirrorRows(1, [prompt]);
			auto rows = duplicate ? [prompt, assistant, prompt, attachment] : [prompt, assistant, attachment];
			write(path, rows.join("\n") ~ "\n");
			if (reattach)
			{
				tracker.invalidateLineage(1);
				tracker.finalReconcileJsonlIfPresent(1);
			}
			else
				tracker.finalReconcileJsonlIfPresent(1);
		}
}

@("Claude tracker reports an unrecorded rewind leaf when attaching")
unittest
{
	import cydo.runtime.launch.types : NativeHistoryProfile;
	import std.file : remove, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, `{"type":"user","uuid":"prompt","message":{"content":"hello"}}` ~ "\n"
		~ `{"type":"last-prompt","leafUuid":"missing","rewound":true}` ~ "\n");
	scope(exit) remove(path);
	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	auto agent = new ClaudeCodeAgent;
	auto context = LiveHistoryContext(agent, NativeHistoryProfile(agent.driver, tempDir()), "session", false);
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.resolveLiveHistoryWatch = (int) =>
		LiveHistoryWatchResolution.target(LiveHistoryWatchTarget(context, path));
	string[] diagnostics;
	tracker.onHistoryError = (int tid, string body) {
		assert(tid == 1);
		diagnostics ~= body;
	};
	tracker.startClaudeFeed(1, ClaudeLaunchBaseline.read(path));
	assert(tracker.claudeHistoryRejected(1));
	assert(diagnostics == ["Claude rewind marker names a leaf not recorded before it: missing [line 2, field leafUuid]"]);
}

@("Claude indexed assistant with malformed content rejects the tracker generation")
unittest
{
	import cydo.foundation.json : toJson;
	import std.algorithm : canFind;

	foreach (content; ["null", "true", "42", "{}"])
	{
		auto task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		startTestClaudeFeed(tracker, 1);
		string[] diagnostics;
		tracker.onHistoryError = (int tid, string body) {
			assert(tid == 1);
			diagnostics ~= body;
		};
		string[] boundaries;
		tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
			boundaries ~= boundary.anchor;
		};

		auto malformed = `{"type":"assistant","uuid":"bad","apiBlockIndex":0,"message":{"id":"Bad","content":`
			~ content ~ "}}";
		tracker.ingestMirrorRows(1, [malformed]);

		tracker.noteLiveBoundaryCandidate(1, 0, `{"type":"turn/stop","uuid":"Good","api_block_count":1}`);
		tracker.ingestMirrorRows(1, [
			`{"type":"assistant","uuid":"good","apiBlockIndex":0,"message":{"id":"Good","content":[{"type":"text","text":"valid"}]}}`,
		]);

		assert(tracker.claudeHistoryRejected(1) && diagnostics.length == 1
			&& diagnostics[0].canFind("message.content") && boundaries.length == 0,
			content ~ " diagnostics=" ~ toJson(diagnostics) ~ " boundaries=" ~ toJson(boundaries));
	}
}

@("Claude mirror deduplicates identical rows and rejects distinct rows sharing a prompt UUID")
unittest
{
	import std.file : write;

	enum uuid = "2f9b69a2-fb3d-4d54-b5ce-169ea80ebfd9";
	enum first = `{"type":"user","uuid":"` ~ uuid ~ `","message":{"role":"user","content":"first"}}`;
	enum second = `{"type":"user","uuid":"` ~ uuid ~ `","message":{"role":"user","content":"second"}}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");

	foreach (split; [false, true])
	foreach (other; [first, second])
	{
		write(path, "");
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		startTestClaudeFeed(tracker, 1, path);
		string[] published, delivered;
		tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
			published ~= boundary.anchor;
		};
		tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) {
			delivered ~= row;
		};
		task.visibleTurnAnchors.registerVisibleTurnAnchor(4, true, false, uuid, uuid, false);
		tracker.noteLiveBoundaryCandidate(1, 4,
			`{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg"}`);
		bool withdrawn;
		tracker.onClaudePromptUuidsBecameAmbiguous = (int, const(string)[] newlyAmbiguous) {
			withdrawn = newlyAmbiguous == [uuid] && published.length > 0;
		};
		if (split)
		{
			write(path, first ~ "\n");
			tracker.ingestMirrorRows(1, [first]);
		}
		write(path, first ~ "\n" ~ other ~ "\n");
		tracker.ingestMirrorRows(1, split ? [other] : [first, other]);
		assert(published == (other == first || split ? [uuid] : []));
		assert(withdrawn == (split && other != first));
		assert(delivered == [first]);
		assert(tracker.claudeHistoryRejected(1) == (other != first));
	}
}

@("Claude ambiguous prompts without a stdout UUID never acquire a later prompt boundary")
unittest
{
	import std.file : write;
	import std.format : format;

	enum first = `{"type":"user","uuid":"shared","message":{"role":"user","content":"first"}}`;
	enum second = `{"type":"user","uuid":"shared","message":{"role":"user","content":"second"}}`;
	enum third = `{"type":"user","uuid":"unique","message":{"role":"user","content":"third"}}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	enum Timing { sameBatch, lateCollision, diskFirst, diskFirstSplit }
	foreach (timing; [Timing.sameBatch, Timing.lateCollision, Timing.diskFirst, Timing.diskFirstSplit])
	foreach (secondIdentity; ["", `,"uuid":"other-id"`])
	{
		auto lateCollision = timing == Timing.lateCollision;
		auto split = lateCollision || timing == Timing.diskFirstSplit;
		auto diskFirst = timing == Timing.diskFirst || timing == Timing.diskFirstSplit;
		write(path, "");
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		startTestClaudeFeed(tracker, 1, path);
		string[] published;
		tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
			published ~= format!"%s:%s"(seq, boundary.anchor);
		};

		// Older stdout echoes may have no native ID. The persisted rows do.
		enum noUuid = `{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg"}`;
		void firstEcho() { tracker.noteLiveBoundaryCandidate(1, 4, noUuid); }
		void secondEcho()
		{
			tracker.noteLiveBoundaryCandidate(1, 8, noUuid[0 .. $ - 1] ~ secondIdentity ~ "}");
		}
		size_t withdrawals, notifications;
		tracker.onClaudePromptUuidsBecameAmbiguous = (int, const(string)[] newlyAmbiguous) {
			assert(newlyAmbiguous == ["shared"]);
			notifications++;
			if (published.length)
				withdrawals++;
		};
		if (!diskFirst)
			firstEcho();
		if (split)
		{
			write(path, first ~ "\n");
			tracker.ingestMirrorRows(1, [first]);
			assert(published == (lateCollision ? ["4:shared"] : []));
		}
		if (!diskFirst)
			secondEcho();
		auto content = first ~ "\n" ~ second ~ "\n" ~ third ~ "\n";
		write(path, content);
		tracker.ingestMirrorRows(1, split ? [second, third] : [first, second, third]);
		assert(tracker.claudeHistoryRejected(1));
		if (diskFirst)
		{
			firstEcho();
			secondEcho();
		}
		auto expected = lateCollision ? ["4:shared"] : [];
		assert(published == expected, format!"Timing %s, second identity %s: unexpected boundaries %s"(timing, secondIdentity, published));
		assert(notifications == 1 && withdrawals == (lateCollision ? 1 : 0));
		tracker.noteLiveBoundaryCandidate(1, 12,
			`{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg","uuid":"unique"}`);
		assert(published == expected, "No later boundary is published after rejection");
	}
}

@("Claude boundary rebuild retains the first canonical row's exact reservation")
unittest
{
	import std.file : write;
	import std.format : format;

	enum first = `{"type":"user","uuid":"canonical","message":{"content":"first"}}`;
	enum second = `{"type":"user","uuid":"ordinary","message":{"content":"second"}}`;
	enum content = first ~ "\n" ~ second ~ "\n";
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, "");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, 1, path);
	tracker.admitClaudeQueueRow = (int tid, string row, int, bool, string uuid) {
		if (row == first)
			tracker.noteQueueCanonicalIdentity(tid, uuid, row, task.history.generation);
		return true;
	};
	string[] published;
	tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
		published ~= format!"%s:%s"(seq, boundary.anchor);
	};

	write(path, content);
	tracker.ingestMirrorRows(1, [first, second]);
	auto rows = tracker.classifyClaudeFileRows(content, path);
	assert(tracker.rebuildClaudeBoundaries(1, tracker.claudeFeeds[1], rows, null));

	tracker.noteLiveBoundaryCandidate(1, 4,
		`{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg"}`);
	assert(published == ["4:ordinary"]);
	tracker.noteLiveBoundaryCandidate(1, 8,
		`{"type":"item/started","item_type":"user_message","uuid":"canonical"}`);
	assert(published == ["4:ordinary", "8:canonical"]);
}

@("Claude prompt ambiguity notifies once across mirror batches and verdict rebuilds")
unittest
{
	import std.file : write;

	enum first = `{"type":"user","uuid":"shared","message":{"role":"user","content":"first"}}`;
	enum second = `{"type":"user","uuid":"shared","message":{"role":"user","content":"second"}}`;
	enum third = `{"type":"user","uuid":"shared","message":{"role":"user","content":"third"}}`;
	enum unrelated = `{"type":"user","uuid":"unique","message":{"role":"user","content":"unrelated"}}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	foreach (resetOnCollision; [false, true])
	{
		write(path, "");
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		startTestClaudeFeed(tracker, 1, path);
		string[] notifications;
		tracker.onClaudePromptUuidsBecameAmbiguous = (int, const(string)[] newlyAmbiguous) {
			notifications ~= newlyAmbiguous;
		};

		string content;
		foreach (i, row; [first, second, third, unrelated])
		{
			content ~= row ~ "\n";
			write(path, content);
			if (i == 1 && resetOnCollision)
			{
				auto rows = tracker.classifyClaudeFileRows(content, path);
				tracker.resetClaudePromptUuids(1, tracker.claudeFeeds[1], rows);
				assert(notifications == ["shared"]);
			}
			tracker.ingestMirrorRows(1, [row]);
			assert(notifications == (i == 0 ? [] : ["shared"]));
			auto rows = tracker.classifyClaudeFileRows(content, path);
			tracker.resetClaudePromptUuids(1, tracker.claudeFeeds[1], rows);
			assert(notifications == (i == 0 ? [] : ["shared"]));
		}
	}
}

@("Claude keeps the newer prompt verdict when an older seed arrives for the same lineage")
unittest
{
	import std.file : write;

	enum first = `{"type":"user","uuid":"shared","message":{"role":"user","content":"first"}}`;
	enum second = `{"type":"user","uuid":"shared","message":{"role":"user","content":"second"}}`;
	enum older = first ~ "\n";
	enum newer = older ~ second ~ "\n";
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, newer);

	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	string[] notifications;
	tracker.onClaudePromptUuidsBecameAmbiguous = (int, const(string)[] newlyAmbiguous) {
		notifications ~= newlyAmbiguous;
	};

	auto rows = tracker.classifyClaudeFileRows(newer, path);
	ClaudeCodeAgent.HistoryPromptUuids newerUuids, olderUuids;
	newerUuids.observe(rows[0]);
	auto becameAmbiguous = newerUuids.observe(rows[1]);
	assert(becameAmbiguous);
	olderUuids.observe(rows[0]);
	auto lineage = task.history.lineage;
	auto stale = tracker.captureClaudePromptSeed(1, path);
	tracker.seedClaudePromptVerdict(1, path, lineage, newer.length, newer.length, newerUuids, ["shared"]);
	assert(notifications == ["shared"]);

	assert(stale.newerVerdict().get.ambiguous("shared"));
	stale.seed(older.length, newer.length, olderUuids, null);
	assert(tracker.claudePromptVerdict(1, path).observedBytes == newer.length);
	auto refreshed = tracker.refreshSettledClaudePromptVerdict(1, path);
	assert(refreshed.ambiguous("shared"));
	assert(notifications == ["shared"], "The older seed caused a duplicate ambiguity notification");
}

@("Claude rejects an ambiguous native UUID in pending, paired, and new stdout echoes")
unittest
{
	import std.file : write;
	import std.path : buildPath;

	enum first = `{"type":"user","uuid":"shared","message":{"content":"first"}}`;
	enum unique = `{"type":"user","uuid":"unique","message":{"content":"unique"}}`;
	enum second = `{"type":"user","uuid":"shared","message":{"content":"second"}}`;
	enum noUuid = `{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg"}`;
	enum sharedEcho = `{"type":"item/started","item_type":"user_message","uuid":"shared"}`;
	enum diagnostic = "Claude live prompt echoed an ambiguous transcript UUID: shared";

	enum Timing { pending, paired, nextEcho }
	foreach (timing; [Timing.pending, Timing.paired, Timing.nextEcho])
	{
		auto scratch = TestDir("jt");
		auto path = buildPath(scratch.path, "history.jsonl");
		// In the next-echo case the first row is already part of replay.
		// Mirroring it again does not register it as a new persisted user.
		write(path, timing == Timing.nextEcho ? first ~ "\n" : "");
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent(), timing == Timing.nextEcho);
		startTestClaudeFeed(tracker, 1, path);
		string[] diagnostics;
		tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
		string[] notifications;
		tracker.onClaudePromptUuidsBecameAmbiguous = (int, const(string)[] uuids) {
			notifications ~= uuids;
		};
		size_t[] published;
		tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary, ulong) {
			published ~= seq;
		};

		if (timing == Timing.pending)
		{
			tracker.noteLiveBoundaryCandidate(1, 4, noUuid);
			tracker.noteLiveBoundaryCandidate(1, 8, noUuid);
			tracker.noteLiveBoundaryCandidate(1, 12, sharedEcho);
		}
		else if (timing == Timing.paired)
		{
			write(path, first ~ "\n" ~ unique ~ "\n");
			tracker.ingestMirrorRows(1, [first]);
			tracker.noteLiveBoundaryCandidate(1, 4, noUuid);
			tracker.ingestMirrorRows(1, [unique]);
			tracker.noteLiveBoundaryCandidate(1, 8, sharedEcho);
			assert(published == [4, 8]);
		}

		write(path, first ~ "\n" ~ unique ~ "\n" ~ second ~ "\n");
		if (timing == Timing.paired)
			tracker.ingestMirrorRows(1, [second]);
		else if (timing == Timing.nextEcho)
		{
			// The mirror reports the ambiguity before stdout echoes the UUID.
			tracker.ingestMirrorRows(1, [first, unique, second]);
			assert(notifications == ["shared"]);
			assert(!tracker.claudeHistoryRejected(1));
			tracker.noteLiveBoundaryCandidate(1, 4, sharedEcho);
		}
		else
			tracker.ingestMirrorRows(1, [first, unique, second]);
		tracker.noteLiveBoundaryCandidate(1, 12, sharedEcho);
		assert(diagnostics == [diagnostic]);
		assert(published == (timing == Timing.paired ? [4, 8] : []));
	}
}

@("Claude transcript feed retains no slice of its read or mirror buffers")
unittest
{
	import std.json : parseJSON;
	import cydo.foundation.testing.ownership : assertDetachedSlices;

	enum tid = 1;
	auto task = TaskData(tid, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.onBoundaryResolved = (int, size_t, HistoryBoundary, ulong) {};
	tracker.onHistoryError = (int, string message) { throw new Exception(message); };
	auto agent = new ClaudeCodeAgent();
	setTestLiveContext(tracker, tid, agent, true);
	auto context = tracker.liveContexts[tid];
	enum path = "ownership.jsonl";

	enum owned = `{"type":"attachment","uuid":"owned","parentUuid":"prompt","timestamp":"2026-01-03T00:00:00.000Z","attachment":{"type":"file"},"rendered":[{"content":"owned context"}]}`;
	enum deferred = `{"type":"attachment","uuid":"deferred","parentUuid":"unknown","timestamp":"2026-01-03T00:00:00.000Z","attachment":{"type":"file"},"rendered":[{"content":"deferred context"}]}`;
	enum prefix =
		`{"type":"user","uuid":"prompt","message":{"content":"hello"}}` ~ "\n"
		~ owned ~ "\n"
		~ `{"type":"assistant","uuid":"use","message":{"id":"msg-use","content":[{"type":"tool_use","id":"tool","name":"Read","input":{"file_path":"file"}}]}}` ~ "\n"
		~ `{"type":"user","uuid":"result","parentUuid":"use","message":{"content":[{"type":"tool_result","tool_use_id":"tool","content":"ok"}]}}` ~ "\n"
		~ `{"type":"system","subtype":"compact_boundary","uuid":"compact"}` ~ "\n"
		~ `{"type":"system","subtype":"unknown"}` ~ "\n";
	enum mirror1 = `{"type":"assistant","uuid":"reply","message":{"id":"msg-reply","content":[{"type":"text","text":"done"}]}}`;
	enum mirror2 = deferred;
	enum malformed = `{"type":"attachment","uuid":"00000000-0000-4000-8000-000000000001","parentUuid":"reply","timestamp":"bogus","attachment":{"type":"hook_success"}}`;
	enum suffix = malformed ~ "\n"
		~ `{"type":"attachment","uuid":"exit-deferred","timestamp":"2026-01-03T00:00:00.000Z","attachment":{"type":"file"},"rendered":[{"content":"exit context"}]}` ~ "\n";

	size_t diagnostics;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[] events) {
		if (row == malformed)
			foreach (event; events)
				if (parseJSON(event.translated)["type"].str == "agent/unrecognized")
					++diagnostics;
	};

	auto attach = prefix.idup;
	auto frame = ("[" ~ mirror1 ~ "," ~ mirror2 ~ "]").idup;
	auto exit = (prefix ~ mirror1 ~ "\n" ~ mirror2 ~ "\n" ~ suffix).idup;
	tracker.admitClaudeQueueRow = (int, string row, int, bool, string uuid) {
		if (uuid == "prompt")
			tracker.noteQueueCanonicalIdentity(tid, uuid, row, task.history.generation);
		return true;
	};

	tracker.attachClaudeFeed(tid, LiveHistoryWatchTarget(context, path), attach,
		tracker.classifyClaudeFileRows(attach, path), agent.inactiveHistoryLines(attach));
	tracker.ingestMirrorRows(tid, [frame[1 .. 1 + mirror1.length], frame[2 + mirror1.length .. $ - 1]]);
	const(void)[][] forbidden = [cast(const(void)[]) attach, cast(const(void)[]) frame, cast(const(void)[]) exit];
	assert(tid in tracker.boundaryState);
	assert(tracker.claudeFeeds[tid].chains.hasDeferredRecords());
	assertDetachedSlices(tracker.claudeFeeds[tid], forbidden);
	assertDetachedBoundaryState(tracker.boundaryState[tid], forbidden);
	tracker.finalReconcileClaudeFeed(tid, HistoryAccess(agent, context.profile, context.sessionId, path),
		exit, exit.length);
	assert(tracker.claudeFeeds[tid].attached);
	assert(diagnostics == 1);
	assert(tracker.claudeFeeds[tid].chains.hasDeferredRecords());
	assertDetachedSlices(tracker.claudeFeeds[tid], forbidden);
	assertDetachedBoundaryState(tracker.boundaryState[tid], forbidden);
}

@("Claude prompt UUID verdict follows a shortened transcript")
unittest
{
	import std.file : write;

	enum prompt = `{"type":"user","uuid":"original","message":{"role":"user","content":"first"}}`;
	enum withdrawn = `{"type":"assistant","uuid":"withdrawn","message":{"id":"msg_withdrawn","role":"assistant","content":[{"type":"text","text":"This longer assistant reply was withdrawn during the automatic retry."}]}}`;
	enum retry = `{"type":"user","uuid":"retry","message":{"role":"user","content":"retry"}}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, "");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, 1, path);

	write(path, prompt ~ "\n" ~ withdrawn ~ "\n");
	tracker.ingestMirrorRows(1, [prompt]);
	write(path, prompt ~ "\n" ~ retry ~ "\n");
	tracker.ingestMirrorRows(1, [retry]);
	assert(!tracker.claudeHistoryRejected(1));
	auto verdict = tracker.claudeFeeds[1].promptUuids;
	assert(verdict.containsUser("original") && verdict.containsUser("retry"));
}

@("Claude prompt ambiguity in the launch baseline is answered from memory")
unittest
{
	import std.file : remove, write;

	enum prior = `{"type":"user","uuid":"prior","message":{"content":"prior"}}`;
	enum first = `{"type":"user","uuid":"shared","message":{"content":"first"}}`;
	enum second = `{"type":"user","uuid":"shared","message":{"content":"second"}}`;
	enum next = `{"type":"user","uuid":"unique","message":{"content":"next"}}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, prior ~ "\n" ~ first ~ "\n" ~ second ~ "\n");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	auto agent = new ClaudeCodeAgent();
	setTestLiveContext(tracker, 1, agent, true);
	// HistoryAccess validates the file before this test removes it.
	auto resolution = TaskHistoryResolution.access(
		HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
	tracker.resolveTaskHistory = (int) => resolution;
	string[] notifications;
	tracker.onClaudePromptUuidsBecameAmbiguous = (int, const(string)[] uuids) {
		notifications ~= uuids;
	};
	string[] published, diagnostics;
	tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
		published ~= boundary.anchor;
	};
	tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
	auto reads = claudePromptVerdictReads;
	startTestClaudeFeed(tracker, 1, path);
	assert(notifications == ["shared"]);
	remove(path);
	assert(tracker.persistedClaudeUserUuids(1).ambiguous("shared"));

	tracker.noteLiveBoundaryCandidate(1, 4,
		`{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg"}`);
	tracker.ingestMirrorRows(1, [next]);
	assert(published == ["unique"]);
	tracker.noteLiveBoundaryCandidate(1, 8,
		`{"type":"item/started","item_type":"user_message","uuid":"shared"}`);
	assert(tracker.claudeHistoryRejected(1));
	assert(diagnostics == ["Claude live prompt echoed an ambiguous transcript UUID: shared"]);
	assert(notifications == ["shared"]);
	assert(claudePromptVerdictReads == reads);
}

@("Claude prompt ambiguity arriving through the mirror is noticed on arrival")
unittest
{
	import std.file : write;

	enum first = `{"type":"user","uuid":"shared","message":{"content":"first"}}`;
	enum second = `{"type":"user","uuid":"shared","message":{"content":"second"}}`;
	enum noUuid = `{"type":"item/started","item_type":"user_message","item_id":"cc-user-msg"}`;
	enum sharedEcho = `{"type":"item/started","item_type":"user_message","uuid":"shared"}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	foreach (echoed; [false, true])
	{
		write(path, "");
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		auto agent = new ClaudeCodeAgent();
		setTestLiveContext(tracker, 1, agent);
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
		string[] notifications;
		tracker.onClaudePromptUuidsBecameAmbiguous = (int, const(string)[] uuids) {
			notifications ~= uuids;
		};
		string[] published, diagnostics;
		tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
			published ~= boundary.anchor;
		};
		tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
		auto reads = claudePromptVerdictReads;
		startTestClaudeFeed(tracker, 1, path);

		write(path, first ~ "\n" ~ second ~ "\n");
		tracker.noteLiveBoundaryCandidate(1, 4, echoed ? sharedEcho : noUuid);
		tracker.ingestMirrorRows(1, [first]);
		assert(published == ["shared"]);
		assert(!tracker.claudeHistoryRejected(1));
		assert(notifications.length == 0);
		auto before = tracker.persistedClaudeUserUuids(1);
		assert(before.containsUser("shared") && !before.ambiguous("shared"));

		tracker.ingestMirrorRows(1, [second]);
		assert(tracker.persistedClaudeUserUuids(1).ambiguous("shared"));
		if (echoed)
		{
			assert(tracker.claudeHistoryRejected(1));
			assert(diagnostics == ["Claude live prompt echoed an ambiguous transcript UUID: shared"]);
		}
		else
			assert(notifications == ["shared"]);
		assert(claudePromptVerdictReads == reads);
	}
}

@("Claude retraction resets the prompt verdict to its prefix and re-observes the rest of its frame")
unittest
{
	import std.array : join;
	import std.file : remove, write;

	enum first = `{"type":"user","uuid":"shared","message":{"content":"first"}}`;
	enum second = `{"type":"user","uuid":"shared","message":{"content":"second"}}`;
	enum prompt = `{"type":"user","uuid":"kept","message":{"content":"kept"}}`;
	enum withdrawn = `{"type":"user","uuid":"withdrawn-prompt","message":{"content":"withdrawn"}}`;
	enum reply = `{"type":"assistant","uuid":"reply","message":{"id":"m1","content":[{"type":"text","text":"withdrawn reply"}]}}`;
	enum retraction = `{"type":"system","subtype":"model_refusal_fallback","uuid":"retraction","retractedMessageUuids":["reply"]}`;
	enum next = `{"type":"user","uuid":"unique","message":{"content":"next"}}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, [first, second].join("\n") ~ "\n");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	auto agent = new ClaudeCodeAgent();
	setTestLiveContext(tracker, 1, agent, true);
	// HistoryAccess validates the file before this test removes it.
	auto resolution = TaskHistoryResolution.access(
		HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
	tracker.resolveTaskHistory = (int) => resolution;
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	auto reads = claudePromptVerdictReads;
	auto retractionReads = claudeRetractionReads;
	startTestClaudeFeed(tracker, 1, path);

	write(path, [first, second, prompt, reply, withdrawn].join("\n") ~ "\n");
	tracker.ingestMirrorRows(1, [prompt, reply, withdrawn]);
	auto before = tracker.persistedClaudeUserUuids(1);
	assert(before.ambiguous("shared") && before.containsUser("withdrawn-prompt"));

	write(path, [first, prompt, retraction, next].join("\n") ~ "\n");
	tracker.ingestMirrorRows(1, [retraction, next]);
	remove(path);
	auto after = tracker.persistedClaudeUserUuids(1);
	assert(after.containsUser("shared") && !after.ambiguous("shared"));
	assert(!after.containsUser("withdrawn-prompt"));
	assert(after.containsUser("kept") && after.containsUser("unique"));
	assert(claudeRetractionReads == retractionReads + 1);
	assert(claudePromptVerdictReads == reads);
}

version (unittest) private void assertClaudeRetractionCopies(bool firstDelivery)
{
	import std.file : append, write;

	enum prior = `{"type":"user","uuid":"prior","message":{"role":"user","content":"prior"}}`;
	enum marker = `{"type":"system","subtype":"model_refusal_fallback","uuid":"retraction","retractedMessageUuids":["withdrawn"]}`;
	enum intervening = `{"type":"user","uuid":"intervening","message":{"role":"user","content":"intervening"}}`;
	enum later = `{"type":"user","uuid":"later","message":{"role":"user","content":"later"}}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, prior ~ "\n" ~ (firstDelivery ? "" : marker ~ "\n"));
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	auto agent = new ClaudeCodeAgent();
	setTestLiveContext(tracker, 1, agent, true);
	tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
		HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	startTestClaudeFeed(tracker, 1, path);
	auto reads = claudeRetractionReads;
	auto expectedReads = reads + (firstDelivery ? 1 : 0);

	append(path, intervening ~ "\n" ~ marker ~ "\n" ~ later ~ "\n" ~ marker ~ "\n");
	tracker.ingestMirrorRows(1, [intervening]);
	assert(tracker.persistedClaudeUserUuids(1).containsUser("intervening"));
	tracker.ingestMirrorRows(1, [marker]);
	auto verdict = tracker.persistedClaudeUserUuids(1);
	assert(verdict.containsUser("prior"));
	assert(verdict.containsUser("intervening"));
	assert(!verdict.containsUser("later"));
	assert(claudeRetractionReads == expectedReads);

	tracker.ingestMirrorRows(1, [later, marker]);
	assert(tracker.persistedClaudeUserUuids(1).containsUser("later"));
	assert(claudeRetractionReads == expectedReads);
	assert(!tracker.claudeHistoryRejected(1));
}

@("Byte-identical Claude retractions keep intervening prompts and exclude later rows")
unittest
{
	assertClaudeRetractionCopies(false);
}

@("First-delivered Claude retraction selects its own copy when the disk holds a later copy")
unittest
{
	assertClaudeRetractionCopies(true);
}

@("A repeated Claude retraction marker after the earlier copy is withdrawn starts no barrier")
unittest
{
	import std.file : append, write;

	enum prior = `{"type":"user","uuid":"prior","message":{"role":"user","content":"prior"}}`;
	enum gone = `{"type":"assistant","uuid":"gone","message":{"id":"m1","content":[{"type":"text","text":"withdrawn reply"}]}}`;
	enum marker = `{"type":"system","subtype":"model_refusal_fallback","uuid":"marker","retractedMessageUuids":["gone"]}`;
	enum withdrawal = `{"type":"system","subtype":"model_refusal_fallback","uuid":"withdrawal","retractedMessageUuids":["marker"]}`;
	enum retained = `{"type":"user","uuid":"retained","message":{"role":"user","content":"retained"}}`;
	enum future = `{"type":"user","uuid":"future","message":{"role":"user","content":"future"}}`;

	enum Scenario { restart, removed, diskAhead }
	foreach (scenario; [Scenario.restart, Scenario.removed, Scenario.diskAhead])
	{
		auto scratch = TestDir("jt");
		auto path = buildPath(scratch.path, "history.jsonl");
		write(path, prior ~ "\n");
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		auto agent = new ClaudeCodeAgent();
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, agent);
		auto profile = tracker.liveContexts[1].profile;
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, profile, "session", path));
		string[] diagnostics;
		tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
		startTestClaudeFeed(tracker, 1, path);
		scope(exit) tracker.stopJsonlWatch(1);

		append(path, gone ~ "\n");
		tracker.ingestMirrorRows(1, [gone]);
		write(path, prior ~ "\n" ~ marker ~ "\n");
		tracker.ingestMirrorRows(1, [marker]);
		assert(diagnostics.length == 0, "setup: first marker rejected");
		assert(tracker.persistedClaudeUserUuids(1).containsUser("prior"));

		if (scenario == Scenario.restart)
		{
			tracker.finalReconcileJsonlIfPresent(1);
			tracker.stopJsonlWatch(1);
			setTestLiveContext(tracker, 1, agent, true);
			startTestClaudeFeed(tracker, 1, path);
		}
		append(path, retained ~ "\n");
		tracker.ingestMirrorRows(1, [retained]);
		assert(tracker.persistedClaudeUserUuids(1).containsUser("retained"));

		if (scenario != Scenario.restart)
		{
			// A later withdrawal deletes the earlier marker but preserves prior and retained.
			write(path, prior ~ "\n" ~ retained ~ "\n" ~ withdrawal ~ "\n");
			tracker.ingestMirrorRows(1, [withdrawal]);
			assert(diagnostics.length == 0, "setup: the withdrawal itself was rejected");
			assert(tracker.persistedClaudeUserUuids(1).containsUser("retained"));
		}

		auto diskAhead = scenario == Scenario.diskAhead;
		append(path, prior ~ "\n" ~ marker ~ "\n" ~ (diskAhead ? future ~ "\n" ~ marker ~ "\n" : ""));
		tracker.ingestMirrorRows(1, [prior]);
		tracker.ingestMirrorRows(1, [marker]);
		auto verdict = tracker.persistedClaudeUserUuids(1);
		assert(diagnostics.length == 0);
		assert(!verdict.ambiguous("prior"));
		assert(verdict.containsUser("retained"));
		assert(!verdict.containsUser("future"));
		if (diskAhead)
		{
			tracker.ingestMirrorRows(1, [future, marker]);
			assert(tracker.persistedClaudeUserUuids(1).containsUser("future"));
		}
	}
}

@("A repeated Claude retraction marker keeps rows received between the copies in boundary state")
unittest
{
	import std.file : write;

	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"original prompt"}}`;
	enum first = `{"type":"assistant","uuid":"a1","parentUuid":"prompt","apiBlockIndex":0,"message":{"id":"m1","content":[{"type":"text","text":"first reply"}]}}`;
	enum second = `{"type":"assistant","uuid":"a2","parentUuid":"a1","apiBlockIndex":0,"message":{"id":"m2","content":[{"type":"text","text":"second reply"}]}}`;
	enum marker = `{"type":"system","subtype":"model_refusal_fallback","uuid":"marker","retractedMessageUuids":["withdrawn"]}`;
	enum stop = `{"type":"turn/stop","uuid":"m2","api_block_count":1}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, "");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	startTestClaudeFeed(tracker, 1, path);

	HistoryBoundary[] resolved;
	tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
		resolved ~= boundary;
	};
	auto reads = claudeRetractionReads;
	write(path, prompt ~ "\n" ~ first ~ "\n" ~ marker ~ "\n" ~ second ~ "\n" ~ marker ~ "\n");
	tracker.ingestMirrorRows(1, [prompt, first, marker, second]);
	tracker.ingestMirrorRows(1, [marker]);
	tracker.noteLiveBoundaryCandidate(1, 4, stop);
	assert(resolved.length == 1);
	assert(resolved[0].kind == HistoryBoundaryKind.agent_turn && resolved[0].anchor == "m2");
	assert(claudeRetractionReads == reads + 1);
}

@("Claude native-undo reseed replaces the prompt verdict with the marker prefix")
unittest
{
	import std.file : remove, write;

	enum first = `{"type":"user","uuid":"shared","message":{"content":"first"}}`;
	enum second = `{"type":"user","uuid":"shared","message":{"content":"second"}}`;
	enum removed = `{"type":"user","uuid":"removed","message":{"content":"removed"}}`;
	enum marker = `{"type":"last-prompt","leafUuid":null,"cutUuid":"shared","rewound":true}`;
	enum prefix = first ~ "\n" ~ second ~ "\n" ~ marker ~ "\n";
	enum next = `{"type":"user","uuid":"unique","message":{"content":"next"}}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, "");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	auto agent = new ClaudeCodeAgent();
	setTestLiveContext(tracker, 1, agent);
	// HistoryAccess validates the file before this test removes it.
	auto resolution = TaskHistoryResolution.access(
		HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
	tracker.resolveTaskHistory = (int) => resolution;
	tracker.resolveLiveHistoryWatch = (int) => LiveHistoryWatchResolution.target(
		LiveHistoryWatchTarget(tracker.liveContexts[1], path));
	string[] notifications;
	tracker.onClaudePromptUuidsBecameAmbiguous = (int, const(string)[] uuids) {
		notifications ~= uuids;
	};
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	auto reads = claudePromptVerdictReads;
	startTestClaudeFeed(tracker, 1, path);

	write(path, first ~ "\n" ~ removed ~ "\n");
	tracker.ingestMirrorRows(1, [first, removed]);
	assert(tracker.persistedClaudeUserUuids(1).containsUser("removed"));
	remove(path);
	task.history.reset(Watermark.atBytes(prefix.length));
	tracker.invalidateLineage(1);
	tracker.attachClaudeRewindPrefix(1, prefix);

	auto reseeded = tracker.persistedClaudeUserUuids(1);
	assert(reseeded.ambiguous("shared") && !reseeded.containsUser("removed"));
	assert(notifications == ["shared"]);
	tracker.ingestMirrorRows(1, [next]);
	assert(tracker.persistedClaudeUserUuids(1).containsUser("unique"));
	assert(claudePromptVerdictReads == reads);
}

@("A Claude feed start drops the settled prompt verdict")
unittest
{
	import std.file : write;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum first = `{"type":"user","uuid":"original","message":{"content":"a long original prompt"}}` ~ "\n";
	enum replacement = `{"type":"user","uuid":"new","message":{"content":"short"}}` ~ "\n";
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, first);
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	auto agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	tracker.resolveTaskHistory = (int) =>
		TaskHistoryResolution.access(HistoryAccess(agent, profile, "session", path));
	tracker.seedClaudePromptVerdict(1, path, task.history.lineage, first.length, first.length,
		ClaudeCodeAgent.historyPromptUuids(first));
	assert(tracker.persistedClaudeUserUuids(1).containsUser("original"));

	setTestLiveContext(tracker, 1, agent, true);
	startTestClaudeFeed(tracker, 1, path);
	write(path, replacement);
	tracker.stopJsonlWatch(1);

	auto reads = claudePromptVerdictReads;
	auto verdict = tracker.persistedClaudeUserUuids(1);
	assert(verdict.containsUser("new") && !verdict.containsUser("original"));
	assert(claudePromptVerdictReads == reads + 1);
}

@("Replay while Claude owns the transcript stores no settled offsets")
unittest
{
	enum first = `{"type":"user","uuid":"shared","message":{"content":"first"}}`;
	enum second = `{"type":"user","uuid":"shared","message":{"content":"second"}}`;
	enum content = first ~ "\n" ~ second ~ "\n";
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	string[] notifications;
	tracker.onClaudePromptUuidsBecameAmbiguous = (int, const(string)[] uuids) {
		notifications ~= uuids;
	};

	tracker.seedClaudePromptVerdict(1, "history.jsonl", task.history.lineage, content.length,
		content.length, ClaudeCodeAgent.historyPromptUuids(content), ["shared"]);
	assert(notifications == ["shared"]);
	assert(tracker.claudePromptVerdicts.length == 0);
}

@("A rejected Claude history still checks rewrites while its process owns the transcript")
unittest
{
	import std.file : write;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum first = `{"type":"user","uuid":"p1","message":{"content":"first"}}`;
	enum second = `{"type":"user","uuid":"p2","message":{"content":"second"}}`;
	enum withdrawn = `{"type":"assistant","uuid":"withdrawn","message":{"id":"msg-withdrawn","content":[{"type":"text","text":"A withdrawn reply longer than the replacement prompt."}]}}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	auto agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	auto context = LiveHistoryContext(agent, profile, "session", false);
	tracker.resolveTaskHistory = (int) =>
		TaskHistoryResolution.access(HistoryAccess(agent, profile, "session", path));
	tracker.resolveLiveHistoryWatch = (int) =>
		LiveHistoryWatchResolution.target(LiveHistoryWatchTarget(context, path));

	assert(tracker.latchClaudeHistoryRejection(1));
	tracker.startClaudeFeed(1, ClaudeLaunchBaseline.read(path));
	scope(exit) tracker.stopJsonlWatch(1);
	write(path, first ~ "\n" ~ withdrawn ~ "\n");
	assert(tracker.persistedClaudeUserUuids(1).containsUser("p1"));
	write(path, first ~ "\n" ~ second ~ "\n");
	auto verdict = tracker.persistedClaudeUserUuids(1);
	assert(verdict.containsUser("p1") && verdict.containsUser("p2"));
}

@("A rejected Claude history still finds user UUIDs appended to its attached transcript")
unittest
{
	import std.file : append, write;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum first = `{"type":"user","uuid":"p1","message":{"content":"first"}}`;
	enum newUuid = "p2";
	enum second = `{"type":"user","uuid":"` ~ newUuid ~ `","message":{"content":"second"}}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, first ~ "\n");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	auto agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	tracker.resolveTaskHistory = (int) =>
		TaskHistoryResolution.access(HistoryAccess(agent, profile, "session", path));
	setTestLiveContext(tracker, 1, agent, true);
	startTestClaudeFeed(tracker, 1, path);
	scope(exit) tracker.stopJsonlWatch(1);
	assert(tracker.claudeFeeds[1].attached);
	assert(tracker.latchClaudeHistoryRejection(1));

	append(path, second ~ "\n");
	tracker.ingestMirrorRows(1, [second]);
	assert(!tracker.claudeFeeds[1].promptUuids.containsUser(newUuid));
	assert(tracker.persistedClaudeUserUuids(1).containsUser(newUuid));
}

@("Claude settles its prompt UUID verdict at exit without rereading")
unittest
{
	import std.file : append, write;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	enum first = `{"type":"user","uuid":"p1","message":{"content":"first"}}`;
	enum second = `{"type":"user","uuid":"p2","message":{"content":"second"}}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	write(path, "");
	TaskData task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	auto agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	tracker.resolveTaskHistory = (int) =>
		TaskHistoryResolution.access(HistoryAccess(agent, profile, "session", path));
	setTestLiveContext(tracker, 1, agent);
	startTestClaudeFeed(tracker, 1, path);
	write(path, first ~ "\n");
	tracker.ingestMirrorRows(1, [first]);

	tracker.finalReconcileJsonlIfPresent(1);
	tracker.stopJsonlWatch(1);
	auto reads = claudePromptVerdictReads;
	auto classifications = ClaudeCodeAgent.historyRowClassifications;
	assert(tracker.persistedClaudeUserUuids(1).containsUser("p1"));
	assert(claudePromptVerdictReads == reads);
	assert(ClaudeCodeAgent.historyRowClassifications == classifications);

	append(path, second ~ "\n");
	auto verdict = tracker.persistedClaudeUserUuids(1);
	assert(verdict.containsUser("p1") && verdict.containsUser("p2"));
	assert(claudePromptVerdictReads == reads + 1);
	assert(ClaudeCodeAgent.historyRowClassifications == classifications + 1);
}

@("Claude retraction verdict stops at its row")
unittest
{
	import std.file : append, write;
	import std.array : join;

	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"hello"}}`;
	enum firstReply = `{"type":"assistant","uuid":"first","parentUuid":"prompt","message":{"id":"m1","content":[{"type":"text","text":"first reply"}]}}`;
	enum firstRetraction = `{"type":"system","subtype":"model_refusal_fallback","uuid":"retract-first","retractedMessageUuids":["first"]}`;
	enum secondReply = `{"type":"assistant","uuid":"second","parentUuid":"prompt","message":{"id":"m2","content":[{"type":"text","text":"second reply"}]}}`;
	enum before = `{"type":"attachment","uuid":"before","parentUuid":"second","timestamp":"2026-01-03T00:00:00.000Z","attachment":{"type":"file"},"rendered":[{"content":"before retraction"}]}`;
	enum cut = `{"type":"user","uuid":"cut","parentUuid":"prompt","message":{"content":"undo this prompt"}}`;
	enum laterRewind = `{"type":"last-prompt","rewound":true,"leafUuid":"prompt","cutUuid":"cut"}`;
	enum secondRetraction = `{"type":"system","subtype":"model_refusal_fallback","uuid":"retract-second","retractedMessageUuids":["second"]}`;
	enum after = `{"type":"attachment","uuid":"after","parentUuid":"second","timestamp":"2026-01-03T00:00:00.000Z","attachment":{"type":"file"},"rendered":[{"content":"after retraction"}]}`;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, 1, path);
	string[] delivered, contextRows;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[] events) {
		delivered ~= row;
		if (events.length)
			contextRows ~= row;
	};

	auto reads = claudeRetractionReads;
	write(path, [prompt, firstReply].join("\n") ~ "\n");
	tracker.ingestMirrorRows(1, [prompt, firstReply]);
	// The disk is ahead of stdout. The later rewind marks the retraction
	// rows inactive, but that verdict cannot apply until its own barrier.
	auto disk = [prompt, firstRetraction, before, secondRetraction, cut, laterRewind].join("\n") ~ "\n";
	assert(2 in tracker.liveContexts[1].agent.inactiveHistoryLines(disk));
	write(path, disk);
	tracker.ingestMirrorRows(1, [firstRetraction]);
	tracker.ingestMirrorRows(1, [secondReply, before]);
	assert(delivered == [prompt, firstReply, firstRetraction, secondReply, before]);
	assert(contextRows == [before]);
	assert(claudeRetractionReads == reads + 1);

	tracker.ingestMirrorRows(1, [secondRetraction]);
	append(path, after ~ "\n");
	tracker.ingestMirrorRows(1, [after]);
	assert(delivered[$ - 2 .. $] == [secondRetraction, after]);
	assert(contextRows == [before]);
	assert(claudeRetractionReads == reads + 2);
}

@("Claude retraction in the frame of its retracted row")
unittest
{
	import std.file : write;
	import std.array : join;

	enum assistant = `{"type":"assistant","uuid":"reply","message":{"id":"m1","content":[{"type":"text","text":"withdrawn reply"}]}}`;
	enum retraction = `{"type":"system","subtype":"model_refusal_fallback","uuid":"retraction","retractedMessageUuids":["reply"]}`;
	enum user = `{"type":"user","uuid":"prompt","message":{"content":"next prompt"}}`;
	enum replyContext = `{"type":"attachment","uuid":"reply-context","parentUuid":"reply","timestamp":"2026-01-03T00:00:00.000Z","attachment":{"type":"file"},"rendered":[{"content":"withdrawn reply context"}]}`;
	enum userContext = `{"type":"attachment","uuid":"user-context","parentUuid":"prompt","timestamp":"2026-01-03T00:00:00.000Z","attachment":{"type":"file"},"rendered":[{"content":"next prompt context"}]}`;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, 1, path);
	string[] delivered, contextRows;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[] events) {
		delivered ~= row;
		if (events.length)
			contextRows ~= row;
	};

	// The assistant was mirrored before Claude removed it from the file.
	write(path, [retraction, user, replyContext, userContext].join("\n") ~ "\n");
	tracker.ingestMirrorRows(1, [assistant, retraction, user]);
	assert(delivered == [assistant, retraction, user]);

	tracker.ingestMirrorRows(1, [replyContext, userContext]);
	assert(contextRows == [userContext]);
}

@("Claude retraction row missing from its transcript rejects the history")
unittest
{
	import std.file : write;

	enum diskRow = `{"type":"system","subtype":"model_refusal_fallback","uuid":"retraction","retractedMessageUuids":["reply"]}`;
	enum mirrorRow = `{ "type":"system","subtype":"model_refusal_fallback","uuid":"retraction","retractedMessageUuids":["reply"]}`;
	enum later = `{"type":"cost-state"}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, 1, path);
	string[] errors, delivered;
	tracker.onHistoryError = (int, string body) { errors ~= body; };
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { delivered ~= row; };

	write(path, diskRow ~ "\n" ~ later ~ "\n");
	tracker.ingestMirrorRows(1, [mirrorRow, later]);
	assert(errors == ["Claude retraction row is missing from its transcript"]);
	assert(delivered.length == 0);
}

@("Ordinary and prompt-bearing Claude frames read no file")
unittest
{
	enum queue = `{"type":"queue-operation","operation":"enqueue","content":"queued"}`;
	enum cost = `{"type":"cost-state"}`;
	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"hello"}}`;
	enum toolResult = `{"type":"user","uuid":"result","message":{"content":[{"type":"tool_result","tool_use_id":"tool","content":"ok"}]}}`;
	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, 1);
	size_t delivered;
	tracker.onClaudeTranscriptRow = (int, string, TranslatedEvent[]) { ++delivered; };
	auto promptReads = claudePromptVerdictReads;
	auto retractionReads = claudeRetractionReads;

	foreach (_; 0 .. 10)
		tracker.ingestMirrorRows(1, [queue, cost]);
	tracker.ingestMirrorRows(1, [prompt]);
	tracker.ingestMirrorRows(1, [toolResult]);

	assert(delivered == 22);
	assert(tracker.claudeFeeds[1].promptUuids.containsUser("result"));
	assert(claudePromptVerdictReads == promptReads);
	assert(claudeRetractionReads == retractionReads);
}

@("Claude pairs a turn stop after retraction only if its assistant row remains on disk")
unittest
{
	import std.file : write;

	enum prompt = `{"type":"user","uuid":"prompt","message":{"content":"original prompt"}}`;
	enum withdrawn = `{"type":"assistant","uuid":"withdrawn","parentUuid":"prompt","apiBlockIndex":0,"message":{"id":"m1","content":[{"type":"text","text":"withdrawn reply"}]}}`;
	enum retry = `{"type":"user","uuid":"retry","parentUuid":"withdrawn","isMeta":true,"retractedMessageUuids":["withdrawn"],"message":{"content":"Retry the tool call."}}`;
	enum stop = `{"type":"turn/stop","uuid":"m1","api_block_count":1}`;
	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	foreach (removed; [false, true])
	{
		write(path, "");
		TaskData task = TaskData(1, "", "");
		task.history.reset(Watermark.none());
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent());
		startTestClaudeFeed(tracker, 1, path);

		HistoryBoundary[] resolved;
		tracker.onBoundaryResolved = (int, size_t, HistoryBoundary boundary, ulong) {
			resolved ~= boundary;
		};
		write(path, prompt ~ "\n" ~ withdrawn ~ "\n");
		tracker.ingestMirrorRows(1, [prompt, withdrawn]);
		assert(resolved.length == 0);

		write(path, prompt ~ "\n" ~ (removed ? "" : withdrawn ~ "\n") ~ retry ~ "\n");
		tracker.ingestMirrorRows(1, [retry]);
		tracker.noteLiveBoundaryCandidate(1, 4, stop);
		assert(!tracker.claudeHistoryRejected(1));
		assert(resolved.length == (removed ? 0 : 1));
		if (!removed)
			assert(resolved[0].kind == HistoryBoundaryKind.agent_turn && resolved[0].anchor == "m1");
	}
}

@("Malformed Claude transcript attachments leave the native submission pending")
unittest
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum tid = 1;
	enum uuid = "00000000-0000-4000-8000-000000000001";
	TaskData task = TaskData(tid, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, tid, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, tid);
	task.reserveNativeSubmission(uuid, true, task.history.generation, "nonce");

	enum attachment = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"`
		~ uuid ~ `"}}`;
	foreach (line; ["", `"attachment"`, attachment ~ " garbage"])
	{
		// The mirror can filter malformed rows before they reach admission.
		tracker.admitClaudeQueueRowForTask(tid, line, 1, false, null);
		assert(task.nativeSubmission(uuid).tailState == SubmissionTailState.pending, line);
	}

	assert(tracker.admitClaudeQueueRowForTask(tid, attachment, 2, false, null));
	assert(task.nativeSubmission(uuid).tailState == SubmissionTailState.absorbed);
}

@("Malformed Claude mirror rows use a partially parsed UUID only for diagnostics")
unittest
{
	import std.algorithm : canFind;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	enum tid = 1;
	enum uuid = "00000000-0000-4000-8000-000000000001";
	enum escapedUuid = `\u0030` ~ uuid[1 .. $];
	TaskData task = TaskData(tid, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, tid, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, tid);
	task.reserveNativeSubmission(uuid, true, task.history.generation, "nonce");

	string[] diagnostics;
	tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
	assert(tracker.admitClaudeQueueRowForTask(tid,
		`{"type":"user","uuid":"00000000-0000-4000-8000-000000000002"} trailing`, 1, false, null));
	assert(diagnostics.length == 0);

	foreach (spelling; [uuid, escapedUuid])
	{
		assert(!tracker.admitClaudeQueueRowForTask(tid,
			`{"type":"user","uuid":"` ~ spelling ~ `"} []`, 2, false, null));
		assert(task.nativeSubmission(uuid).tailState == SubmissionTailState.pending);
		assert(diagnostics.length == 1, "expected exactly one diagnostic in this generation");
		assert(diagnostics[0].canFind("Live mirror row " ~ uuid ~ ": "));
	}

	tracker.stopJsonlWatch(tid);
	task.history.reset(Watermark.none());
	task.clearSubmissionCorrelationState();
	setTestLiveContext(tracker, tid, new ClaudeCodeAgent());
	startTestClaudeFeed(tracker, tid);
	task.reserveNativeSubmission(uuid, true, task.history.generation, "new-nonce");

	assert(!tracker.admitClaudeQueueRowForTask(tid,
		`{"type":"user","uuid":"` ~ escapedUuid ~ `"} []`, 2, false, null));
	assert(task.nativeSubmission(uuid).tailState == SubmissionTailState.pending);
	assert(diagnostics.length == 2, "expected a new diagnostic after resetting history");
	assert(diagnostics[1].canFind("Live mirror row " ~ uuid ~ ": "));
}

@("Copilot correction rows are excluded from history boundary candidates")
unittest
{
	import cydo.protocol : ItemStartedEvent, TurnResultEvent;
	import std.conv : to;
	import cydo.foundation.json : jsonParse, toJson;
	import cydo.agent.drivers.copilot : CopilotAgent;
	import cydo.foundation.system.known_messages : KnownSystemMessageKind, wrapKnownSystemMessage;

	auto agent = new CopilotAgent;
	agent.setSystemKeyword("VERIFY");
	auto replay = agent.createHistoryReplay();
	JsonlTracker tracker;
	setTestLiveContext(tracker, 1, agent);
	tracker.historyGeneration = (int) => 0;

	auto framed = wrapKnownSystemMessage("SYSTEM",
		KnownSystemMessageKind.abortedToolCallCorrection, "The Bash call was interrupted.");
	auto correction = toJson(["content": framed]);
	auto ordinary = toJson(["content": framed, "messageId": "native-prompt"]);
	auto legacy = toJson(["content": "continue"]);
	foreach (index, data; [correction, ordinary, legacy])
	{
		auto id = "row-" ~ to!string(index);
		auto journal = `{"type":"user.message","id":` ~ toJson(id) ~ `,"data":` ~ data ~ "}";
		auto row = replay.translateHistoryLine(journal, cast(int) index + 1);
		assert(row.length == (index == 2 ? 2 : 1));
		if (index == 2)
			assert(jsonParse!TurnResultEvent(row[0].translated).type == "turn/result");
		tracker.noteLiveBoundaryCandidate(1, index + 1, row[$ - 1].translated);
		assert(1 !in tracker.boundaryState);
		auto item = jsonParse!ItemStartedEvent(row[$ - 1].translated);
		assert((item.history_boundary.anchor == id) == (index != 0));
	}
}

version (unittest)
{
	package(cydo) enum legacyResumeRows = [
		`{"type":"user","uuid":"inspect","version":"2.1.23","timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"Inspect the sample"}}`,
		`{"type":"assistant","uuid":"read","parentUuid":"inspect","version":"2.1.23","requestId":"req-inspect","timestamp":"2026-01-01T00:00:01.000Z","message":{"role":"assistant","id":"msg-inspect","content":[{"type":"text","text":"I will read the sample."},{"type":"tool_use","id":"tool-read","name":"Read","input":{"path":"sample.txt"}}]}}`,
		`{"type":"user","uuid":"result","parentUuid":"read","version":"2.1.23","timestamp":"2026-01-01T00:00:02.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tool-read","content":"blue"}]}}`,
		`{"type":"assistant","uuid":"summary","parentUuid":"result","version":"2.1.23","requestId":"req-summary","timestamp":"2026-01-01T00:00:03.000Z","message":{"role":"assistant","id":"msg-summary","content":[{"type":"text","text":"The sample is blue."}]}}`,
		`{"type":"user","uuid":"followup","parentUuid":"summary","version":"2.1.23","timestamp":"2026-01-01T00:00:04.000Z","message":{"role":"user","content":"Summarize the result"}}`,
		`{"type":"assistant","uuid":"copy-read","parentUuid":"followup","version":"2.1.23","requestId":"req-inspect","timestamp":"2026-01-01T00:00:01.000Z","message":{"role":"assistant","id":"msg-inspect","content":[{"input":{"path":"sample.txt"},"name":"Read","id":"tool-read","type":"tool_use"}]}}`,
		`{"type":"user","uuid":"copy-result","parentUuid":"copy-read","version":"2.1.23","timestamp":"2026-01-01T00:00:02.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tool-read","content":"blue"}]}}`,
		`{"type":"user","uuid":"copy-followup","parentUuid":"copy-result","version":"2.1.23","timestamp":"2026-01-01T00:00:04.000Z","message":{"role":"user","content":[{"type":"text","text":"Summarize the result"}]}}`,
	];
	package(cydo) enum legacyResumePrefixLength = 5;
	package(cydo) enum legacyResumeContinuation =
		`{"type":"assistant","uuid":"followup-reply","parentUuid":"copy-followup","version":"2.1.23","requestId":"req-followup","timestamp":"2026-01-01T00:00:05.000Z","message":{"role":"assistant","id":"msg-followup","content":[{"type":"text","text":"Result: blue."}]}}`;
}

@("Claude tracker attaches through legacy copies on disk and ingests a continued turn")
unittest
{
	import std.array : join;
	import std.file : append, write;

	auto scratch = TestDir("jt");
	auto path = buildPath(scratch.path, "history.jsonl");
	auto baseline = legacyResumeRows.join("\n") ~ "\n";
	write(path, baseline);

	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.atBytes(baseline.length));
	auto agent = new ClaudeCodeAgent;
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, agent, true);
	tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
		HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
	tracker.onHistoryError = (int, string body) { assert(false, body); };
	string[] received;
	tracker.onClaudeTranscriptRow = (int, string row, TranslatedEvent[]) { received ~= row; };
	startTestClaudeFeed(tracker, 1, path);

	append(path, legacyResumeContinuation ~ "\n");
	tracker.ingestMirrorRows(1, [legacyResumeContinuation]);
	assert(received == [legacyResumeContinuation]);
}

version (unittest)
private enum legacyClaudeTrackerRows = [
	`{"type":"user","uuid":"root","message":{"content":"Prompt"}}`,
	`{"type":"assistant","uuid":"X1","parentUuid":"root","message":{"id":"X","content":[{"type":"text","text":"X start"}]}}`,
	`{"type":"assistant","uuid":"Y1","parentUuid":"root","message":{"id":"Y","content":[{"type":"text","text":"Y start"}]}}`,
	`{"type":"assistant","uuid":"X2","parentUuid":"X1","message":{"id":"X","content":[{"type":"text","text":"X end"}]}}`,
	`{"type":"assistant","uuid":"Y2","parentUuid":"Y1","message":{"id":"Y","content":[{"type":"text","text":"Y end"}]}}`,
];

@("Claude tracker attaches a legacy transcript with lineage-proven reentry and publishes later replies")
unittest
{
	import cydo.domain.storage.persistence : LoadedHistory;
	import std.array : join;
	import std.file : write;

	auto dir = TestDir("jt");
	auto path = buildPath(dir.path, "history.jsonl");
	auto prefix = legacyClaudeTrackerRows.join("\n") ~ "\n";
	enum prompt = `{"type":"user","uuid":"next","parentUuid":"Y2","message":{"role":"user","content":"Next prompt"}}`;
	enum head = `{"type":"assistant","uuid":"Z1","parentUuid":"next","apiBlockIndex":0,"message":{"id":"Z","content":[{"type":"text","text":"First block"}]}}`;
	enum tail = `{"type":"assistant","uuid":"Z2","parentUuid":"Z1","apiBlockIndex":1,"message":{"id":"Z","content":[{"type":"text","text":"Second block"}]}}`;

	foreach (mirror; [true, false])
	{
		write(path, prefix);
		auto task = TaskData(1, "", "");
		task.history.reset(Watermark.atBytes(prefix.length));
		task.history.load((ulong) => LoadedHistory.init);
		auto agent = new ClaudeCodeAgent;
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, agent, true);
		tracker.resolveTaskHistory = (int) => TaskHistoryResolution.access(
			HistoryAccess(agent, tracker.liveContexts[1].profile, "session", path));
		string[] published, diagnostics;
		tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
		tracker.onBoundaryResolved = (int, size_t seq, HistoryBoundary boundary, ulong) {
			assert(seq == 7 && boundary.kind == HistoryBoundaryKind.agent_turn);
			published ~= boundary.anchor;
		};
		startTestClaudeFeed(tracker, 1, path);
		assert(diagnostics.length == 0 && published.length == 0);

		tracker.noteLiveBoundaryCandidate(1, 7, `{"type":"turn/stop","uuid":"Z","api_block_count":2}`);
		void append(string[] rows)
		{
			File(path, "a").write(rows.join("\n") ~ "\n");
			if (mirror)
				tracker.ingestMirrorRows(1, rows);
			else
				tracker.finalReconcileJsonlIfPresent(1);
		}
		append([prompt, head]);
		assert(diagnostics.length == 0 && published.length == 0);
		append([tail]);
		assert(diagnostics.length == 0 && published == ["Z"]);
	}
}

@("Claude tracker rejects reentry without a lineage proof on attach")
unittest
{
	import std.array : join, replace;
	import std.file : write;

	auto dir = TestDir("jt");
	auto path = buildPath(dir.path, "history.jsonl");
	auto rows = legacyClaudeTrackerRows[0 .. 4].dup;
	rows[2] = rows[2].replace(`"parentUuid":"root"`, `"parentUuid":"X1"`);
	rows[3] = rows[3].replace(`"parentUuid":"X1"`, `"parentUuid":"Y1"`);
	auto content = rows.join("\n") ~ "\n";
	write(path, content);

	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.atBytes(content.length));
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent, true);
	string[] diagnostics;
	tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
	startTestClaudeFeed(tracker, 1, path);
	assert(diagnostics == ["Claude API message records must be contiguous among boundaries [line 4, field message.id]"]);
}

@("Claude tracker rebuild ignores unrelated forward references and rejects malformed rows")
unittest
{
	import std.array : join;
	import std.file : write;

	auto dir = TestDir("jt");
	auto path = buildPath(dir.path, "history.jsonl");
	enum forwardReference = `{"type":"progress","uuid":"P","parentUuid":"X2"}`;
	enum malformed = `{"type":"assistant","uuid":"F1","parentUuid":"root","apiBlockIndex":null,"message":{"id":"foreign","content":[{"type":"text","text":"malformed"}]}}`;
	auto validRows = legacyClaudeTrackerRows[0 .. 3] ~ [forwardReference] ~ legacyClaudeTrackerRows[3 .. $];
	auto invalidRows = legacyClaudeTrackerRows[0 .. 4] ~ [malformed] ~ legacyClaudeTrackerRows[4 .. $];
	foreach (rows; [validRows, invalidRows])
	{
		auto content = rows.join("\n") ~ "\n";
		write(path, content);
		auto task = TaskData(1, "", "");
		task.history.reset(Watermark.atBytes(content.length));
		JsonlTracker tracker;
		tracker.getTask = (int) => &task;
		tracker.historyGeneration = (int) => task.history.generation;
		setTestLiveContext(tracker, 1, new ClaudeCodeAgent, true);
		string[] diagnostics;
		tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
		startTestClaudeFeed(tracker, 1, path);
		assert(diagnostics == (rows == validRows ? []
			: ["Claude history row has an undecodable classification field [line 5, field apiBlockIndex]"]));
	}
}

@("Claude incremental tracker rejects legacy reentry even with linked parents")
unittest
{
	auto task = TaskData(1, "", "");
	task.history.reset(Watermark.none());
	JsonlTracker tracker;
	tracker.getTask = (int) => &task;
	tracker.historyGeneration = (int) => task.history.generation;
	setTestLiveContext(tracker, 1, new ClaudeCodeAgent);
	string[] diagnostics;
	tracker.onHistoryError = (int, string body) { diagnostics ~= body; };
	startTestClaudeFeed(tracker, 1);
	tracker.ingestMirrorRows(1, legacyClaudeTrackerRows[0 .. 3]);
	assert(diagnostics.length == 0);
	tracker.ingestMirrorRows(1, legacyClaudeTrackerRows[3 .. 4]);
	assert(diagnostics == ["Claude API message records must be contiguous among boundaries [field message.id]"]);
}
