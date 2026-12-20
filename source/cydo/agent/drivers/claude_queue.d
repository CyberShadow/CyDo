/// Interpretation of the queue records Claude Code writes to its session file.
///
/// Claude records receipt as a `queue-operation` `enqueue` row. It can
/// omit content for a block-array or plain-text prompt, or record submitted
/// text for an interactive block prompt. What became of the message is
/// recorded later, in one of these shapes:
///
/// - consumed as a turn opener: one dequeue per send, followed by the
///   echoed `user` row, possibly after a synthetic assistant row. A merged
///   echo in existing history lists the other members in `mergedSendUuids`.
///   Claude only writes those members for unflagged queued prompts. CyDo
///   now submits ordinary prompts with `text_not_typed`, so this path is
///   needed only to read existing or imported histories. The queue is
/// priority-ordered; a single
///   echo's text identifies it. A peer or matching meta delivery can echo too;
/// - absorbed mid-turn as steering (≥2.1.250): a `remove` row with reason
///   `absorbed_mid_turn` and the message text, linked by command UUID to a
///   `queued_command` attachment;
/// - popped back to the prompt editor: a popAll or popOne with the enqueue's content evidence;
/// - withdrawn before consumption (`cancel_async_message`, ≥2.1.250): an
///   anonymous `dequeue` row with no echo. It names neither the message nor
///   its text, and need not target the front of the queue.
///
/// Older CLIs wrote reason-less `remove` rows for messages taken off the
/// queue unconsumed, and classified mid-turn consumption only by assistant
/// output following a `dequeue` with no echo.
///
/// Outcomes are decided in two steps.
///
/// First, the rows yield *claims*, each needing one enqueue recorded before
/// it:
/// - each consumed send, which is one of the dequeues an echo consumes;
/// - each steering remove, which can match the enqueue's exact text or,
///   with a linked block-array or plain-text attachment, an enqueue with
///   omitted content;
/// - each `popAll`/`popOne` row, which matches the entry it returned to the
///   prompt editor by exact text or omitted content;
/// - each withdrawal, which is any other dequeue of a run;
/// - each legacy record.
///
/// A run of dequeues stays open across enqueues and synthetic assistant rows.
/// An echo consumes the last k unconsumed dequeues of its run, where k = 1 +
/// `mergedSendUuids.length`. Missing dequeue evidence for a merge is
/// a history error because replay cannot safely recover its member linkage.
///
/// The first user row after a dequeue is its echo by position, even if it was
/// edited. That row can be a canonical prompt, or an `isMeta` delivery (a
/// peer hand-back, or a row with an enqueued message's text). After a real
/// assistant row, or after an earlier echo of the same run, a user row is an
/// echo only when corroborated: it must carry a merge link, be a meta
/// delivery, or repeat an enqueued message's text.
///
/// Several things show that a pending send was not consumed:
/// - Output of the prior turn can be written between a dequeue and its echo.
/// - Older CLIs consumed dequeued messages mid-turn.
/// - Older CLIs also delivered a batch as consecutive rows.
///
/// So an uncorroborated row closes the run without being its echo. A real
/// assistant row also closes a run once that run has consumed a send. A
/// remove, a pop, or EOF closes it too.
///
/// Second, claims are matched to distinct enqueues. Maximize the number
/// of first-tier matches, then minimize linked-text omission. Exact evidence
/// and linked-block omission are first tier for steering and pops. A
/// text-preferring echo counts only exact evidence. Other claims count any
/// eligible enqueue as first tier. Hop-chain alternates and mismatched
/// echoes are second tier, ahead of the linked-text omission tier.
/// Break ties by each claim's evidence tier and enqueue age, considering
/// claims in deadline order with withdrawals last. Prefer oldest enqueues
/// except for withdrawals, which prefer newest. Unmatched enqueues stay queued.
///
/// A later claim that competes for an earlier enqueue can still change its
/// attribution.
///
/// Which of two dropped messages is called withdrawn and which consumed can
/// be arbitrary. Both disappear, and identities come from the echo and remove
/// rows.
///
/// The queue belongs to the CLI process, and `--resume` starts with an empty
/// queue. An enqueue left unresolved by a dead process stays queued, unless
/// an edited or wrapped echo gives text preference nothing to match. In that
/// case FIFO can assign it to a later turn start.
///
/// A dequeue, an anonymous remove or a pop on an empty physical queue is
/// ignored. An identified remove still requires an eligible enqueue, and
/// incomplete attributions fail at history load.
///
/// Legacy reason-less removes and modern delivered_to_agent removes remain
/// anonymous. Legacy joined echoes without merge identities can label an
/// earlier member steering. Edited late echoes can fail corroboration,
/// and corroboration can match a historically queued text. Modern wrapped
/// wakeups without a matching text or peer origin are not detected.
/// Enqueues have no native identity. Editing steering text to match an
/// older eligible enqueue can reassign its remove to that older row.
/// An orphan can still shift FIFO attribution for a later merge after resume.
module cydo.agent.drivers.claude_queue;

import std.typecons : Nullable;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.drivers.claude_branches : ClaudeRewindRow;
import cydo.agent.drivers.claude_history_user : ClaudeHistoryUser;
import cydo.agent.drivers.claude_history_user : claudeQueueBoolean, claudeQueueObject, claudeQueueProbe, claudeQueueString, requireClaudeQueueUuid;
import cydo.foundation.text.jsonl : jsonlRows, JsonlRowDigest, jsonlRowDigest;

public import cydo.agent.drivers.claude_history_user : ClaudeHistoryError;

import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse;

enum ClaudeQueueOutcomeKind
{
	/// No outcome recorded: still queued when the session file ends.
	queued,
	/// Consumed as a turn opener; `line` is the echoed user row.
	turnStart,
	/// Absorbed into the running turn; `line` is the recording row.
	steering,
	/// Taken off the queue unconsumed by a pre-2.1.250 CLI.
	removed,
	/// Withdrawn by the host before consumption or popped back to the editor;
	/// `line` is its `dequeue`, `popAll` or `popOne` row.
	cancelled,
}

struct ClaudeQueueOutcome
{
	ClaudeQueueOutcomeKind kind;
	/// 1-based line at which the outcome is recorded; 0 for `queued`.
	int line;
	string nativeUuid;
	/// 1-based dequeue line for a turn opener; 0 for other outcomes.
	int dequeueLine;
	string nativeOrigin;
	int originLine;
}

package(cydo) bool replayHistoryRowEligible(string row, bool inactive, bool duplicate)
{
	return row.length > 0 && !inactive && !duplicate;
}

package(cydo) struct ClaudeHistoryRowEligibility
{
	private bool[JsonlRowDigest] seen;

	bool includes(string row, bool inactive, string identity, JsonlRowDigest digest) const
	{
		return replayHistoryRowEligible(row, inactive, identity.length && (digest in seen) !is null);
	}

	void remember(string identity, JsonlRowDigest digest)
	{
		if (identity.length)
			seen[digest] = true;
	}

	static string contextIdentity(const ref ClaudeCodeAgent.HistoryRow history,
		lazy string operation, lazy string reason, lazy string commandUuid)
	{
		import cydo.agent.drivers.claude_history_user : isClaudeRootUser;
		import cydo.agent.queue_operation : isQueueOperationType;

		if (history.type == "user" && isClaudeRootUser(history.wire.parent_tool_use_id, history.wire.isSidechain))
			return history.uuid;
		if (isQueueOperationType(history.type) && operation == "remove" && reason == "absorbed_mid_turn")
			return commandUuid;
		return null;
	}
}

struct ClaudeQueueClassification
{
	ClaudeQueueOutcome[int] outcomes;
	string[][int] mergedSendUuids; // by echo line
	bool[int] duplicateRows; // physical rows already seen with the same UUID and bytes
}

/// Classify every `enqueue` row of a Claude session file, keyed by its
/// 1-based line number. Rows on `inactiveLines` (rewound branches) are
/// ignored.
ClaudeQueueClassification classifyClaudeQueueRecords(string content,
	const bool[int] inactiveLines, string path = null)
{
	string[] rows;
	foreach (line; content.jsonlRows)
		rows ~= line;

	import cydo.agent.drivers.claude_history_user : claudeHistoryError;
	try
	{
		ClaudeQueueClassification result;
		Entry[] enqueues;
		auto claims = extractClaims(rows, enqueues, result.mergedSendUuids, result.duplicateRows, inactiveLines, path);
		size_t failure;
		auto match = globalQueue(enqueues, claims, failure);
		if (failure < claims.length)
		{
			auto claim = claims[failure];
			throw new ClaudeHistoryError("no complete Claude queue attribution",
				claim.outcomeLine, claim.isEvidenceConstrained ? "content" : "operation");
		}
		foreach (enqueue; enqueues)
			result.outcomes[enqueue.line] = ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued);
		foreach (index, claim; claims)
			result.outcomes[enqueues[match[index]].line] = ClaudeQueueOutcome(
				claim.outcomeKind, claim.outcomeLine, claim.nativeUuid,
				claim.kind == ClaimKind.consumption ? claim.deadline : 0, claim.nativeOrigin, claim.originLine);
		return result;
	}
	catch (ClaudeHistoryError error)
	{
		if (!path.length || error.sessionPath.length || error.physicalLine.isNull)
			throw error;
		auto line = error.physicalLine.get;
		throw claudeHistoryError(path, rows[line - 1], line, error.field,
			error.kind.length ? error.kind ~ ". " ~ error.detail : error.detail);
	}
}

/// Queue bookkeeping for messages whose recorded outcomes will be removed.
/// Classify the raw file because queue operations record the process's
/// in-memory queue in chronological order, independently of the tree.
bool[int] claudeQueueRecordsDependentOn(string content, scope bool delegate(int line) dropped, string path = null)
{
	bool[int] dependent;
	foreach (enqueueLine, outcome; classifyClaudeQueueRecords(content, null, path).outcomes)
	{
		if (outcome.kind == ClaudeQueueOutcomeKind.queued || !dropped(outcome.line))
			continue;
		dependent[enqueueLine] = true;
		if (outcome.kind == ClaudeQueueOutcomeKind.turnStart)
			dependent[outcome.dequeueLine] = true;
		else
			dependent[outcome.line] = true;
	}
	return dependent;
}

private:

struct Evidence
{
	string text;
	bool contentless;
}

struct Entry
{
	int line;
	Evidence evidence;
	Nullable!Evidence alternateEvidence;
}

enum PromptKind { text, blocks }
// The transcript buffer backing extractClaims rows outlives these attachment prompts.
struct AttachmentPrompt { int line; JSONFragment value, origin; }
struct Dequeue
{
	int line;
	bool legacy;
	int echoLine;
	string uuid;
	string text;
	bool preferText;
}

struct Run
{
	Dequeue[] dequeues;
	size_t consumed;
	bool late;
}

enum ClaimKind { consumption, steering, transfer, withdrawal, legacySteering, legacyRemoved }

struct Claim
{
	ClaimKind kind;
	int deadline;
	int outcomeLine;
	Evidence evidence;
	string nativeUuid;
	bool preferText;
	bool acceptsOmittedContent;
	string nativeOrigin;
	int originLine;
	bool linkedTextSteering;

	bool isEvidenceConstrained() const
	{
		return kind == ClaimKind.steering || kind == ClaimKind.transfer;
	}

	enum Acceptance { none, alternate, direct }

	Acceptance acceptance(Entry enqueue) const
	{
		if (!isEvidenceConstrained || enqueue.evidence == evidence
			|| (acceptsOmittedContent && enqueue.evidence.contentless))
			return Acceptance.direct;
		if (!enqueue.alternateEvidence.isNull && enqueue.alternateEvidence.get == evidence)
			return Acceptance.alternate;
		return Acceptance.none;
	}

	bool accepts(Entry enqueue) const
	{
		return acceptance(enqueue) != Acceptance.none;
	}

	ClaudeQueueOutcomeKind outcomeKind() const
	{
		final switch (kind)
		{
		case ClaimKind.consumption: return ClaudeQueueOutcomeKind.turnStart;
		case ClaimKind.steering, ClaimKind.legacySteering: return ClaudeQueueOutcomeKind.steering;
		case ClaimKind.withdrawal, ClaimKind.transfer: return ClaudeQueueOutcomeKind.cancelled;
		case ClaimKind.legacyRemoved: return ClaudeQueueOutcomeKind.removed;
		}
	}
}

Claim[] extractClaims(const(string)[] rows, out Entry[] enqueues, out string[][int] merged,
	out bool[int] duplicateRows, const bool[int] inactiveLines = null, string path = null)
{
	Claim[] claims;
	import cydo.agent.drivers.claude_history_user : ClaudeIdentityReservations, ClaudeHistoryUser;

	ClaudeIdentityReservations identities;
	ClaudeHistoryRowEligibility eligibility;
	Run run;
	int[string] firstEnqueue;
	AttachmentPrompt[][string] attachmentPrompts;
	bool legacy = true;

	void closeRun()
	{
		foreach (dequeue; run.dequeues)
		{
			// A dequeued message without an echo was withdrawn or steered
			// anonymously by a legacy CLI.
			if (dequeue.echoLine == 0)
				claims ~= Claim(dequeue.legacy ? ClaimKind.legacySteering : ClaimKind.withdrawal,
					dequeue.line, dequeue.line);
			else
				claims ~= Claim(ClaimKind.consumption, dequeue.line, dequeue.echoLine,
					Evidence(dequeue.text), dequeue.uuid, dequeue.preferText);
		}
		run = Run.init;
	}

	foreach (index, line; rows)
	{
		auto lineNum = cast(int) index + 1;
		if (!line.length)
			continue;
		ClaudeRewindRow rewind;
		ClaudeHistoryUser.Decoded decoded;
		auto history = ClaudeCodeAgent.parseHistoryStructure(line, rewind, decoded);
		ClaudeCodeAgent.requireHistoryStructure(history, path, line, lineNum);

		if ((lineNum in inactiveLines) !is null)
			continue;
		auto identity = ClaudeHistoryRowEligibility.contextIdentity(history,
			history.queue.operation, history.queue.reason, history.queue.commandUuid);
		auto digest = identity.length ? jsonlRowDigest(line) : JsonlRowDigest.init;
		if (!eligibility.includes(line, false, identity, digest))
		{
			duplicateRows[lineNum] = true;
			continue;
		}
		auto row = Row.fromHistory(history, lineNum, run.dequeues.length > 0, identity);
		eligibility.remember(identity, digest);
		if (row.attachmentSource.length)
			attachmentPrompts[row.attachmentSource] ~= AttachmentPrompt(lineNum, row.attachmentPrompt, row.attachmentOrigin);
		// Some bookkeeping rows omit the CLI version.
		if (!history.queue.legacyVersion.isNull)
			legacy = history.queue.legacyVersion.get;
		if (row.kind == RowKind.assistant)
		{
			// Prior-turn output can sit between a dequeue and its echo.
			// Once an echo has arrived, assistant output ends that run.
			if (run.consumed > 0)
				closeRun();
			else
				run.late = true;
		}
		if (row.kind != RowKind.queueOperation)
		{
			if (row.kind != RowKind.user)
				continue;
			if (!row.hasMergeMembers)
			{
				identities.check(row.uuid, null, lineNum);
				identities.record(row.uuid, null);
			}
			if (run.dequeues.length == 0)
			{
				if (row.hasMergeMembers)
					throw new ClaudeHistoryError("one dequeue is required per consumed send",
						lineNum, "mergedSendUuids");
				continue;
			}
			auto user = Row.readUser(line, lineNum, history);
			if ((!user.canonicalUser && !user.metaPrompt) || user.turnCompanion)
				continue;
			const bool interruption = user.text == "[Request interrupted by user]"
				|| user.text == "[Request interrupted by user for tool use]";
			auto first = user.text in firstEnqueue;
			const bool sameText = user.hasText && first !is null && *first < run.dequeues[$ - 1].line;
			const bool delivery = user.metaPrompt && !interruption
				&& (sameText || (user.peerOrigin && (user.hasText || user.hasImage)));
			if (user.metaPrompt && !delivery)
				continue;
			auto members = user.canonicalUser ? user.members : null;
			const bool merge = members.length > 0;
			if (!merge && interruption)
				continue;
			// A late typed prompt can begin a new turn without consuming
			// any of the older dequeued messages.
			if (run.late && !merge && !delivery && !sameText)
			{
				closeRun();
				continue;
			}
			const count = 1 + members.length;
			if (run.dequeues.length - run.consumed < count)
				throw new ClaudeHistoryError("one dequeue is required per consumed send", lineNum, "mergedSendUuids");

			if (!merge)
				validateClaudeQueuePrompt(user.promptContent, lineNum, true);
			if (user.metaPrompt && user.hasUuid)
				requireClaudeQueueUuid(user.uuid, lineNum, "uuid");
			if (merge)
			{
				identities.check(user.uuid, members, lineNum);
				identities.record(user.uuid, members);
			}

			size_t remaining = count;
			foreach_reverse (ref dequeue; run.dequeues)
			{
				// Consecutive echoes each consume from the remaining tail.
				if (dequeue.echoLine != 0)
					continue;
				dequeue.echoLine = lineNum;
				dequeue.uuid = user.uuid;
				dequeue.preferText = !merge && (!delivery || sameText) && user.hasText;
				dequeue.text = dequeue.preferText ? user.text : null;
				if (--remaining == 0)
					break;
			}
			run.consumed += count;
			if (merge)
				merged[lineNum] = members;
			// Older clients emitted one row per send. A subsequent echo
			// for the same run needs corroboration.
			if (run.consumed == run.dequeues.length)
				closeRun();
			else
				run.late = true;
			continue;
		}

		// Claude 2.1.330 used the same content extractor and logger for enqueues and editor pops.
		auto queueEvidence = Evidence(row.queueContent, row.omittedQueueContent);
		switch (row.operation)
		{
		case "enqueue":
			// Enqueues can arrive while Claude prepares the echo.
			auto content = row.queueContent;
			Nullable!Evidence alternate;
			if (!row.omittedQueueContent)
			{
				auto stripped = claudeCrossSessionWithoutHopChain(content);
				if (!stripped.isNull)
					alternate = Evidence(stripped.get, false);
			}
			enqueues ~= Entry(lineNum, queueEvidence, alternate);
			if (!row.omittedQueueContent && content !in firstEnqueue)
				firstEnqueue[content] = lineNum;
			break;
		case "dequeue":
			// Count open dequeues against the physical queue too.
			if (enqueues.length > claims.length + run.dequeues.length)
			{
				run.dequeues ~= Dequeue(lineNum, legacy);
				run.late = false;
			}
			break;
		case "remove":
			closeRun();
			// An identified remove is always a claim. An anonymous
			// remove on an empty queue has no enqueue to confirm.
			if (row.reason == "absorbed_mid_turn")
			{
				identities.check(row.commandUuid, null, lineNum, "commandUuid");
				identities.record(row.commandUuid, null);
				claims ~= Claim(ClaimKind.steering, lineNum, lineNum,
					queueEvidence, row.commandUuid);
			}
			else if (enqueues.length > claims.length)
				claims ~= Claim(ClaimKind.legacyRemoved, lineNum, lineNum);
			break;
		case "popAll", "popOne":
			closeRun();
			// A pop returns the named entry to the editor. Some old CLIs
			// duplicated the bookkeeping row after the queue was empty.
			if (enqueues.length > claims.length)
				claims ~= Claim(ClaimKind.transfer, lineNum, lineNum, queueEvidence);
			break;
		default:
			break;
		}
	}
	closeRun();
	// The attachment can precede or follow the remove.
	foreach (ref claim; claims)
	{
		if (claim.kind != ClaimKind.steering)
			continue;
		auto prompts = claim.nativeUuid in attachmentPrompts;
		if (prompts is null)
			continue;
		enum field = "attachment.prompt";
		PromptKind firstKind;
		Nullable!string firstOrigin;
		int originLine;
		bool originConflict;
		foreach (index, prompt; *prompts)
		{
			auto kind = validateClaudeQueuePrompt(prompt.value.json, prompt.line, true, field);
			if (index == 0)
				firstKind = kind;
			else if (kind != firstKind)
				throw new ClaudeHistoryError("Conflicting Claude queue prompt kinds", prompt.line, field);
			Nullable!string origin;
			try origin = ClaudeHistoryUser.decodeQueueOriginKind(prompt.origin);
			catch (ClaudeHistoryError error)
				throw new ClaudeHistoryError(error.msg, prompt.line, "attachment.origin");
			if (!origin.isNull)
			{
				if (firstOrigin.isNull)
				{
					firstOrigin = origin;
					originLine = prompt.line;
				}
				else
					originConflict |= firstOrigin != origin;
			}
		}
		if (!originConflict)
		{
			claim.nativeOrigin = ClaudeHistoryUser.nativeOrigin(firstOrigin);
			if (claim.nativeOrigin !is null)
				claim.originLine = originLine;
		}
		claim.linkedTextSteering = firstKind == PromptKind.text;
		claim.acceptsOmittedContent = firstKind == PromptKind.blocks || claim.linkedTextSteering;
	}
	return claims;
}

enum QueueTier : ubyte { first, second, omission, ineligible }

QueueTier queueTier(const ref Claim claim, const ref Entry entry)
{
	if (entry.line >= claim.deadline || !claim.accepts(entry))
		return QueueTier.ineligible;
	if (entry.evidence == claim.evidence)
		return QueueTier.first;
	if (claim.linkedTextSteering && entry.evidence.contentless)
		return QueueTier.omission;
	if (claim.isEvidenceConstrained)
		return entry.evidence.contentless ? QueueTier.first : QueueTier.second;
	return claim.preferText ? QueueTier.second : QueueTier.first;
}

// Incrementally solve the weighted assignment in deadline order. The
// unassigned columns retain zero dual, so once every row is matched,
// a tight assignment is optimal exactly when it covers every nonzero dual.
size_t[] globalQueue(const Entry[] enqueues, const Claim[] claims, out size_t failure)
{
	import std.algorithm : isSorted;
	assert(isSorted!((a, b) => a.deadline < b.deadline)(claims));
	enum unreachable = long.max / 4;
	// One extra non-first-tier claim outweighs all possible omissions.
	const big = cast(long) claims.length + 1;
	const long[4] weights = [0, big, big + 1, unreachable];
	auto columns = enqueues.length + 1;
	auto owner = new size_t[columns]; // 1-based rows and columns, 0 is the augmentation root
	auto rowDual = new long[claims.length + 1];
	auto colDual = new long[columns];
	auto match = new size_t[claims.length];
	auto tiers = new QueueTier[columns * claims.length];
	auto limits = new size_t[claims.length];

	// Both sequences are chronological. Each augmentation can only visit
	// rows with deadlines no later than its root, so its root's limit bounds
	// all columns the search might reach.
	size_t limit = 1;
	foreach (r, claim; claims)
	{
		while (limit < columns && enqueues[limit - 1].line < claim.deadline)
			++limit;
		limits[r] = limit;
		// Unconstrained claims without an echo preference use the table's
		// default first tier for every enqueue before their deadline.
		if (claim.isEvidenceConstrained || claim.preferText)
		{
			auto row = tiers[r * columns .. (r + 1) * columns];
			foreach (j; 1 .. limit)
				row[j] = queueTier(claim, enqueues[j - 1]);
		}
	}

	auto slack = new long[columns];
	auto seen = new bool[columns];
	auto via = new size_t[columns];
	foreach (r; 1 .. claims.length + 1)
	{
		owner[0] = r;
		limit = limits[r - 1];
		slack[0 .. limit] = unreachable;
		seen[0 .. limit] = false;
		size_t current;
		do
		{
			seen[current] = true;
			auto i = owner[current];
			auto row = tiers[(i - 1) * columns .. i * columns];
			size_t next;
			auto delta = unreachable;
			foreach (j; 1 .. limit)
			{
				if (seen[j])
					continue;
				if (j < limits[i - 1] && row[j] != QueueTier.ineligible)
				{
					auto reduced = weights[row[j]] - rowDual[i] - colDual[j];
					if (reduced < slack[j])
					{
						slack[j] = reduced;
						via[j] = current;
					}
				}
				if (slack[j] < delta || (slack[j] == delta && delta != unreachable
					&& owner[j] == 0 && owner[next] != 0))
				{
					delta = slack[j];
					next = j;
					// Slack cannot be negative, and the first free column
					// at zero slack wins all ties. No dual update is needed.
					if (delta == 0 && owner[j] == 0)
						break;
				}
			}
			if (next == 0)
			{
				failure = r - 1;
				return null;
			}
			if (delta != 0)
				foreach (j; 0 .. limit)
				{
					if (seen[j])
					{
						rowDual[owner[j]] += delta;
						colDual[j] -= delta;
					}
					else if (slack[j] != unreachable)
						slack[j] -= delta;
				}
			current = next;
		}
		while (owner[current] != 0);

		while (current != 0)
		{
			owner[current] = owner[via[current]];
			current = via[current];
		}
	}
	foreach (j; 1 .. columns)
		if (owner[j])
			match[owner[j] - 1] = j;

	bool tight(size_t row, size_t col)
	{
		if (col >= limits[row - 1])
			return false;
		auto tier = tiers[(row - 1) * columns + col];
		return tier != QueueTier.ineligible && weights[tier] == rowDual[row] + colDual[col];
	}

	auto locked = new bool[claims.length + 1];
	auto routes = new size_t[columns];
	auto pending = new size_t[columns];
	foreach (withdrawal; [false, true])
		foreach (i, claim; claims)
		{
			if ((claim.kind == ClaimKind.withdrawal) != withdrawal)
				continue;
			auto root = i + 1;
			auto old = match[i];

			size_t preferred(const size_t[] reachable)
			{
				foreach (ubyte tier; QueueTier.first .. QueueTier.ineligible)
					foreach (offset; 1 .. limits[i])
					{
						auto j = withdrawal ? limits[i] - offset : offset;
						if (!locked[owner[j]] && tiers[i * columns + j] == tier
							&& tight(root, j) && (reachable is null || reachable[j]))
							return j;
					}
				assert(0, "current seat is feasible");
			}

			auto target = preferred(null);
			if (target != old && owner[target] == 0 && colDual[old] == 0)
			{
				owner[old] = 0;
				owner[target] = root;
				match[i] = target;
			}
			else if (target != old)
			{
				// Add a virtual row occupying every free column and eligible for
				// every zero-dual column. Now each feasible change is a cycle.
				routes[] = 0;
				routes[old] = old;
				pending[0] = old;
				size_t queued = 1;
				bool reachedVirtual;
				// The initial target outranks every other unlocked tight
				// candidate. Its first route proves it is feasible, so
				// discovering more routes cannot change the chosen seat.
				search:
				for (size_t cursor; cursor < queued; ++cursor)
				{
					auto j = pending[cursor];
					if (colDual[j] == 0 && !reachedVirtual)
					{
						reachedVirtual = true;
						foreach (k; 1 .. limits[$ - 1])
							if (owner[k] == 0 && routes[k] == 0)
							{
								routes[k] = j;
								if (k == target)
									break search;
								pending[queued++] = k;
							}
					}
					foreach (other, k; match)
						if (routes[k] == 0 && !locked[other + 1] && tight(other + 1, j))
						{
							routes[k] = j;
							if (k == target)
								break search;
							pending[queued++] = k;
						}
				}
				if (routes[target] == 0)
					target = preferred(routes);
				auto moving = root;
				while (target != old)
				{
					auto occupant = owner[target];
					owner[target] = moving;
					if (moving)
						match[moving - 1] = target;
					moving = occupant;
					target = routes[target];
				}
				owner[old] = moving;
				if (moving)
					match[moving - 1] = old;
			}
			locked[root] = true;
		}
	foreach (ref j; match)
		--j;
	failure = claims.length;
	return match;
}

enum RowKind { other, queueOperation, user, assistant }

struct Row
{
	RowKind kind;
	string operation;
	string reason;
	string uuid;
	string commandUuid;
	string queueContent;
	bool omittedQueueContent;
	string attachmentSource;
	JSONFragment attachmentPrompt, attachmentOrigin;
	string[] members;
	string text;
	bool canonicalUser;
	bool metaPrompt;
	bool turnCompanion;
	bool peerOrigin;
	bool hasText;
	bool hasImage;
	bool hasUuid;
	bool hasMergeMembers;
	const(char)[] promptContent;

	static Row fromHistory(const ref ClaudeCodeAgent.HistoryRow history, int lineNum, bool runOpen, string identity)
	{
		import cydo.agent.queue_operation : isQueueOperationType;

		Row row;
		auto wire = &history.wire;
		if (isQueueOperationType(history.type))
		{
			row.kind = RowKind.queueOperation;
			row.operation = history.queue.operation;
			row.reason = history.queue.reason;
			row.queueContent = history.queue.content;
			row.omittedQueueContent = history.queue.omittedContent;
			row.commandUuid = history.queue.commandUuid;
		}
		else if (history.type == "attachment")
		{
			@JSONPartial static struct Attachment
			{
				@JSONOptional string type, source_uuid;
				@JSONOptional JSONFragment prompt, origin;
			}
			Attachment attachment;
			try attachment = jsonParse!Attachment(wire.attachment.json);
			catch (Exception)
				return row;
			if (attachment.type == "queued_command")
			{
				row.attachmentSource = attachment.source_uuid;
				row.attachmentPrompt = attachment.prompt;
				row.attachmentOrigin = attachment.origin;
			}
		}
		else if (runOpen && history.type == "assistant")
		{
			@JSONPartial static struct Message { @JSONOptional JSONFragment model; }
			auto parent = claudeQueueString(wire.parent_tool_use_id, lineNum, "parent_tool_use_id");
			string model;
			if (wire.message.json.length && wire.message.json[0] != 'n')
			{
				auto message = claudeQueueObject!Message(wire.message, lineNum, "message");
				model = claudeQueueString(message.model, lineNum, "message.model");
			}
			if (model != "<synthetic>" && !parent.length && !history.isSidechain)
				row.kind = RowKind.assistant;
		}
		else if (history.type == "user")
		{
			row.kind = RowKind.user;
			row.uuid = identity;
			row.hasMergeMembers = history.queue.mergeMembers.length
				&& !claudeQueueString(wire.parent_tool_use_id, lineNum, "parent_tool_use_id").length
				&& !history.isSidechain;
		}
		return row;
	}

	static Row readUser(string line, int lineNum)
	{
		ClaudeRewindRow rewind;
		ClaudeHistoryUser.Decoded decoded;
		auto history = ClaudeCodeAgent.parseHistoryStructure(line, rewind, decoded);
		ClaudeCodeAgent.requireHistoryStructure(history, null, line, lineNum);
		return readUser(line, lineNum, history);
	}

	static Row readUser(string line, int lineNum, ref ClaudeCodeAgent.HistoryRow history)
	{
		import std.format : format;

		@JSONPartial static struct User
		{
			@JSONOptional JSONFragment uuid, message, parent_tool_use_id, isMeta,
				isReplay, isSynthetic, isSteering, pending, turnCompanion,
				timestamp, apiBlockIndex;
		}
		@JSONPartial static struct Message { @JSONOptional JSONFragment content; }
		@JSONPartial static struct Block
		{
			@JSONOptional JSONFragment type, text, tool_use_id, is_error, source;
		}
		@JSONPartial static struct ImageSource { @JSONOptional JSONFragment data, media_type; }
		auto data = claudeQueueProbe!User(line, lineNum, "record");
		Row row;
		ClaudeHistoryUser user;
		row.uuid = claudeQueueString(data.uuid, lineNum, "uuid", false);
		row.hasUuid = data.uuid.json.length > 0;
		user.parent_tool_use_id = claudeQueueString(data.parent_tool_use_id, lineNum, "parent_tool_use_id");
		user.isSidechain = history.isSidechain;
		user.isMeta = claudeQueueBoolean(data.isMeta, lineNum, "isMeta");
		claudeQueueBoolean(data.isReplay, lineNum, "isReplay");
		claudeQueueBoolean(data.isSynthetic, lineNum, "isSynthetic");
		claudeQueueBoolean(data.isSteering, lineNum, "isSteering");
		claudeQueueBoolean(data.pending, lineNum, "pending");
		auto timestamp = claudeQueueString(data.timestamp, lineNum, "timestamp");
		row.turnCompanion = claudeQueueBoolean(data.turnCompanion, lineNum, "turnCompanion", true);
		const bool hasMembership = history.wire.mergedSendUuids.json.length > 0;
		row.members = history.queue.mergeMembers;
		if (hasMembership)
		{
			import cydo.protocol : parseIso8601Timestamp;

			if (timestamp !is null)
			{
				try parseIso8601Timestamp(timestamp);
				catch (Exception error)
					throw new ClaudeHistoryError(error.msg, lineNum, "timestamp");
			}
		}
		row.peerOrigin = history.originKind.get(null) == "peer";

		auto content = data.message.json.length && data.message.json[0] != 'n'
			? claudeQueueObject!Message(data.message, lineNum, "message").content.json : null;
		row.promptContent = content;
		ClaudeHistoryUser.Item[] items;
		if (content.length && content[0] == '[')
		{
			foreach (index, value; claudeQueueProbe!(JSONFragment[])(content, lineNum, "message.content"))
			{
				auto path = format!"message.content[%d]"(index);
				auto block = claudeQueueObject!Block(value, lineNum, path);
				auto type = claudeQueueString(block.type, lineNum, path ~ ".type", false);
				auto text = type == "text" || hasMembership
					? claudeQueueString(block.text, lineNum, path ~ ".text", type != "text") : null;
				if (hasMembership)
				{
					claudeQueueString(block.tool_use_id, lineNum, path ~ ".tool_use_id");
					claudeQueueBoolean(block.is_error, lineNum, path ~ ".is_error");
					if (block.source.json.length && block.source.json[0] != 'n')
					{
						auto source = claudeQueueObject!ImageSource(block.source, lineNum, path ~ ".source");
						claudeQueueString(source.data, lineNum, path ~ ".source.data");
						claudeQueueString(source.media_type, lineNum, path ~ ".source.media_type");
					}
				}
				items ~= ClaudeHistoryUser.Item(type: type, text: text);
			}
		}
		else if (content.length && content[0] != 'n')
			items ~= ClaudeHistoryUser.Item(type: "text", text: claudeQueueString(JSONFragment(content),
				lineNum, "message.content", false));

		ClaudeHistoryUser.QueueEcho echo;
		bool eligible = user.canEchoQueue(items, content.length > 0 && content[0] == '"',
			!history.originKind.isNull, echo);
		if (hasMembership)
		{
			validateClaudeQueuePrompt(content, lineNum);
			if (!eligible || user.isMeta || row.turnCompanion)
				throw new ClaudeHistoryError("Claude merge must name a canonical user prompt", lineNum, "mergedSendUuids");
		}
		if (!eligible)
			return row;
		row.canonicalUser = !user.isMeta;
		row.metaPrompt = user.isMeta;
		row.text = echo.text;
		row.hasText = echo.hasText;
		row.hasImage = echo.hasImage;
		auto index = data.apiBlockIndex.json;
		if (index.length && index[0] != 'n')
		{
			import std.algorithm : all;
			import std.ascii : isDigit;
			auto digits = index[0] == '-' ? index[1 .. $] : index;
			if (!digits.length || !digits.all!isDigit)
				throw new ClaudeHistoryError("Invalid Claude queue echo candidate: expected a block index",
					lineNum, "apiBlockIndex");
			auto blockIndex = claudeQueueProbe!int(index, lineNum, "apiBlockIndex");
			if (row.canonicalUser && blockIndex >= 0 && content.length && content[0] == '"')
				throw new ClaudeHistoryError("Claude queue echo cannot carry an assistant block index with string content",
					lineNum, "apiBlockIndex");
		}
		return row;
	}
}

private bool isValidClaudeCrossSessionFrom(const(char)[] value)
{
	import std.ascii : isAlphaNum;

	if (!value.length)
		return false;
	foreach (c; value)
		if (!(isAlphaNum(c) || c == '%' || c == ':' || c == '_' || c == '/' || c == '.' || c == '\\' || c == '-'))
			return false;
	return true;
}

private bool isValidClaudeCrossSessionId(const(char)[] value)
{
	import std.ascii : isAlphaNum;

	if (!value.length || value.length > 80)
		return false;
	foreach (c; value)
		if (!(isAlphaNum(c) || c == '_' || c == '-'))
			return false;
	return true;
}

private bool isValidClaudeHopChain(const(char)[] value)
{
	enum idLength = 24;
	enum maxHops = 32;

	if (!value.length)
		return false;

	size_t hops;
	size_t pos;
	while (true)
	{
		if (hops == maxHops || pos + idLength > value.length)
			return false;
		foreach (c; value[pos .. pos + idLength])
			if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')))
				return false;
		++hops;
		pos += idLength;
		if (pos == value.length)
			return true;
		if (value[pos] != ',')
			return false;
		++pos;
	}
}

private bool isValidClaudeCrossSessionText(const(char)[] value)
{
	if (!value.length)
		return false;
	foreach (c; value)
		if (c == '"' || c == '<' || c == '>' || c == '\n' || c == '\r')
			return false;
	return true;
}

/// Return the `hop-chain`-stripped form of a `<cross-session-message ...>`
/// wrapper when `content` matches Claude Code's `Ui` parser grammar and
/// includes a `hop-chain` attribute.
///
/// Mirrors the `Ui` regex verified unchanged in Claude Code 2.1.319–2.1.348:
/// `^<cross-session-message(?: from="([A-Za-z0-9%:_/.\\-]+)")?(?: from-session="([A-Za-z0-9_-]{1,80})")?(?: hop-chain="([0-9a-f]{24}(?:,[0-9a-f]{24}){0,31})")?(?: from-name="([^"<>\n\r]+)")?(?: from-mode="(bypass|prompting)")?(?: from-plugin="([^"<>\n\r]+)")?>\n([\s\S]*)\n</cross-session-message>$`
///
/// Claude's `hmn` formatter round-trip check (`oT` and the Unicode lookalike
/// table in `tVt`) is deliberately not ported because it is unbounded across
/// releases and the origin gate is invisible on enqueue rows anyway. Any
/// resulting over-approximation supplies second-tier evidence to the matcher.
private Nullable!string claudeCrossSessionWithoutHopChain(string content)
{
	import std.algorithm : endsWith, startsWith;

	enum openPrefix = "<cross-session-message";
	enum closeSuffix = "\n</cross-session-message>";
	if (!content.startsWith(openPrefix))
		return Nullable!string.init;

	size_t pos = openPrefix.length;

	bool matchOptional(alias validate)(string attrPrefix, out size_t spanStart, out size_t spanEnd, out bool matched)
	{
		if (!content[pos .. $].startsWith(attrPrefix))
			return true;
		spanStart = pos;
		const size_t valueStart = pos + attrPrefix.length;
		size_t closePos = valueStart;
		while (closePos < content.length && content[closePos] != '"')
			++closePos;
		if (closePos == content.length || !validate(content[valueStart .. closePos]))
			return false;
		pos = closePos + 1;
		spanEnd = pos;
		matched = true;
		return true;
	}

	size_t unusedStart, unusedEnd;
	bool unusedMatched;
	if (!matchOptional!isValidClaudeCrossSessionFrom(` from="`, unusedStart, unusedEnd, unusedMatched))
		return Nullable!string.init;
	if (!matchOptional!isValidClaudeCrossSessionId(` from-session="`, unusedStart, unusedEnd, unusedMatched))
		return Nullable!string.init;

	size_t hopStart, hopEnd;
	bool hasHopChain;
	if (!matchOptional!isValidClaudeHopChain(` hop-chain="`, hopStart, hopEnd, hasHopChain))
		return Nullable!string.init;

	if (!matchOptional!isValidClaudeCrossSessionText(` from-name="`, unusedStart, unusedEnd, unusedMatched))
		return Nullable!string.init;
	if (!matchOptional!(v => v == "bypass" || v == "prompting")(` from-mode="`, unusedStart, unusedEnd, unusedMatched))
		return Nullable!string.init;
	if (!matchOptional!isValidClaudeCrossSessionText(` from-plugin="`, unusedStart, unusedEnd, unusedMatched))
		return Nullable!string.init;

	if (!content[pos .. $].startsWith(">\n"))
		return Nullable!string.init;
	const size_t bodyStart = pos + 2;
	if (content.length < bodyStart + closeSuffix.length || !content[bodyStart .. $].endsWith(closeSuffix))
		return Nullable!string.init;
	if (!hasHopChain)
		return Nullable!string.init;
	return Nullable!string(content[0 .. hopStart] ~ content[hopEnd .. $]);
}

/// Validate the complete payload once a row is selected as a queue prompt.
private PromptKind validateClaudeQueuePrompt(const(char)[] content, int line, bool allowEmptyText = false,
	string field = "message.content")
{
	import std.format : format;

	void requireText(JSONFragment value, string field, bool allowEmpty = false)
	{
		auto text = claudeQueueString(value, line, field, false);
		if (!value.json.length || (!allowEmpty && !text.length))
			throw new ClaudeHistoryError("Claude queue prompt field must be non-empty", line, field);
	}
	if (content.length && content[0] == '"')
	{
		requireText(JSONFragment(content), field, allowEmptyText);
		return PromptKind.text;
	}
	if (!content.length || content[0] != '[')
		throw new ClaudeHistoryError("Claude queue prompt requires content", line, field);
	@JSONPartial static struct Block { @JSONOptional JSONFragment type, text, source; }
	@JSONPartial static struct Source { @JSONOptional JSONFragment data, media_type; }
	auto blocks = claudeQueueProbe!(JSONFragment[])(content, line, field);
	if (!blocks.length)
		throw new ClaudeHistoryError("Claude queue prompt requires a block", line, field);
	foreach (index, value; blocks)
	{
		auto path = format!"%s[%d]"(field, index);
		auto block = claudeQueueObject!Block(value, line, path);
		switch (claudeQueueString(block.type, line, path ~ ".type", false))
		{
			case "text":
				requireText(block.text, path ~ ".text", allowEmptyText);
				break;
			case "image":
				auto source = claudeQueueObject!Source(block.source, line, path ~ ".source");
				requireText(source.data, path ~ ".source.data");
				requireText(source.media_type, path ~ ".source.media_type");
				break;
			default:
				throw new ClaudeHistoryError("Unsupported Claude queue prompt block", line, path ~ ".type");
		}
	}
	return PromptKind.blocks;
}

/// The strict user decoder used by queue replay.
package(cydo) alias decodeClaudeQueueUser = Row.readUser;

package(cydo) bool versionBefore(string ver, int major, int minor, int patch, int lineNum = 0)
{
	import std.algorithm : all, find;
	import std.array : split;
	import std.ascii : isDigit;
	import std.conv : to;

	auto suffix = ver.find!(c => c == '-' || c == '+');
	auto parts = ver[0 .. ver.length - suffix.length].split(".");
	if (parts.length != 3 || !parts.all!(part => part.length && part.all!isDigit))
		throw new ClaudeHistoryError("Invalid Claude queue version", lineNum, "version");
	int[3] have;
	try
		foreach (i; 0 .. 3)
			have[i] = parts[i].to!int;
	catch (Exception error)
		throw new ClaudeHistoryError(error.msg, lineNum, "version");
	int[3] want = [major, minor, patch];
	// The legacy parser only recognized an unsuffixed numeric version.
	return !suffix.length && have < want;
}

unittest
{
	assert(versionBefore("2.1.241", 2, 1, 250));
	assert(!versionBefore("2.1.250", 2, 1, 250));
	assert(!versionBefore("2.1.319", 2, 1, 250));
	assert(versionBefore("2.0.76", 2, 1, 250));
}

// Shapes recorded by Claude Code 2.1.319 (captured from the real CLI).
unittest
{
	import std.array : join;

	auto content = [
		/* 1 */ `{"type":"queue-operation","operation":"enqueue","content":"run command sleep 4"}`,
		/* 2 */ `{"type":"queue-operation","operation":"dequeue"}`,
		/* 3 */ `{"type":"user","version":"2.1.319","uuid":"u1","message":{"role":"user","content":"run command sleep 4"}}`,
		/* 4 */ `{"type":"assistant","version":"2.1.319","uuid":"a1","message":{"content":[]}}`,
		// Two steers queued mid-turn; the second is withdrawn, the first absorbed.
		/* 5 */ `{"type":"queue-operation","operation":"enqueue","content":"steer two"}`,
		/* 6 */ `{"type":"queue-operation","operation":"enqueue","content":"steer three"}`,
		/* 7 */ `{"type":"queue-operation","operation":"dequeue"}`,
		/* 8 */ `{"type":"user","version":"2.1.319","uuid":"r1","message":{"role":"user","content":[{"tool_use_id":"t","type":"tool_result","content":"ok"}]}}`,
		/* 9 */ `{"type":"queue-operation","operation":"remove","content":"steer two","reason":"absorbed_mid_turn","commandUuid":"00000000-0000-4000-8000-0000000000c2"}`,
		/* 10 */ `{"type":"attachment","attachment":{"type":"queued_command","prompt":"steer two","source_uuid":"00000000-0000-4000-8000-0000000000c2"}}`,
		// A turn opened by a CyDo system message, echoed after a synthetic reply.
		/* 11 */ `{"type":"queue-operation","operation":"enqueue","content":"[SYSTEM: Mode switch]"}`,
		/* 12 */ `{"type":"queue-operation","operation":"dequeue"}`,
		/* 13 */ `{"type":"assistant","version":"2.1.319","message":{"model":"<synthetic>","content":[{"type":"text","text":"No response requested."}]}}`,
		/* 14 */ `{"type":"user","version":"2.1.319","uuid":"u3","message":{"role":"user","content":[{"type":"text","text":"[SYSTEM: Mode switch]"}]}}`,
		// Still queued when the session ended.
		/* 15 */ `{"type":"queue-operation","operation":"enqueue","content":"late"}`,
	].join("\n") ~ "\n";

	auto outcomes = classifyClaudeQueueRecords(content, null).outcomes;
	with (ClaudeQueueOutcomeKind)
	{
		assert(outcomes[1] == ClaudeQueueOutcome(turnStart, 3, "u1", 2));
		assert(outcomes[5] == ClaudeQueueOutcome(steering, 9, "00000000-0000-4000-8000-0000000000c2"));
		assert(outcomes[6] == ClaudeQueueOutcome(cancelled, 7));
		assert(outcomes[11] == ClaudeQueueOutcome(turnStart, 14, "u3", 12));
		assert(outcomes[15] == ClaudeQueueOutcome(queued, 0));
	}
	assert(outcomes.length == 5);
	assert(claudeQueueRecordsDependentOn(content, line => line == 9) == [5: true, 9: true]);
}

// Editing a message rewrites its echo row but not its enqueue record.
unittest
{
	import std.array : join;

	auto content = [
		/* 1 */ `{"type":"queue-operation","operation":"enqueue","content":"original"}`,
		/* 2 */ `{"type":"queue-operation","operation":"dequeue"}`,
		/* 3 */ `{"type":"user","version":"2.1.319","uuid":"u1","message":{"role":"user","content":"edited"}}`,
	].join("\n") ~ "\n";

	auto outcomes = classifyClaudeQueueRecords(content, null).outcomes;
	assert(outcomes[1] == ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 3, "u1", 2));
}

// A withdrawal is attributed before FIFO consumption, even when the
// withdrawn message is not at the front of the queue.
unittest
{
	import std.array : join;

	auto content = [
		/* 1 */ `{"type":"user","version":"2.1.319","uuid":"u0","message":{"role":"user","content":"x"}}`,
		/* 2 */ `{"type":"queue-operation","operation":"enqueue","content":"keep"}`,
		/* 3 */ `{"type":"queue-operation","operation":"enqueue","content":"withdraw"}`,
		/* 4 */ `{"type":"queue-operation","operation":"dequeue"}`,
		/* 5 */ `{"type":"queue-operation","operation":"dequeue"}`,
		/* 6 */ `{"type":"user","version":"2.1.319","uuid":"u2","message":{"role":"user","content":"keep"}}`,
	].join("\n") ~ "\n";

	auto outcomes = classifyClaudeQueueRecords(content, null).outcomes;
	with (ClaudeQueueOutcomeKind)
	{
		assert(outcomes[2] == ClaudeQueueOutcome(turnStart, 6, "u2", 5));
		assert(outcomes[3] == ClaudeQueueOutcome(cancelled, 4));
	}
	assert(claudeQueueRecordsDependentOn(content, line => line == 4) == [3: true, 4: true]);
}

// Pre-2.1.250 CLIs: a reason-less remove took the message off the queue
// unconsumed, and a dequeue with no echo was consumed mid-turn.
unittest
{
	import std.array : join;

	auto content = [
		/* 1 */ `{"type":"user","version":"2.1.220","uuid":"u0","message":{"role":"user","content":"x"}}`,
		/* 2 */ `{"type":"queue-operation","operation":"enqueue","content":"steer"}`,
		/* 3 */ `{"type":"queue-operation","operation":"dequeue"}`,
		/* 4 */ `{"type":"assistant","version":"2.1.220","message":{"content":[]}}`,
		/* 5 */ `{"type":"queue-operation","operation":"enqueue","content":"dropped"}`,
		/* 6 */ `{"type":"queue-operation","operation":"remove"}`,
	].join("\n") ~ "\n";

	auto outcomes = classifyClaudeQueueRecords(content, null).outcomes;
	with (ClaudeQueueOutcomeKind)
	{
		assert(outcomes[2] == ClaudeQueueOutcome(steering, 3));
		assert(outcomes[5] == ClaudeQueueOutcome(removed, 6));
	}
	assert(claudeQueueRecordsDependentOn(content, line => line == 3) == [2: true, 3: true]);
}

@("Claude legacy steering settles before a discovery anchor")
unittest
{
	import std.array : join;

	auto content = [
		/* 1 */ `{"type":"queue-operation","operation":"enqueue","content":"steer"}`,
		/* 2 */ `{"type":"queue-operation","operation":"dequeue"}`,
		/* 3 */ `{"type":"assistant","message":{"role":"assistant","model":"claude-3-5-sonnet-20241022","content":[{"type":"text","text":"Reply"}]}}`,
		/* 4 */ `{"type":"user","message":{"role":"user","content":"discovery anchor"}}`,
	].join("\n") ~ "\n";

	auto outcomes = classifyClaudeQueueRecords(content, null).outcomes;
	assert(outcomes[1] == ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 2));
}

@("Claude parent-linked queue confirmation waits for the canonical root echo")
unittest
{
	import std.array : join;
	import cydo.agent.drivers.claude : claudeParentLinkedQueueFixture;
	auto content = [
		claudeParentLinkedQueueFixture("queue-operation", "enqueue", "root"),
		claudeParentLinkedQueueFixture("queue/operation", "dequeue"),
		`{"type":"user","parent_tool_use_id":"t","message":{"content":"nested"}}`,
		`{"type":"user","isMeta":true,"turnCompanion":true,"message":{"content":"[Image: original 2x2]"}}`,
		`{"type": "user", "message":{"content":"root"}}`,
	].join("\n");
	auto outcomes = classifyClaudeQueueRecords(content, null).outcomes;
	assert(outcomes[1] == ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 5, null, 2));
}


@("Claude queue dependencies follow the recorded outcome")
unittest
{
	import std.algorithm : sort;
	import std.array : array, join;

	enum enqueue = `{"type":"queue-operation","operation":"enqueue","content":"X"}`;
	enum dequeue = `{"type":"queue-operation","operation":"dequeue"}`;
	enum assistant = `{"type":"assistant","message":{"content":[]}}`;
	enum echo = `{"type":"user","message":{"role":"user","content":"X"}}`;
	enum pending = `{"type":"queue-operation","operation":"enqueue","content":"Y"}`;

	auto content = [enqueue, assistant, dequeue, echo, pending].join("\n");
	assert(claudeQueueRecordsDependentOn(content, line => line == 4).keys.sort.array == [1, 3]);
	assert(claudeQueueRecordsDependentOn(content, line => line != 4).length == 0,
		"kept outcomes and enqueues without an outcome have no dependencies on dropped lines");

	content = [enqueue, enqueue, dequeue, echo, assistant, dequeue, echo].join("\n");
	assert(claudeQueueRecordsDependentOn(content, line => line == 7) == [2: true, 6: true]);
}

// Captured Claude 2.1.330 JSONL. Each excerpt keeps the selected rows verbatim.
// 330-interrupt-2-False-human, lines 23–25, 27 and 30–32.
version (unittest) package(cydo) enum claudeTwoSendMergeFixture = q"JSONL
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-25T14:22:46.935Z","sessionId":"0ff13be1-89bf-4350-91df-7b3539acf68b","content":"reply with text 1"}
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-25T14:22:46.935Z","sessionId":"0ff13be1-89bf-4350-91df-7b3539acf68b","content":"reply with text 2"}
{"parentUuid":"2ef00701-dfb7-449f-8465-4e9784b22ff2","isSidechain":false,"promptId":"d15e1c85-bd65-480d-a298-0bbce51a5ccf","type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"The user doesn't want to proceed with this tool use. The tool use was rejected (eg. if it was a file edit, the new_string was NOT written to the file). STOP what you are doing and wait for the user to tell you how to proceed. Correction to the text above: this call was stopped while running, not refused before it ran. It may have run in part or in full, and its changes may have been written. No permission prompt was involved. Work it started elsewhere (a remote command, a background process) may still be running, so check before starting the same work again. The instruction to stop and wait still stands.","is_error":true,"tool_use_id":"toolu_mock_00002"}]},"uuid":"b03347be-3760-4ff9-8608-278fec06e195","timestamp":"2026-11-25T14:22:46.944Z","toolUseResult":"User rejected tool use","toolDenialKind":"user-rejected","sourceToolAssistantUUID":"2ef00701-dfb7-449f-8465-4e9784b22ff2","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49187/merged-runs/330-interrupt-2-False-human/cwd","sessionId":"0ff13be1-89bf-4350-91df-7b3539acf68b","version":"2.1.330","gitBranch":"HEAD"}
{"parentUuid":"e1c14e6f-0fd9-4699-8195-7accbcca2fc4","isSidechain":false,"promptId":"d15e1c85-bd65-480d-a298-0bbce51a5ccf","type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]},"uuid":"d99ca631-6705-46d6-b795-88e672727c70","timestamp":"2026-11-25T14:22:46.947Z","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49187/merged-runs/330-interrupt-2-False-human/cwd","sessionId":"0ff13be1-89bf-4350-91df-7b3539acf68b","version":"2.1.330","gitBranch":"HEAD"}
{"type":"queue-operation","operation":"dequeue","timestamp":"2026-11-25T14:22:46.953Z","sessionId":"0ff13be1-89bf-4350-91df-7b3539acf68b"}
{"type":"queue-operation","operation":"dequeue","timestamp":"2026-11-25T14:22:46.953Z","sessionId":"0ff13be1-89bf-4350-91df-7b3539acf68b"}
{"parentUuid":"d99ca631-6705-46d6-b795-88e672727c70","isSidechain":false,"promptId":"30fa92f3-3a40-4b95-8b26-cbd3c3b2b914","type":"user","message":{"role":"user","content":"reply with text 1\nreply with text 2"},"uuid":"00000000-0000-4000-8000-000000000002","timestamp":"2026-11-25T14:22:46.960Z","permissionMode":"bypassPermissions","origin":{"kind":"human"},"promptSource":"sdk","turnOrigin":"human","turnPosition":{"promptIndex":2,"turnIndex":2},"mergedSendUuids":["00000000-0000-4000-8000-000000000001"],"turnAttributionKey":"00000000-0000-4000-8000-000000000002","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49187/merged-runs/330-interrupt-2-False-human/cwd","sessionId":"0ff13be1-89bf-4350-91df-7b3539acf68b","version":"2.1.330","gitBranch":"HEAD"}
JSONL";

@("Claude queue resolves both interrupted sends at the merged echo")
unittest
{
	auto result = classifyClaudeQueueRecords(claudeTwoSendMergeFixture, null);
	enum first = "00000000-0000-4000-8000-000000000001";
	enum last = "00000000-0000-4000-8000-000000000002";
	with (ClaudeQueueOutcomeKind)
		assert(result.outcomes == [
			1: ClaudeQueueOutcome(turnStart, 7, last, 5),
			2: ClaudeQueueOutcome(turnStart, 7, last, 6),
		]);
	assert(result.mergedSendUuids == [7: [first]]);
}

@("Claude queue resolves a three-send merge in one turn")
unittest
{
	// 330-interrupt-3-False, lines 23–26, 28 and 31–34.
	auto content = q"JSONL
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-25T14:20:07.907Z","sessionId":"d42f1189-343c-4fe8-bdb0-67f0761539e8","content":"reply with text 1"}
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-25T14:20:07.909Z","sessionId":"d42f1189-343c-4fe8-bdb0-67f0761539e8","content":"reply with text 2"}
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-25T14:20:07.952Z","sessionId":"d42f1189-343c-4fe8-bdb0-67f0761539e8","content":"reply with text 3"}
{"parentUuid":"ff2f5a6e-d39b-4be4-890e-51deae4f8124","isSidechain":false,"promptId":"0fcc1d05-9167-4ef5-9944-db14eecf3790","type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"The user doesn't want to proceed with this tool use. The tool use was rejected (eg. if it was a file edit, the new_string was NOT written to the file). STOP what you are doing and wait for the user to tell you how to proceed. Correction to the text above: this call was stopped while running, not refused before it ran. It may have run in part or in full, and its changes may have been written. No permission prompt was involved. Work it started elsewhere (a remote command, a background process) may still be running, so check before starting the same work again. The instruction to stop and wait still stands.","is_error":true,"tool_use_id":"toolu_mock_00003"}]},"uuid":"c8134664-f41a-415c-b073-55454503fc55","timestamp":"2026-11-25T14:20:07.970Z","toolUseResult":"User rejected tool use","toolDenialKind":"user-rejected","sourceToolAssistantUUID":"ff2f5a6e-d39b-4be4-890e-51deae4f8124","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49187/merged-runs/330-interrupt-3-False/cwd","sessionId":"d42f1189-343c-4fe8-bdb0-67f0761539e8","version":"2.1.330","gitBranch":"HEAD"}
{"parentUuid":"43e906bf-77f5-4310-b68c-fd036694966f","isSidechain":false,"promptId":"0fcc1d05-9167-4ef5-9944-db14eecf3790","type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]},"uuid":"efc7eee6-f98f-4d86-b8d8-08fa9902ba18","timestamp":"2026-11-25T14:20:07.975Z","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49187/merged-runs/330-interrupt-3-False/cwd","sessionId":"d42f1189-343c-4fe8-bdb0-67f0761539e8","version":"2.1.330","gitBranch":"HEAD"}
{"type":"queue-operation","operation":"dequeue","timestamp":"2026-11-25T14:20:07.990Z","sessionId":"d42f1189-343c-4fe8-bdb0-67f0761539e8"}
{"type":"queue-operation","operation":"dequeue","timestamp":"2026-11-25T14:20:07.990Z","sessionId":"d42f1189-343c-4fe8-bdb0-67f0761539e8"}
{"type":"queue-operation","operation":"dequeue","timestamp":"2026-11-25T14:20:07.990Z","sessionId":"d42f1189-343c-4fe8-bdb0-67f0761539e8"}
{"parentUuid":"efc7eee6-f98f-4d86-b8d8-08fa9902ba18","isSidechain":false,"promptId":"841b5506-cde7-4321-b74a-e0a5ece8ebf6","type":"user","message":{"role":"user","content":"reply with text 1\nreply with text 2\nreply with text 3"},"uuid":"00000000-0000-4000-8000-000000000003","timestamp":"2026-11-25T14:20:08.001Z","permissionMode":"bypassPermissions","promptSource":"sdk","turnOrigin":"sdk","turnPosition":{"promptIndex":0,"turnIndex":2},"mergedSendUuids":["00000000-0000-4000-8000-000000000001","00000000-0000-4000-8000-000000000002"],"turnAttributionKey":"00000000-0000-4000-8000-000000000003","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49187/merged-runs/330-interrupt-3-False/cwd","sessionId":"d42f1189-343c-4fe8-bdb0-67f0761539e8","version":"2.1.330","gitBranch":"HEAD"}
JSONL";
	auto result = classifyClaudeQueueRecords(content, null);
	enum first = "00000000-0000-4000-8000-000000000001";
	enum second = "00000000-0000-4000-8000-000000000002";
	enum last = "00000000-0000-4000-8000-000000000003";
	with (ClaudeQueueOutcomeKind)
		assert(result.outcomes == [
			1: ClaudeQueueOutcome(turnStart, 9, last, 6),
			2: ClaudeQueueOutcome(turnStart, 9, last, 7),
			3: ClaudeQueueOutcome(turnStart, 9, last, 8),
		]);
	assert(result.mergedSendUuids == [9: [first, second]]);
}

@("Claude queue keeps a burst's first turn separate from the later merge")
unittest
{
	// 330-burst-3-False, lines 1–5 and 25–27.
	auto content = q"JSONL
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-25T14:19:39.275Z","sessionId":"917b218a-5e19-494b-9937-4ad3b016c631","content":"reply with text 1"}
{"type":"queue-operation","operation":"dequeue","timestamp":"2026-11-25T14:19:39.276Z","sessionId":"917b218a-5e19-494b-9937-4ad3b016c631"}
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-25T14:19:39.282Z","sessionId":"917b218a-5e19-494b-9937-4ad3b016c631","content":"reply with text 2"}
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-25T14:19:39.285Z","sessionId":"917b218a-5e19-494b-9937-4ad3b016c631","content":"reply with text 3"}
{"parentUuid":null,"isSidechain":false,"promptId":"5715c8e6-89b0-4f7f-b1fb-a0538039204c","type":"user","message":{"role":"user","content":"reply with text 1"},"uuid":"00000000-0000-4000-8000-000000000001","timestamp":"2026-11-25T14:19:39.312Z","permissionMode":"bypassPermissions","promptSource":"sdk","turnOrigin":"sdk","turnPosition":{"promptIndex":0,"turnIndex":1},"turnAttributionKey":"00000000-0000-4000-8000-000000000001","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49187/merged-runs/330-burst-3-False/cwd","sessionId":"917b218a-5e19-494b-9937-4ad3b016c631","version":"2.1.330","gitBranch":"HEAD"}
{"type":"queue-operation","operation":"dequeue","timestamp":"2026-11-25T14:19:39.385Z","sessionId":"917b218a-5e19-494b-9937-4ad3b016c631"}
{"type":"queue-operation","operation":"dequeue","timestamp":"2026-11-25T14:19:39.385Z","sessionId":"917b218a-5e19-494b-9937-4ad3b016c631"}
{"parentUuid":"5b72e327-b88e-4c17-8c98-c6f08c0b99be","isSidechain":false,"promptId":"ae151971-753a-43b4-844e-db081b43c46a","type":"user","message":{"role":"user","content":"reply with text 2\nreply with text 3"},"uuid":"00000000-0000-4000-8000-000000000003","timestamp":"2026-11-25T14:19:39.392Z","permissionMode":"bypassPermissions","promptSource":"sdk","turnOrigin":"sdk","turnPosition":{"promptIndex":0,"turnIndex":2},"mergedSendUuids":["00000000-0000-4000-8000-000000000002"],"turnAttributionKey":"00000000-0000-4000-8000-000000000003","userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49187/merged-runs/330-burst-3-False/cwd","sessionId":"917b218a-5e19-494b-9937-4ad3b016c631","version":"2.1.330","gitBranch":"HEAD"}
JSONL";
	auto result = classifyClaudeQueueRecords(content, null);
	enum first = "00000000-0000-4000-8000-000000000001";
	enum second = "00000000-0000-4000-8000-000000000002";
	enum last = "00000000-0000-4000-8000-000000000003";
	with (ClaudeQueueOutcomeKind)
	{
		assert(result.outcomes == [
			1: ClaudeQueueOutcome(turnStart, 5, first, 2),
			3: ClaudeQueueOutcome(turnStart, 8, last, 6),
			4: ClaudeQueueOutcome(turnStart, 8, last, 7),
		]);
	}
	assert(result.mergedSendUuids == [8: [second]]);
}

@("Claude queue preserves the send UUID of each absorbed steering message")
unittest
{
	// 330-steer-2-False-human, lines 23–25 and 28–29.
	auto content = q"JSONL
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-25T14:22:47.768Z","sessionId":"2015d538-a275-491f-90f4-988b6423bf3e","content":"reply with text 1"}
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-25T14:22:47.769Z","sessionId":"2015d538-a275-491f-90f4-988b6423bf3e","content":"reply with text 2"}
{"parentUuid":"333b7d26-cdb4-4354-94d1-b9e30d42cd18","isSidechain":false,"promptId":"11cc328c-3663-4f10-92c0-8b9bef3c3369","type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_mock_00004","type":"tool_result","content":"(Bash completed with no output)","is_error":false}]},"uuid":"7b860c0a-eb31-4252-a0b3-e76876bda275","timestamp":"2026-11-25T14:22:49.230Z","toolUseResult":{"stdout":"","stderr":"","interrupted":false,"isImage":false,"noOutputExpected":false},"sandboxed":false,"sourceToolAssistantUUID":"333b7d26-cdb4-4354-94d1-b9e30d42cd18","permissionDecision":{"decision":"accept","source":"config","reasonType":"mode"},"userType":"external","entrypoint":"sdk-cli","cwd":"/mnt/2020-nvme-2t-raid/@fastscratch/vladimir/moved/home/vladimir/work/.cydo/tasks/49187/merged-runs/330-steer-2-False-human/cwd","sessionId":"2015d538-a275-491f-90f4-988b6423bf3e","version":"2.1.330","gitBranch":"HEAD"}
{"type":"queue-operation","operation":"remove","timestamp":"2026-11-25T14:22:49.245Z","sessionId":"2015d538-a275-491f-90f4-988b6423bf3e","content":"reply with text 1","reason":"absorbed_mid_turn","commandUuid":"00000000-0000-4000-8000-000000000001","deliveryId":"042615af-f47a-4ee2-82fc-c9950b5e0fd7"}
{"type":"queue-operation","operation":"remove","timestamp":"2026-11-25T14:22:49.245Z","sessionId":"2015d538-a275-491f-90f4-988b6423bf3e","content":"reply with text 2","reason":"absorbed_mid_turn","commandUuid":"00000000-0000-4000-8000-000000000002","deliveryId":"d734beef-ebf8-4cb7-ab2a-a6ac731f2c17"}
JSONL";
	auto result = classifyClaudeQueueRecords(content, null);
	enum first = "00000000-0000-4000-8000-000000000001";
	enum second = "00000000-0000-4000-8000-000000000002";
	with (ClaudeQueueOutcomeKind)
	{
		assert(result.outcomes == [
			1: ClaudeQueueOutcome(steering, 4, first),
			2: ClaudeQueueOutcome(steering, 5, second),
		]);
	}
	assert(result.mergedSendUuids.length == 0);
}

@("Claude queue settles a withdrawal before consuming a later merge")
unittest
{
	import std.array : join;

	auto content = [
		`{"type":"user","version":"2.1.330","uuid":"initial","message":{"role":"user","content":"initial"}}`,
		`{"type":"queue-operation","operation":"enqueue","content":"A"}`,
		`{"type":"queue-operation","operation":"enqueue","content":"B"}`,
		`{"type":"queue-operation","operation":"dequeue"}`,
		`{"type":"queue-operation","operation":"enqueue","content":"C"}`,
		`{"type":"queue-operation","operation":"dequeue"}`,
		`{"type":"queue-operation","operation":"dequeue"}`,
		`{"type":"user","version":"2.1.330","uuid":"00000000-0000-4000-8000-000000000002","mergedSendUuids":["00000000-0000-4000-8000-000000000001"],"message":{"role":"user","content":"B\nC"}}`,
	].join("\n");

	auto result = classifyClaudeQueueRecords(content, null);
	with (ClaudeQueueOutcomeKind)
	{
		// The anonymous withdrawal is attributed to the latest eligible
		// enqueue, so the provisional B row is dropped as cancelled.
		assert(result.outcomes == [
			2: ClaudeQueueOutcome(turnStart, 8, "00000000-0000-4000-8000-000000000002", 6),
			3: ClaudeQueueOutcome(cancelled, 4),
			5: ClaudeQueueOutcome(turnStart, 8, "00000000-0000-4000-8000-000000000002", 7),
		]);
	}
	assert(result.mergedSendUuids == [8: ["00000000-0000-4000-8000-000000000001"]]);
}

@("Claude identified steering takes priority over anonymous dequeue attribution")
unittest
{
	import std.array : join;
	import cydo.foundation.json : toJson;

	string enqueue(string text)
	{
		return `{"type":"queue-operation","operation":"enqueue","content":` ~ toJson(text) ~ "}";
	}

	string echo(string text, string uuid)
	{
		return `{"type":"user","uuid":` ~ toJson(uuid)
			~ `,"message":{"role":"user","content":` ~ toJson(text) ~ "}}";
	}

	string absorb(string text, string uuid)
	{
		return `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":`
			~ toJson(text) ~ `,"commandUuid":` ~ toJson(uuid) ~ "}";
	}

	enum intro = `{"type":"user","version":"2.1.330","message":{"role":"user","content":"intro"}}`;
	enum dequeue = `{"type":"queue-operation","operation":"dequeue"}`;
	enum assistant = `{"type":"assistant","message":{"model":"claude","content":[]}}`;

	auto rows = [intro, enqueue("A"), enqueue("B"), dequeue];
	foreach (separator; [cast(string[]) null, [assistant]])
	{
		auto history = rows ~ separator ~ [absorb("B", "00000000-0000-4000-8000-000000000012")];
		auto outcomes = classifyClaudeQueueRecords(history.join("\n"), null).outcomes;
		assert(outcomes[2] == ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 4));
		auto steering = outcomes[3];
		assert(steering == ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering,
			cast(int) history.length, "00000000-0000-4000-8000-000000000012"));
		assert(ClaudeCodeAgent.parseHistoryRow(history[2]).queue.content == "B");
	}

	with (ClaudeQueueOutcomeKind)
	{
		// The echo text picks B and the withdrawal takes A.
		auto acrossEcho = [intro, enqueue("A"), enqueue("B"), enqueue("C"),
			dequeue, assistant, dequeue, echo("B", "00000000-0000-4000-8000-000000000012"), absorb("C", "00000000-0000-4000-8000-000000000013")];
		assert(classifyClaudeQueueRecords(acrossEcho.join("\n"), null).outcomes == [
			2: ClaudeQueueOutcome(cancelled, 5),
			3: ClaudeQueueOutcome(turnStart, 8, "00000000-0000-4000-8000-000000000012", 7),
			4: ClaudeQueueOutcome(steering, 9, "00000000-0000-4000-8000-000000000013"),
		]);

		// A later enqueue is ineligible for an earlier withdrawal.
		auto laterEnqueue = [intro, enqueue("A"), dequeue, assistant, enqueue("B"),
			dequeue, echo("B", "00000000-0000-4000-8000-000000000012")];
		assert(classifyClaudeQueueRecords(laterEnqueue.join("\n"), null).outcomes == [
			2: ClaudeQueueOutcome(cancelled, 3),
			5: ClaudeQueueOutcome(turnStart, 7, "00000000-0000-4000-8000-000000000012", 6),
		]);

		// The earlier echo needs the only enqueue then eligible, even with
		// another same-text enqueue and an identified remove later.
		auto duplicate = [intro, enqueue("X"), dequeue, echo("X", "00000000-0000-4000-8000-000000000014"),
			enqueue("X"), absorb("X", "00000000-0000-4000-8000-000000000015")];
		assert(classifyClaudeQueueRecords(duplicate.join("\n"), null).outcomes == [
			2: ClaudeQueueOutcome(turnStart, 4, "00000000-0000-4000-8000-000000000014", 3),
			5: ClaudeQueueOutcome(steering, 6, "00000000-0000-4000-8000-000000000015"),
		]);

		auto bothQueued = [intro, enqueue("X"), enqueue("X"), dequeue,
			echo("X", "00000000-0000-4000-8000-000000000014"), absorb("X", "00000000-0000-4000-8000-000000000015")];
		assert(classifyClaudeQueueRecords(bothQueued.join("\n"), null).outcomes == [
			2: ClaudeQueueOutcome(turnStart, 5, "00000000-0000-4000-8000-000000000014", 4),
			3: ClaudeQueueOutcome(steering, 6, "00000000-0000-4000-8000-000000000015"),
		]);

		// With no earlier deadline, the oldest same-text send still wins.
		auto noDeadline = [intro, enqueue("X"), enqueue("Y"), enqueue("X"),
			absorb("X", "00000000-0000-4000-8000-000000000014")];
		assert(classifyClaudeQueueRecords(noDeadline.join("\n"), null).outcomes == [
			2: ClaudeQueueOutcome(steering, 5, "00000000-0000-4000-8000-000000000014"),
			3: ClaudeQueueOutcome(queued, 0),
			4: ClaudeQueueOutcome(queued, 0),
		]);

		// The echo text picks B and the withdrawal takes A.
		auto laterDuplicate = [intro, enqueue("A"), enqueue("B"), enqueue("X"),
			dequeue, assistant, dequeue, echo("B", "00000000-0000-4000-8000-000000000012"), enqueue("X"), absorb("X", "00000000-0000-4000-8000-000000000014")];
		assert(classifyClaudeQueueRecords(laterDuplicate.join("\n"), null).outcomes == [
			2: ClaudeQueueOutcome(cancelled, 5),
			3: ClaudeQueueOutcome(turnStart, 8, "00000000-0000-4000-8000-000000000012", 7),
			4: ClaudeQueueOutcome(steering, 10, "00000000-0000-4000-8000-000000000014"),
			9: ClaudeQueueOutcome(queued, 0),
		]);

		// Choosing the older A would leave B as the only candidate
		// for the withdrawal and starve the later identified B remove.
		auto laterSteering = [intro, enqueue("A"), enqueue("B"), dequeue,
			enqueue("A"), absorb("A", "00000000-0000-4000-8000-000000000011"), absorb("B", "00000000-0000-4000-8000-000000000012")];
		assert(classifyClaudeQueueRecords(laterSteering.join("\n"), null).outcomes == [
			2: ClaudeQueueOutcome(cancelled, 4),
			3: ClaudeQueueOutcome(steering, 7, "00000000-0000-4000-8000-000000000012"),
			5: ClaudeQueueOutcome(steering, 6, "00000000-0000-4000-8000-000000000011"),
		]);
	}
}

@("Claude queue rejects claims with no complete chronological attribution")
unittest
{
	import std.array : join;
	import std.exception : assertThrown;

	enum enqueue = `{"type":"queue-operation","operation":"enqueue","version":"2.1.330","content":"A"}`;
	enum dequeue = `{"type":"queue-operation","operation":"dequeue"}`;
	enum absorbA = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"A","commandUuid":"00000000-0000-4000-8000-00000000000a"}`;
	enum absorbB = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"B","commandUuid":"00000000-0000-4000-8000-00000000000b"}`;
	enum merge = `{"type":"user","uuid":"00000000-0000-4000-8000-000000000002","mergedSendUuids":["00000000-0000-4000-8000-000000000001"],"message":{"content":"A\nB"}}`;
	enum unidentifiedMerge = `{"type":"user","mergedSendUuids":["00000000-0000-4000-8000-000000000001"],"message":{"content":"A\nB"}}`;

	enum assistant = `{"type":"assistant","message":{"model":"claude","content":[]}}`;
	enum pop = `{"type":"queue-operation","operation":"popAll","content":"B"}`;
	foreach (rows; [[enqueue, pop], [enqueue, dequeue, dequeue, assistant, merge], [enqueue, absorbB], [enqueue, dequeue, dequeue, merge],
		[enqueue, dequeue, absorbA], [enqueue, enqueue, dequeue, dequeue, unidentifiedMerge]])
		assertThrown!ClaudeHistoryError(classifyClaudeQueueRecords(rows.join("\n"), null));
}

@("Claude queue replays a direct prompt with whitespace-only merge membership")
unittest
{
	enum content = q"JSONL
{"type":"user","uuid":"ordinary-user","mergedSendUuids":[ ],"message":{"role":"user","content":"direct prompt"}}
JSONL";
	auto result = classifyClaudeQueueRecords(content, null);
	assert(result.outcomes.length == 0);
	assert(result.mergedSendUuids.length == 0);
}

@("Claude queue matching agrees with exhaustive search on bounded histories")
unittest
{
	import std.algorithm : max, min;
	import std.random : Mt19937, uniform;
	import std.array : join;

	enum intro = `{"type":"user","version":"2.1.330","message":{"content":"initial"}}`;
	static immutable alphabet = [
		`{"type":"queue-operation","operation":"enqueue","content":"A"}`,
		`{"type":"queue-operation","operation":"enqueue","content":"B"}`,
		`{"type":"queue-operation","operation":"dequeue"}`,
		`{"type":"user","uuid":"echo","message":{"content":"B"}}`,
		`{"type":"user","uuid":"00000000-0000-4000-8000-000000000002","mergedSendUuids":["00000000-0000-4000-8000-000000000001"],"message":{"content":"A\nB"}}`,
		`{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"A","commandUuid":"00000000-0000-4000-8000-00000000000a"}`,
		`{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"B","commandUuid":"00000000-0000-4000-8000-00000000000b"}`,
		`{"type":"assistant","message":{"model":"claude","content":[]}}`,
		`{"type":"assistant","message":{"model":"<synthetic>","content":[]}}`,
		`{"type":"queue-operation","operation":"popAll","content":"A"}`,
		`{"type":"user","uuid":"00000000-0000-4000-8000-00000000000d","isMeta":true,"origin":{"kind":"peer"},"message":{"content":"wrapped"}}`,
		`{"type":"user","uuid":"00000000-0000-4000-8000-00000000000d","isMeta":true,"message":{"content":"A"}}`,
	];

	struct OmissionStats
	{
		size_t minimum = size_t.max;
		size_t atBest = size_t.max;
		size_t maxAtBest;
	}

	size_t needsRelaxation, evidenceBeatsOmission, alternateBeatsOmission;

	size_t[] bruteForce(const Entry[] enqueues, const Claim[] claims, out OmissionStats stats)
	{
		size_t[] ordered;
		foreach (withdrawal; [false, true])
			foreach (i, claim; claims)
				if ((claim.kind == ClaimKind.withdrawal) == withdrawal)
					ordered ~= i;

		auto used = new bool[enqueues.length];
		auto chosen = new size_t[claims.length];
		size_t[] best;
		size_t bestPenalty = size_t.max;

		// Traverse rank vectors in order, so ties retain the first assignment.
		void visit(size_t pos, size_t penalty, size_t omissions)
		{
			if (pos == ordered.length)
			{
				stats.minimum = min(stats.minimum, omissions);
				if (penalty < bestPenalty)
					stats.maxAtBest = omissions;
				else if (penalty == bestPenalty)
					stats.maxAtBest = max(stats.maxAtBest, omissions);
				if (penalty < bestPenalty || (penalty == bestPenalty && omissions < stats.atBest))
				{
					best = chosen.dup;
					bestPenalty = penalty;
					stats.atBest = omissions;
				}
				return;
			}

			auto i = ordered[pos];
			auto claim = claims[i];
			foreach (rank; 0 .. 3)
				foreach (offset; 0 .. enqueues.length)
				{
					auto j = claim.kind == ClaimKind.withdrawal ? enqueues.length - 1 - offset : offset;
					auto entry = enqueues[j];
					if (used[j] || entry.line >= claim.deadline || !claim.accepts(entry))
						continue;
					bool equal = entry.evidence == claim.evidence;
					bool first = equal || (!claim.preferText && !claim.isEvidenceConstrained)
						|| (entry.evidence.contentless && claim.acceptsOmittedContent && !claim.linkedTextSteering);
					bool omitted = claim.linkedTextSteering && entry.evidence.contentless && !equal;
					if (rank != (first ? 0 : omitted ? 2 : 1))
						continue;
					chosen[i] = j;
					used[j] = true;
					visit(pos + 1, penalty + !first, omissions + omitted);
					used[j] = false;
				}
		}

		visit(0, 0, 0);
		return best;
	}

	string[] history = [intro];
	void check()
	{
		auto content = history.join("\n");
		Entry[] enqueues;
		Claim[] claims;
		string[][int] merged;
		bool[int] duplicates;
		ClaudeHistoryError extractionError;
		try
			claims = extractClaims(history, enqueues, merged, duplicates);
		catch (ClaudeHistoryError error)
			extractionError = error;

		ClaudeQueueOutcome[int] actual;
		ClaudeHistoryError rejected;
		try
			actual = classifyClaudeQueueRecords(content, null).outcomes;
		catch (ClaudeHistoryError error)
			rejected = error;
		if (extractionError !is null)
		{
			assert(rejected !is null && rejected.physicalLine == extractionError.physicalLine
				&& rejected.field == extractionError.field, content);
			return;
		}

		OmissionStats stats;
		OmissionStats unused;
		auto match = bruteForce(enqueues, claims, stats);
		if (match is null && claims.length)
		{
			assert(rejected !is null, content);
			foreach (i, claim; claims)
				if (bruteForce(enqueues, claims[0 .. i + 1], unused) is null)
				{
					assert(rejected.physicalLine.get == claim.outcomeLine
						&& rejected.field == (claim.isEvidenceConstrained ? "content" : "operation"), content);
					return;
				}
			assert(0, "an infeasible full history must have an infeasible prefix");
		}
		assert(rejected is null, content);
		ClaudeQueueOutcome[int] expected;
		foreach (entry; enqueues)
			expected[entry.line] = ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued);
		foreach (i, claim; claims)
			expected[enqueues[match[i]].line] = ClaudeQueueOutcome(
				claim.outcomeKind, claim.outcomeLine, claim.nativeUuid,
				claim.kind == ClaimKind.consumption ? claim.deadline : 0, claim.nativeOrigin, claim.originLine);
		assert(actual == expected, content);
		needsRelaxation += stats.minimum > 0;
		evidenceBeatsOmission += stats.atBest > stats.minimum;
		if (stats.maxAtBest > stats.atBest)
			foreach (i, claim; claims)
				if (claim.linkedTextSteering && claim.acceptance(enqueues[match[i]]) == Claim.Acceptance.alternate)
				{
					++alternateBeatsOmission;
					break;
				}
	}

	enum omittedEnqueue = `{"type":"queue-operation","operation":"enqueue"}`;
	enum textAttachmentA = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"00000000-0000-4000-8000-00000000000a","prompt":"A"}}`;
	enum textAttachmentB = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"00000000-0000-4000-8000-00000000000b","prompt":"B"}}`;

	void enumerate(size_t remaining, const(string)[] rows, bool linkedTextOnly = false)
	{
		import std.algorithm : canFind;
		// The steering alphabet adds cases where relaxed eligibility can matter.
		if (!linkedTextOnly || (history.canFind(omittedEnqueue)
			&& ((history.canFind(alphabet[5]) && history.canFind(textAttachmentA))
				|| (history.canFind(alphabet[6]) && history.canFind(textAttachmentB)))))
			check();
		if (remaining == 0)
			return;
		foreach (row; rows)
		{
			history ~= row;
			enumerate(remaining - 1, rows, linkedTextOnly);
			history.length--;
		}
	}


	enumerate(5, alphabet[0 .. $ - 3]);
	enumerate(4, alphabet);

	enum attachmentA = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"00000000-0000-4000-8000-00000000000a","prompt":[{"type":"text","text":"A"}]}}`;
	enum attachmentB = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"00000000-0000-4000-8000-00000000000b","prompt":[{"type":"text","text":"B"}]}}`;
	enumerate(6, [alphabet[0], alphabet[5], alphabet[6], omittedEnqueue, attachmentA, attachmentB]);

	enum hopRaw = `"<cross-session-message from=\"uds:a\" hop-chain=\"9b849f5b72e29d0431960dd2\">\nB\n</cross-session-message>"`;
	enum hopStripped = `"<cross-session-message from=\"uds:a\">\nB\n</cross-session-message>"`;
	enumerate(5, [
		`{"type":"queue-operation","operation":"enqueue","content":` ~ hopRaw ~ "}",
		`{"type":"queue-operation","operation":"enqueue","content":` ~ hopStripped ~ "}",
		`{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":` ~ hopStripped
			~ `,"commandUuid":"00000000-0000-4000-8000-00000000000a"}`,
		`{"type":"queue-operation","operation":"popAll","content":` ~ hopStripped ~ "}",
		`{"type":"queue-operation","operation":"popAll","content":` ~ hopRaw ~ "}",
		`{"type":"queue-operation","operation":"dequeue"}`,
	]);

	enum rawEnqueue = `{"type":"queue-operation","operation":"enqueue","content":` ~ hopRaw ~ "}";
	enum strippedRemove = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":` ~ hopStripped
		~ `,"commandUuid":"00000000-0000-4000-8000-00000000000a"}`;
	enum strippedAttachment = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"00000000-0000-4000-8000-00000000000a","prompt":`
		~ hopStripped ~ "}}";
	enum rawEcho = `{"type":"user","uuid":"echo","message":{"role":"user","content":` ~ hopRaw ~ "}}";
	foreach (enqueues; [[rawEnqueue, omittedEnqueue], [omittedEnqueue, rawEnqueue]])
	{
		history = [intro] ~ enqueues;
		enumerate(5, [strippedRemove, strippedAttachment, alphabet[2], rawEcho]);
	}
	history = [intro];

	auto steeringAlphabet = [alphabet[0], alphabet[1], omittedEnqueue, alphabet[2], alphabet[5], alphabet[6],
		textAttachmentA, textAttachmentB, attachmentA, attachmentB];
	enumerate(5, steeringAlphabet, true);

	auto random = Mt19937(67604);
	foreach (_; 0 .. 5_000)
	{
		history.length = 1;
		foreach (row; 0 .. uniform(6, 11, random))
			history ~= steeringAlphabet[uniform(0, steeringAlphabet.length, random)];
		check();
	}
	enum rawB = `"<cross-session-message from=\"uds:a\" hop-chain=\"779a4b4aae511b0823547546\">\nB\n</cross-session-message>"`;
	enum rawRemove = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":` ~ hopRaw
		~ `,"commandUuid":"00000000-0000-4000-8000-00000000000b"}`;
	enum rawAttachment = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"00000000-0000-4000-8000-00000000000b","prompt":`
		~ hopRaw ~ "}}";
	enum pop = `{"type":"queue-operation","operation":"popOne","content":` ~ hopStripped ~ "}";
	enum echoB = `{"type":"user","uuid":"echo-b","message":{"role":"user","content":` ~ rawB ~ "}}";
	auto mixed = [[omittedEnqueue], [rawEnqueue],
		[`{"type":"queue-operation","operation":"enqueue","content":` ~ hopStripped ~ "}"],
		[`{"type":"queue-operation","operation":"enqueue","content":` ~ rawB ~ "}"],
		[strippedRemove, strippedAttachment], [rawRemove, rawAttachment], [pop],
		[alphabet[2]], [rawEcho], [echoB], [alphabet[7]]];
	foreach (_; 0 .. 10_000)
	{
		history.length = 1;
		foreach (row; 0 .. uniform(4, 12, random))
			history ~= mixed[uniform(0, mixed.length, random)];
		check();
	}
	assert(needsRelaxation > 300);
	assert(evidenceBeatsOmission > 0);
	assert(alternateBeatsOmission > 0);
}


@("Claude queue attributes every previously failing generated modern history")
unittest
{
	import std.array : join;
	import std.string : split;
	import cydo.foundation.json : toJson;

	enum intro = `{"type":"user","version":"2.1.330","message":{"content":"initial"}}`;
	enum histories = q"HISTORIES
		abd0aAB abd1aAB abd2aAB abd3aAB abd4aAB abd5aAB abda0AB abda1AB
		abda2AB abda3AB abda4AB abda5AB abdaAB abdas0AB abdas1AB abdas2AB
		abdas3AB abdas4AB abdas5AB abdbBA abdr6aAB abdr6bBA abdr7aAB abdr7bBA
		abdra6AB abdra7AB abdraAB abdrb6BA abdrb7BA abdrbBA abds0aAB abds1aAB
		abds2aAB abds3aAB abds4aAB abds5aAB abdsa0AB abdsa1AB abdsa2AB abdsa3AB
		abdsa4AB abdsa5AB abdsaAB abdsbBA bad0bBA bad1bBA bad2bBA bad3bBA
		bad4bBA bad5bBA badaAB badb0BA badb1BA badb2BA badb3BA badb4BA
		badb5BA badbBA badbs0BA badbs1BA badbs2BA badbs3BA badbs4BA badbs5BA
		badr6aAB badr6bBA badr7aAB badr7bBA badra6AB badra7AB badraAB badrb6BA
		badrb7BA badrbBA bads0bBA bads1bBA bads2bBA bads3bBA bads4bBA bads5bBA
		badsaAB badsb0BA badsb1BA badsb2BA badsb3BA badsb4BA badsb5BA badsbBA
HISTORIES";
	foreach (history; histories.split)
	{
		string[] rows = [intro];
		foreach (symbol; history)
			switch (symbol)
			{
			case 'a', 'b':
				rows ~= `{"type":"queue-operation","operation":"enqueue","content":`
					~ toJson(symbol == 'a' ? "A" : "B") ~ "}";
				break;
			case 'A', 'B':
				rows ~= `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","commandUuid":"00000000-0000-4000-8000-00000000000c","content":`
					~ toJson(symbol == 'A' ? "A" : "B") ~ "}";
				break;
			case 'd':
				rows ~= `{"type":"queue-operation","operation":"dequeue"}`;
				break;
			case 'r', 's':
				rows ~= `{"type":"assistant","message":{"model":`
					~ toJson(symbol == 'r' ? "claude" : "<synthetic>") ~ `,"content":[]}}`;
				break;
			default:
				auto index = symbol - '0';
				assert(index >= 0 && index < 8);
				rows ~= (index % 2 == 0 ? `{"type":"user"` : `{"type":"user","uuid":"echo"`)
					~ `,"message":{"content":` ~ toJson(["A", "B", "C", "intro"][index / 2]) ~ "}}";
				break;
			}
		classifyClaudeQueueRecords(rows.join("\n"), null);
	}
}

@("Claude queue recognizes corroborated deliveries and editor transfers")
unittest
{
	import std.array : join;
	import std.string : split;
	import cydo.foundation.json : toJson;

	void check(string version_, string records, ClaudeQueueOutcome[int] expected)
	{
		string[] rows = [`{"type":"system","version":` ~ toJson(version_) ~ "}"];
		foreach (record; records.split)
		{
			const text = record.length > 1 ? record[1 .. $] : "";
			const quoted = toJson(text);
			switch (record[0])
			{
			case 'E':
			case 'P':
			case 'O':
				const operation = record[0] == 'E' ? "enqueue" : record[0] == 'P' ? "popAll" : "popOne";
				rows ~= `{"type":"queue-operation","operation":` ~ toJson(operation)
					~ `,"content":` ~ quoted ~ "}";
				break;
			case 'D':
				rows ~= `{"type":"queue-operation","operation":"dequeue"}`;
				break;
			case 'A':
				rows ~= `{"type":"assistant","message":{"model":"claude","stop_reason":"end_turn","content":[]}}`;
				break;
			case 'U':
				rows ~= `{"type":"system","subtype":"turn_duration"}`;
				break;
			case 'S':
				rows ~= `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":`
					~ quoted ~ `,"commandUuid":"00000000-0000-4000-8000-00000000000f"}`;
				break;
			case 'Q':
			case 'T':
			case 'M':
			case 'H':
				const attributes = record[0] == 'H' ? `"isMeta":true,"origin":{"kind":"peer"},`
					: record[0] == 'M' ? `"isMeta":true,` : record[0] == 'T'
					? `"promptSource":"typed",` : `"promptSource":"queued",`;
				auto identity = record[0] == 'H' || record[0] == 'M'
					? `"00000000-0000-4000-8000-000000000010"` : quoted;
				rows ~= `{"type":"user",` ~ attributes ~ `"uuid":` ~ identity
					~ `,"message":{"role":"user","content":` ~ quoted ~ "}}";
				break;
			default:
				assert(0);
			}
		}
		assert(classifyClaudeQueueRecords(rows.join("\n"), null).outcomes == expected, records);
	}

	with (ClaudeQueueOutcomeKind)
	{
		// R1: 79a5cab7:2779–2785.
		check("2.1.330", "EA D A A U QA", [2: ClaudeQueueOutcome(turnStart, 7, "A", 3)]);
		// R2: c3aac678:974–979.
		check("2.1.330", "EA D A QA", [2: ClaudeQueueOutcome(turnStart, 5, "A", 3)]);
		// R3: 79a5cab7:16716–16723.
		check("2.1.330", "EA PA EB D A QB",
			[2: ClaudeQueueOutcome(cancelled, 3), 4: ClaudeQueueOutcome(turnStart, 7, "B", 5)]);
		// R4: 79a5cab7:11833–11851.
		check("2.1.330", "EA PA EB SB",
			[2: ClaudeQueueOutcome(cancelled, 3), 4: ClaudeQueueOutcome(steering, 5, "00000000-0000-4000-8000-00000000000f")]);
		// R5: bdc805e8:238–248.
		check("2.1.330", "EA EB PA PB TA",
			[2: ClaudeQueueOutcome(cancelled, 4), 3: ClaudeQueueOutcome(cancelled, 5)]);
		// R6: 79a5cab7:5227–5229,11941–11946.
		check("2.1.330", "EA PA EB D QB",
			[2: ClaudeQueueOutcome(cancelled, 3), 4: ClaudeQueueOutcome(turnStart, 6, "B", 5)]);
		// R7: d02150fc:681–687. Also exercise popOne on an empty queue.
		check("2.1.3", "EA PA PA OA", [2: ClaudeQueueOutcome(cancelled, 3)]);
		// R8: bdc805e8:13943–13961.
		check("2.1.330", "EA EB D Hwrapper D Mreminder QB",
			[2: ClaudeQueueOutcome(turnStart, 5, "00000000-0000-4000-8000-000000000010", 4), 3: ClaudeQueueOutcome(turnStart, 8, "B", 6)]);
		// R9: bdc805e8:15210–15212.
		check("2.1.330", "EA D Hwrapper", [2: ClaudeQueueOutcome(turnStart, 4, "00000000-0000-4000-8000-000000000010", 3)]);
		// R10: e166f8fb:340–357.
		check("2.1.158", "EA EB D D A QA QB EC D A MC",
			[2: ClaudeQueueOutcome(turnStart, 7, "A", 5), 3: ClaudeQueueOutcome(turnStart, 8, "B", 4),
				9: ClaudeQueueOutcome(turnStart, 12, "00000000-0000-4000-8000-000000000010", 10)]);
		// R11: e166f8fb:420–429.
		check("2.1.158", "EA D MA TB", [2: ClaudeQueueOutcome(turnStart, 4, "00000000-0000-4000-8000-000000000010", 3)]);
		// R12: 20c3314a:679–693.
		check("2.1.158", "EA EB D D A U QA QB",
			[2: ClaudeQueueOutcome(turnStart, 8, "A", 5), 3: ClaudeQueueOutcome(turnStart, 9, "B", 4)]);
		// R13: 5142cb05:119–127.
		check("2.1.90", "EA EB D D A U TC",
			[2: ClaudeQueueOutcome(steering, 4), 3: ClaudeQueueOutcome(steering, 5)]);
		// R14: b0482eb1:45–50.
		check("2.1.330", "EA D EB QA",
			[2: ClaudeQueueOutcome(turnStart, 5, "A", 3), 4: ClaudeQueueOutcome(queued)]);
		// R15: 5615995b:64–112.
		check("2.1.158", "EA EB EC ED EE D D D A QA QB QC EF D QF EG D QG",
			[2: ClaudeQueueOutcome(turnStart, 11, "A", 9), 3: ClaudeQueueOutcome(turnStart, 12, "B", 8),
				4: ClaudeQueueOutcome(turnStart, 13, "C", 7), 5: ClaudeQueueOutcome(queued),
				6: ClaudeQueueOutcome(queued), 14: ClaudeQueueOutcome(turnStart, 16, "F", 15),
				17: ClaudeQueueOutcome(turnStart, 19, "G", 18)]);
		// R16: e5b9042f:357–365.
		check("2.1.330", "EA EB D A QB EC D QC",
			[2: ClaudeQueueOutcome(queued), 3: ClaudeQueueOutcome(turnStart, 6, "B", 4),
				7: ClaudeQueueOutcome(turnStart, 9, "C", 8)]);
	}
}

version (unittest)
{
	package(cydo) struct ClaudeQueueContextCase
	{
		string label, text, context;
		bool meta = true;
	}

	package(cydo) enum claudeQueueContextCases = [
		ClaudeQueueContextCase("matching caveat", `"<local-command-caveat>Context only</local-command-caveat>"`,
			`"message":{"role":"user","content":"<local-command-caveat>Context only</local-command-caveat>"}`),
		ClaudeQueueContextCase("peer-tagged caveat", `"queued"`,
			`"origin":{"kind":"peer"},"message":{"role":"user","content":"<local-command-caveat>Context only</local-command-caveat>"}`),
		ClaudeQueueContextCase("image companion", `""`,
			`"turnCompanion":true,"origin":{"kind":"peer"},"message":{"role":"user","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AA=="}}]}`),
		ClaudeQueueContextCase("image-only meta row with no queued text", `""`,
			`"message":{"role":"user","content":[{"type":"image","source":{"media_type":"image/png","data":"AA=="}}]}`),
		ClaudeQueueContextCase("meta row with all-empty text blocks", `"\n"`,
			`"message":{"role":"user","content":[{"type":"text","text":""},{"type":"text","text":""}]}`),
		ClaudeQueueContextCase("legacy local output", `"queued"`,
			`"message":{"role":"user","content":"<local-command-stderr>Output</local-command-stderr>"}`, false),
		ClaudeQueueContextCase("matching reminder", `"<system-reminder>Context only</system-reminder>"`,
			`"message":{"role":"user","content":[{"type":"text","text":"<system-reminder>Context only</system-reminder>"}]}`),
		ClaudeQueueContextCase("matching command", `"<command-name>/status</command-name>"`,
			`"message":{"role":"user","content":"<command-name>/status</command-name>"}`),
	];

	package(cydo) string[] claudeQueueContextHistory(string text, string context, bool meta)
	{
		return [
			`{"type":"queue-operation","operation":"enqueue","version":"2.1.330","content":` ~ text ~ "}",
			`{"type":"queue-operation","operation":"dequeue"}`,
			`{"type":"user","uuid":"context",` ~ (meta ? `"isMeta":true,` : "") ~ context ~ "}",
			`{"type":"user","uuid":"canonical","message":{"role":"user","content":` ~ (text == `""` ? `"delivered"` : text) ~ "}}",
		];
	}

	package(cydo) enum claudeWrappedPeerHistory = [
		`{"type":"queue-operation","operation":"enqueue","version":"2.1.330","content":"queued"}`,
		`{"type":"queue-operation","operation":"dequeue"}`,
		`{"type":"user","uuid":"00000000-0000-4000-8000-00000000000e","isMeta":true,"origin":{"kind":"peer"},"message":{"role":"user","content":"<peer-message>queued</peer-message>"}}`,
	];
}

@("Claude queued sends survive intervening context rows")
unittest
{
	import std.array : join;

	foreach (testCase; claudeQueueContextCases)
	{
		auto rows = claudeQueueContextHistory(testCase.text, testCase.context, testCase.meta);
		auto outcomes = classifyClaudeQueueRecords(rows.join("\n"), null).outcomes;
		assert(outcomes[1] == ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 4, "canonical", 2),
			testCase.label);
	}
}

@("Claude queue attributes an empty root user prompt to its native UUID")
unittest
{
	import std.array : join;

	// An edit can leave the original enqueue followed by an empty echo.
	enum uuid = "00000000-0000-4000-8000-000000000001";
	foreach (content; [`""`, `[{"type":"text","text":""}]`])
	{
		auto outcomes = classifyClaudeQueueRecords([
			`{"type":"queue-operation","operation":"enqueue","content":"original prompt"}`,
			`{"type":"queue-operation","operation":"dequeue"}`,
			`{"parentUuid":null,"isSidechain":false,"type":"user","uuid":"` ~ uuid ~
				`","message":{"role":"user","content":` ~ content ~ "}}",
		].join("\n"), null).outcomes;
		assert(outcomes[1] == ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 3, uuid, 2), content);
	}
}

@("Claude queue requires text or an image for a peer delivery")
unittest
{
	import std.array : join;

	enum deliveries = [
		`""`,
		`[{"type":"text","text":""},{"type":"text","text":""}]`,
		`[{"type":"image","source":{"media_type":"image/png","data":"AA=="}}]`,
	];
	foreach (index, content; deliveries)
	{
		auto outcomes = classifyClaudeQueueRecords([
			claudeWrappedPeerHistory[0], claudeWrappedPeerHistory[1],
			`{"type":"user","isMeta":true,"origin":{"kind":"peer"},"message":{"content":` ~ content ~ "}}",
		].join("\n"), null).outcomes;
		assert(outcomes[1].kind == (index == 2 ? ClaudeQueueOutcomeKind.turnStart : ClaudeQueueOutcomeKind.cancelled));
	}
}

@("Claude queue rejects a text block with missing text")
unittest
{
	import std.array : join;
	import std.exception : assertThrown;

	assertThrown!ClaudeHistoryError(classifyClaudeQueueRecords([
		`{"type":"queue-operation","operation":"enqueue","content":""}`,
		`{"type":"queue-operation","operation":"dequeue"}`,
		`{"type":"user","uuid":"00000000-0000-4000-8000-000000000001","message":{"role":"user","content":[{"type":"text"}]}}`,
	].join("\n"), null));
}

@("Claude queue does not corroborate a late regular row with all-empty text blocks")
unittest
{
	import std.array : join;

	auto outcomes = classifyClaudeQueueRecords([
		`{"type":"queue-operation","operation":"enqueue","version":"2.1.330","content":"\n"}`,
		`{"type":"queue-operation","operation":"dequeue"}`,
		`{"type":"assistant","message":{"content":[{"type":"text","text":"previous reply"}]}}`,
		`{"type":"user","uuid":"late","message":{"role":"user","content":[{"type":"text","text":""},{"type":"text","text":""}]}}`,
	].join("\n"), null).outcomes;
	assert(outcomes[1] == ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 2));
}

@("Claude queue attributes a wrapped peer delivery to its dequeue")
unittest
{
	import std.array : join;

	auto outcomes = classifyClaudeQueueRecords(claudeWrappedPeerHistory.join("\n"), null).outcomes;
	assert(outcomes[1] == ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 3, "00000000-0000-4000-8000-00000000000e", 2));
}

version (unittest)
{
	private struct ClaudeContentlessSteeringHistory
	{
		enum start = `{"type":"user","version":"2.1.330","uuid":"u1","message":{"role":"user","content":"Start"}}`;
		// Queue rows reduced from a Claude 2.1.330 parallel-tool probe.
		enum omittedEnqueue = `{"type":"queue-operation","operation":"enqueue"}`;
		enum blockUuid = "00000000-0000-4000-8000-000000000001";
		enum textUuid = "00000000-0000-4000-8000-000000000002";
		enum promptText = `"cydo-midstream-probe-steer"`;
		enum blockPrompt = `[{"type":"text","text":` ~ promptText
			~ `},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAIAAAUAAen63NgAAAAASUVORK5CYII="}}]`;

		enum dequeue = `{"type":"queue-operation","operation":"dequeue"}`;
		enum stripped = `"<cross-session-message from=\"uds:a\">\nB\n</cross-session-message>"`;
		enum rawA = `"<cross-session-message from=\"uds:a\" hop-chain=\"9b849f5b72e29d0431960dd2\">\nB\n</cross-session-message>"`;
		enum rawB = `"<cross-session-message from=\"uds:a\" hop-chain=\"779a4b4aae511b0823547546\">\nB\n</cross-session-message>"`;

		static string echoRow(string uuid, string content)
		{
			return `{"type":"user","uuid":"` ~ uuid ~ `","message":{"role":"user","content":` ~ content ~ "}}";
		}

		static string pop(string content)
		{
			return `{"type":"queue-operation","operation":"popOne","content":` ~ content ~ "}";
		}

		static string enqueue(string content)
		{
			return `{"type":"queue-operation","operation":"enqueue","content":` ~ content ~ "}";
		}

		static string remove(string uuid, string content)
		{
			return `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":`
				~ content ~ `,"commandUuid":"` ~ uuid ~ `"}`;
		}

		static string attachment(string uuid, string prompt, string entrypoint = "sdk-cli")
		{
			return `{"type":"attachment","entrypoint":"` ~ entrypoint
				~ `","attachment":{"type":"queued_command","source_uuid":"`
				~ uuid ~ `","prompt":` ~ prompt ~ "}}";
		}
	}
}

@("Claude queue leaves exact text for an echo after an unmatched peer delivery")
unittest
{
	import std.array : join;
	alias H = ClaudeContentlessSteeringHistory;
	enum peer = "00000000-0000-4000-8000-00000000000d";
	auto content = [
		H.start, H.enqueue(`"B"`), H.enqueue(`"A"`), H.dequeue,
		`{"type":"user","uuid":"` ~ peer ~ `","isMeta":true,"origin":{"kind":"peer"},"message":{"content":"wrapped"}}`,
		H.dequeue, H.echoRow("echo", `"B"`),
	].join("\n");
	assert(classifyClaudeQueueRecords(content, null).outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 7, "echo", 6),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 5, peer, 4),
	]);
}

@("Claude queue counts linked block omission as first-tier evidence")
unittest
{
	import std.array : join;
	alias H = ClaudeContentlessSteeringHistory;
	auto content = [
		H.start, H.enqueue(H.promptText), H.omittedEnqueue,
		H.remove(H.blockUuid, H.promptText), H.attachment(H.blockUuid, H.blockPrompt),
		H.dequeue, H.echoRow("echo", H.promptText),
	].join("\n");
	assert(classifyClaudeQueueRecords(content, null).outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 7, "echo", 6),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 4, H.blockUuid),
	]);
}

@("Claude queue preserves raw pop evidence when an earlier echo has no exact match")
unittest
{
	import std.array : join;
	alias H = ClaudeContentlessSteeringHistory;
	auto content = [
		H.start, H.enqueue(H.stripped), H.enqueue(H.rawA),
		H.dequeue, H.echoRow("echo", H.rawB), H.pop(H.stripped),
	].join("\n");
	assert(classifyClaudeQueueRecords(content, null).outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 6),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 5, "echo", 4),
	]);
	assert(claudeQueueRecordsDependentOn(content, line => line == 5) == [3: true, 4: true]);
	assert(claudeQueueRecordsDependentOn(content, line => line == 6) == [2: true, 6: true]);
}

version (unittest)
private void checkQueueOutcomes(string[] rows, ClaudeQueueOutcome[int] expected)
{
	import std.array : join;
	import std.format : format;
	auto history = rows.join("\n");
	auto actual = classifyClaudeQueueRecords(history, null).outcomes;
	assert(actual == expected, format!"Expected %s\nActual %s\n%s"(expected, actual, history));
}

@("Omitted content requires an exact attachment even in a mixed hop-chain history")
unittest
{
	import std.array : join;
	import std.exception : collectException;
	alias H = ClaudeContentlessSteeringHistory;
	enum pop = H.pop(H.rawA);
	foreach (rawFirst; [false, true])
		foreach (popFirst; [false, true])
		{
			auto prefix = [H.start] ~ (rawFirst ? [H.enqueue(H.rawA), H.omittedEnqueue] : [H.omittedEnqueue, H.enqueue(H.rawA)]);
			auto tail = popFirst ? [pop, H.remove(H.textUuid, H.stripped)] : [H.remove(H.textUuid, H.stripped), pop];
			foreach (suffix; [[], [H.attachment(H.blockUuid, H.stripped)]])
			{
				auto bad = collectException!ClaudeHistoryError(
					classifyClaudeQueueRecords((prefix ~ tail ~ suffix).join("\n"), null));
				assert(bad !is null && bad.physicalLine.get == 5 && bad.field == "content");
			}
			auto rawLine = rawFirst ? 2 : 3;
			checkQueueOutcomes(prefix ~ tail ~ [H.attachment(H.textUuid, H.stripped)], [
				rawLine: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, popFirst ? 4 : 5),
				5 - rawLine: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, popFirst ? 5 : 4, H.textUuid),
			]);
		}
}

@("A stripped claim preserves two simultaneous raw echoes across enqueue and claim orders")
unittest
{
	import std.array : join;
	alias H = ClaudeContentlessSteeringHistory;
	import std.algorithm : countUntil;
	enum permutations = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]];
	auto inputs = [H.enqueue(H.rawA), H.enqueue(H.rawB), H.omittedEnqueue];
	auto tails = [[H.dequeue, H.echoRow("echo-a", H.rawA)], [H.dequeue, H.echoRow("echo-b", H.rawB)],
		[H.remove(H.textUuid, H.stripped), H.attachment(H.textUuid, H.stripped)]];
	foreach (enqueues; permutations)
		foreach (claims; permutations)
		{
			auto rows = [H.start];
			foreach (index; enqueues)
				rows ~= inputs[index];
			foreach (index; claims)
				rows ~= tails[index];
			ClaudeQueueOutcome[int] expected;
			foreach (index; 0 .. 2)
			{
				auto pos = cast(int) claims.countUntil(index);
				expected[2 + cast(int) enqueues.countUntil(index)] =
					ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 6 + 2 * pos, index ? "echo-b" : "echo-a", 5 + 2 * pos);
			}
			auto removedEnqueue = 2 + cast(int) enqueues.countUntil(2);
			auto removeLine = 5 + 2 * cast(int) claims.countUntil(2);
			expected[removedEnqueue] = ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, removeLine, H.textUuid);
			checkQueueOutcomes(rows, expected);
			assert(claudeQueueRecordsDependentOn(rows.join("\n"), line => line == removeLine)
				== [removedEnqueue: true, removeLine: true]);
		}
}

@("Claude queue prefers fewer linked omissions when exact evidence ties")
unittest
{
	alias H = ClaudeContentlessSteeringHistory;
	foreach (prompt; [`"ordinary text 🧪"`, `""`, H.stripped])
		foreach (textFirst; [false, true])
			foreach (steerFirst; [false, true])
			{
				auto rows = [H.start] ~ (textFirst ? [H.enqueue(prompt), H.omittedEnqueue] : [H.omittedEnqueue, H.enqueue(prompt)]);
				auto steer = [H.remove(H.textUuid, prompt), H.attachment(H.textUuid, prompt)];
				auto consume = [H.dequeue, H.echoRow("echo", prompt)];
				auto textLine = textFirst ? 2 : 3;
				checkQueueOutcomes(rows ~ (steerFirst ? steer ~ consume : consume ~ steer), [
					textLine: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, steerFirst ? 4 : 6, H.textUuid),
					5 - textLine: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, steerFirst ? 7 : 5,
						"echo", steerFirst ? 6 : 4),
				]);
			}
}

@("Claude queue preserves raw pop and dequeue matches against a linked stripped steer")
unittest
{
	import std.array : join;
	alias H = ClaudeContentlessSteeringHistory;
	auto rows = [
		H.start, H.omittedEnqueue, H.enqueue(H.stripped), H.enqueue(H.rawA),
		H.remove(H.textUuid, H.stripped), H.attachment(H.textUuid, H.stripped),
		H.pop(H.stripped), H.dequeue, H.echoRow("echo", H.rawA),
	];
	checkQueueOutcomes(rows, [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 5, H.textUuid),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 7),
		4: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 9, "echo", 8),
	]);
	auto history = rows.join("\n");
	assert(claudeQueueRecordsDependentOn(history, line => line == 5) == [2: true, 5: true]);
	assert(claudeQueueRecordsDependentOn(history, line => line == 9) == [4: true, 8: true]);
}

@("Claude queue preserves a raw echo across competing linked steering claims")
unittest
{
	import std.array : join;
	alias H = ClaudeContentlessSteeringHistory;
	auto rows = [
		H.start, H.omittedEnqueue, H.omittedEnqueue, H.enqueue(H.rawA), H.enqueue(H.rawB),
		H.remove(H.textUuid, H.stripped), H.attachment(H.textUuid, H.stripped),
		H.remove(H.blockUuid, H.rawA), H.attachment(H.blockUuid, H.rawA),
		H.dequeue, H.echoRow("echo-b", H.rawB),
	];
	auto shortened = rows[0 .. 7] ~ rows[9 .. $];
	checkQueueOutcomes(shortened, [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued),
		4: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 6, H.textUuid),
		5: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 9, "echo-b", 8),
	]);
	auto shortHistory = shortened.join("\n");
	assert(claudeQueueRecordsDependentOn(shortHistory, line => line == 6) == [4: true, 6: true]);
	assert(claudeQueueRecordsDependentOn(shortHistory, line => line == 9) == [5: true, 8: true]);

	checkQueueOutcomes(rows, [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 6, H.textUuid),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued),
		4: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 8, H.blockUuid),
		5: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 11, "echo-b", 10),
	]);
	auto history = rows.join("\n");
	assert(claudeQueueRecordsDependentOn(history, line => line == 6) == [2: true, 6: true]);
	assert(claudeQueueRecordsDependentOn(history, line => line == 8) == [4: true, 8: true]);
	assert(claudeQueueRecordsDependentOn(history, line => line == 11) == [5: true, 10: true]);
}

@("Claude queue favors two exact non-hop echoes over one linked omission")
unittest
{
	alias H = ClaudeContentlessSteeringHistory;
	enum first = `"P"`, second = `"Q"`;
	auto enqueues = [H.start, H.enqueue(first), H.enqueue(second)];
	auto echoP = [H.dequeue, H.echoRow("echo-p", first)];
	auto tail = [
		H.dequeue, H.echoRow("echo-q", second),
		H.remove(H.textUuid, first), H.attachment(H.textUuid, first),
	];
	checkQueueOutcomes(enqueues ~ echoP ~ [H.omittedEnqueue] ~ tail, [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 5, "echo-p", 4),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 8, "echo-q", 7),
		6: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 9, H.textUuid),
	]);
	// Without the first echo's deadline restriction, both assignments
	// can tie on exact matches. The steer keeps P and the first echo uses O.
	checkQueueOutcomes(enqueues ~ [H.omittedEnqueue] ~ echoP ~ tail, [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 9, H.textUuid),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 8, "echo-q", 7),
		4: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 6, "echo-p", 5),
	]);
}

@("Claude replay attributes block and text steering in either attachment order")
unittest
{
	import std.array : join;
	import std.format : format;

	alias History = ClaudeContentlessSteeringHistory;
	enum blockRemove = History.remove(History.blockUuid, History.promptText);
	enum blockAttachment = History.attachment(History.blockUuid, History.blockPrompt);
	foreach (textEnqueueLine; [2, 3])
	{
		foreach (blockRemoveLine; [4, 6])
		{
			auto rows = [
				History.start,
				History.omittedEnqueue,
				History.omittedEnqueue,
				blockRemoveLine == 4 ? blockRemove : blockAttachment,
				History.remove(History.textUuid, History.promptText),
				blockRemoveLine == 6 ? blockRemove : blockAttachment,
				History.attachment(History.textUuid, History.promptText),
			];
			rows[textEnqueueLine - 1] = History.enqueue(History.promptText);

			auto actual = classifyClaudeQueueRecords(rows.join("\n"), null).outcomes;
			auto expected = [
				5 - textEnqueueLine: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, blockRemoveLine, History.blockUuid),
				textEnqueueLine: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 5, History.textUuid),
			];
			assert(actual == expected, format!"Expected %s, got %s"(expected, actual));
		}
	}
}

@("Claude queue attributes cross-session steering when the enqueue includes a hop-chain")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	enum sender = `"<cross-session-message from=\"uds:/tmp/relay.sock\"`;
	enum message = ` from-name=\"hop-probe-relay\" from-mode=\"prompting\">\nCross-session hop probe\n</cross-session-message>"`;
	enum prompt = sender ~ message;
	foreach (hopChain; [
		"9b849f5b72e29d0431960dd2",
		"9b849f5b72e29d0431960dd2,779a4b4aae511b0823547546",
	])
	{
		auto outcomes = classifyClaudeQueueRecords([
			History.start,
			History.enqueue(sender ~ ` hop-chain=\"` ~ hopChain ~ `\"` ~ message),
			History.remove(History.textUuid, prompt),
			History.attachment(History.textUuid, prompt),
		].join("\n"), null).outcomes;
		assert(outcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 3, History.textUuid)]);
	}
}

@("Claude queue preserves literal hop-chain text in cross-session message bodies")
unittest
{
	import std.array : join;
	import std.exception : collectException;
	import std.string : endsWith;

	alias History = ClaudeContentlessSteeringHistory;
	enum sender = `"<cross-session-message from=\"uds:/tmp/relay.sock\"`;
	enum attrs = ` from-name=\"hop-probe-relay\" from-mode=\"prompting\">`;
	enum hopAttr = ` hop-chain=\"9b849f5b72e29d0431960dd2\"`;
	enum bodyWithLiteral = `\nSee hop-chain=\"deadbeef0123456789abcdef\"\n</cross-session-message>"`;
	enum bodyWithoutLiteral = `\nSee\n</cross-session-message>"`;

	auto matchingOutcomes = classifyClaudeQueueRecords([
		History.start,
		History.enqueue(sender ~ hopAttr ~ attrs ~ bodyWithLiteral),
		History.remove(History.textUuid, sender ~ attrs ~ bodyWithLiteral),
		History.attachment(History.textUuid, sender ~ attrs ~ bodyWithLiteral),
	].join("\n"), null).outcomes;
	assert(matchingOutcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 3, History.textUuid)]);

	auto mismatch = collectException!ClaudeHistoryError(classifyClaudeQueueRecords([
		History.start,
		History.enqueue(sender ~ hopAttr ~ attrs ~ bodyWithLiteral),
		History.remove(History.textUuid, sender ~ attrs ~ bodyWithoutLiteral),
		History.attachment(History.textUuid, sender ~ attrs ~ bodyWithoutLiteral),
	].join("\n"), null));
	assert(mismatch !is null && mismatch.physicalLine.get == 3);
	assert(mismatch.msg.endsWith("field content]"));
}

@("Claude queue rejects cross-session steering when body or other attributes differ")
unittest
{
	import std.array : join;
	import std.exception : collectException;
	import std.string : endsWith;

	alias History = ClaudeContentlessSteeringHistory;
	enum hopAttr = ` hop-chain=\"9b849f5b72e29d0431960dd2\"`;
	enum enqueueContent = `"<cross-session-message from=\"uds:/tmp/relay.sock\"` ~ hopAttr
		~ ` from-name=\"hop-probe-relay\" from-mode=\"prompting\">\nCross-session hop probe\n</cross-session-message>"`;

	foreach (removePrompt; [
		`"<cross-session-message from=\"uds:/tmp/relay.sock\" from-name=\"hop-probe-relay\" from-mode=\"prompting\">\nDifferent body\n</cross-session-message>"`,
		`"<cross-session-message from=\"uds:/tmp/relay.sock\" from-name=\"other-relay\" from-mode=\"prompting\">\nCross-session hop probe\n</cross-session-message>"`,
		`"<cross-session-message from=\"uds:/tmp/other.sock\" from-name=\"hop-probe-relay\" from-mode=\"prompting\">\nCross-session hop probe\n</cross-session-message>"`,
	])
	{
		auto error = collectException!ClaudeHistoryError(classifyClaudeQueueRecords([
			History.start,
			History.enqueue(enqueueContent),
			History.remove(History.textUuid, removePrompt),
			History.attachment(History.textUuid, removePrompt),
		].join("\n"), null));
		assert(error !is null && error.physicalLine.get == 3);
		assert(error.msg.endsWith("field content]"));
	}
}

@("Claude queue treats text outside the cross-session grammar as plain text")
unittest
{
	import std.array : join;
	import std.exception : collectException;
	import std.string : endsWith;

	alias History = ClaudeContentlessSteeringHistory;
	foreach (plainText; [
		`"<cross-session-message from=\"uds:/tmp/relay.sock\""`,
		`"<cross-session-message from=uds:/tmp/relay.sock>\nhello\n</cross-session-message>"`,
		`"<cross-session-message from=\"uds:/tmp/relay.sock\"hop-chain=\"9b849f5b72e29d0431960dd2\">\nhello\n</cross-session-message>"`,
		`"<cross-session-message from=\"uds:/tmp/relay.sock\" hop-chain=\"9b849f5b72e29d0431960dd2\" hop-chain=\"779a4b4aae511b0823547546\">\nhello\n</cross-session-message>"`,
		`"<cross-session-message-example>Plain text prompt</cross-session-message-example>"`,
		`"<cross-session-message hop-chain=\"9b849f5b72e29d0431960dd2\" from=\"uds:a\">\nhello\n</cross-session-message>"`,
	])
	{
		auto outcomes = classifyClaudeQueueRecords([
			History.start,
			History.enqueue(plainText),
			History.remove(History.textUuid, plainText),
			History.attachment(History.textUuid, plainText),
		].join("\n"), null).outcomes;
		assert(outcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 3, History.textUuid)]);
	}

	// Non-grammar wrappers yield no stripped alternative.
	static immutable string[2][] noAltPairs = [
		[
			`"<cross-session-message from=\"uds:/tmp/relay.sock\"hop-chain=\"9b849f5b72e29d0431960dd2\">\nhello\n</cross-session-message>"`,
			`"<cross-session-message from=\"uds:/tmp/relay.sock\">\nhello\n</cross-session-message>"`,
		],
		[
			`"<cross-session-message from=\"uds:/tmp/relay.sock\" hop-chain=\"9b849f5b72e29d0431960dd2\" hop-chain=\"779a4b4aae511b0823547546\">\nhello\n</cross-session-message>"`,
			`"<cross-session-message from=\"uds:/tmp/relay.sock\" hop-chain=\"779a4b4aae511b0823547546\">\nhello\n</cross-session-message>"`,
		],
		[
			`"<cross-session-message hop-chain=\"9b849f5b72e29d0431960dd2\" from=\"uds:a\">\nhello\n</cross-session-message>"`,
			`"<cross-session-message from=\"uds:a\">\nhello\n</cross-session-message>"`,
		],
	];
	foreach (pair; noAltPairs)
	{
		auto error = collectException!ClaudeHistoryError(classifyClaudeQueueRecords([
			History.start,
			History.enqueue(pair[0]),
			History.remove(History.textUuid, pair[1]),
			History.attachment(History.textUuid, pair[1]),
		].join("\n"), null));
		assert(error !is null && error.physicalLine.get == 3);
		assert(error.msg.endsWith("field content]"));
	}
}

@("Claude queue attributes a real plain-text cross-session-message-example capture")
unittest
{
	import std.array : join;

	// Queue rows reduced from a Claude 2.1.330 capture of an ordinary prompt
	// starting with `<cross-session-message-example>`.
	enum uuid = "b724112b-8f78-4a9b-9bc1-096eaded476d";
	enum prompt = `"<cross-session-message-example>Plain text prompt</cross-session-message-example>"`;
	auto outcomes = classifyClaudeQueueRecords([
		ClaudeContentlessSteeringHistory.start,
		`{"type":"queue-operation","operation":"enqueue","content":` ~ prompt ~ "}",
		`{"type":"queue-operation","operation":"remove","content":` ~ prompt
			~ `,"reason":"absorbed_mid_turn","commandUuid":"` ~ uuid ~ `"}`,
		`{"type":"attachment","attachment":{"type":"queued_command","prompt":` ~ prompt
			~ `,"source_uuid":"` ~ uuid ~ `","commandMode":"prompt"}}`,
	].join("\n"), null).outcomes;
	assert(outcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 3, uuid)]);
}

@("Claude queue prefers raw matches over hop-chain-stripped alternatives in either enqueue order")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	enum falseAlt = `"<cross-session-message from=\"uds:a\" hop-chain=\"9b849f5b72e29d0431960dd2\">\nbody </cross-session-message> tail\n</cross-session-message>"`;
	enum rawMatch = `"<cross-session-message from=\"uds:a\">\nbody </cross-session-message> tail\n</cross-session-message>"`;

	auto olderAltOutcomes = classifyClaudeQueueRecords([
		History.start,
		History.enqueue(falseAlt),
		History.enqueue(rawMatch),
		History.remove(History.textUuid, rawMatch),
		History.attachment(History.textUuid, rawMatch),
	].join("\n"), null).outcomes;
	assert(olderAltOutcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 4, History.textUuid),
	]);

	auto newerAltOutcomes = classifyClaudeQueueRecords([
		History.start,
		History.enqueue(rawMatch),
		History.enqueue(falseAlt),
		History.remove(History.textUuid, rawMatch),
		History.attachment(History.textUuid, rawMatch),
	].join("\n"), null).outcomes;
	assert(newerAltOutcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 4, History.textUuid),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued),
	]);

	// Only a claim with no raw-matching candidate lands on an alternative.
	auto altOnlyOutcomes = classifyClaudeQueueRecords([
		History.start,
		History.enqueue(falseAlt),
		History.remove(History.textUuid, rawMatch),
		History.attachment(History.textUuid, rawMatch),
	].join("\n"), null).outcomes;
	assert(altOnlyOutcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 3, History.textUuid)]);
}

@("Claude queue attributes raw cross-session pops and removes that retain hop-chain")
unittest
{
	import std.array : join;
	import std.exception : collectException;
	import std.string : endsWith;

	alias History = ClaudeContentlessSteeringHistory;
	enum sender = `"<cross-session-message from=\"uds:/tmp/relay.sock\"`;
	enum message = ` from-name=\"hop-probe-relay\" from-mode=\"prompting\">\nCross-session hop probe\n</cross-session-message>"`;

	foreach (hopChain; ["9b849f5b72e29d0431960dd2", "example"])
	{
		auto raw = sender ~ ` hop-chain=\"` ~ hopChain ~ `\"` ~ message;
		auto popOutcomes = classifyClaudeQueueRecords([
			History.start,
			History.enqueue(raw),
			`{"type":"queue-operation","operation":"popOne","content":` ~ raw ~ "}",
		].join("\n"), null).outcomes;
		assert(popOutcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 3)]);

		auto steeringOutcomes = classifyClaudeQueueRecords([
			History.start,
			History.enqueue(raw),
			History.remove(History.textUuid, raw),
			History.attachment(History.textUuid, raw),
		].join("\n"), null).outcomes;
		assert(steeringOutcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 3, History.textUuid)]);
	}

	// A syntactically valid hop-chain that fails the CLI validator is never stripped.
	auto invalidRaw = sender ~ ` hop-chain=\"example\"` ~ message;
	auto stripped = sender ~ message;
	auto mismatch = collectException!ClaudeHistoryError(classifyClaudeQueueRecords([
		History.start,
		History.enqueue(invalidRaw),
		History.remove(History.textUuid, stripped),
		History.attachment(History.textUuid, stripped),
	].join("\n"), null));
	assert(mismatch !is null && mismatch.physicalLine.get == 3);
	assert(mismatch.msg.endsWith("field content]"));
}

@("Claude queue reroutes mixed raw and stripped claims across hop-chain enqueues")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	enum sender = `"<cross-session-message from=\"uds:/tmp/relay.sock\"`;
	enum message = ` from-name=\"hop-probe-relay\" from-mode=\"prompting\">\nCross-session hop probe\n</cross-session-message>"`;
	enum rawA = sender ~ ` hop-chain=\"9b849f5b72e29d0431960dd2\"` ~ message;
	enum rawB = sender ~ ` hop-chain=\"779a4b4aae511b0823547546\"` ~ message;
	enum stripped = sender ~ message;

	// Line 2 has rawA/stripped; line 3 has rawB/stripped.
	// Claim at line 4 (stripped) initially takes line 2, then claim at line 5 (rawA)
	// must reroute line 4 to line 3 via findRoutes probing line 3's alternateEvidence bucket.
	auto outcomes = classifyClaudeQueueRecords([
		History.start,
		History.enqueue(rawA),
		History.enqueue(rawB),
		History.remove(History.blockUuid, stripped),
		History.remove(History.textUuid, rawA),
	].join("\n"), null).outcomes;
	assert(outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 5, History.textUuid),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 4, History.blockUuid),
	]);
}

@("Claude queue does not corroborate a late stripped user row against a raw hop-chain enqueue")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	enum sender = `"<cross-session-message from=\"uds:/tmp/relay.sock\"`;
	enum message = ` from-name=\"hop-probe-relay\" from-mode=\"prompting\">\nCross-session hop probe\n</cross-session-message>"`;
	enum raw = sender ~ ` hop-chain=\"9b849f5b72e29d0431960dd2\"` ~ message;
	enum stripped = sender ~ message;

	auto outcomes = classifyClaudeQueueRecords([
		History.start,
		History.enqueue(raw),
		`{"type":"queue-operation","operation":"dequeue"}`,
		`{"type":"assistant","uuid":"a1","message":{"role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"text","text":"prior turn"}]}}`,
		`{"type":"user","uuid":"u2","message":{"role":"user","content":` ~ stripped ~ `}}`,
	].join("\n"), null).outcomes;
	assert(outcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 3)]);
}

@("Claude hop-chain validator matches the CLI grammar")
unittest
{
	import std.array : join, replicate;

	enum idA = "9b849f5b72e29d0431960dd2";
	enum idB = "779a4b4aae511b0823547546";
	assert(isValidClaudeHopChain(idA));
	assert(isValidClaudeHopChain(idA ~ "," ~ idB));
	assert(isValidClaudeHopChain([idA].replicate(32).join(",")));

	assert(!isValidClaudeHopChain(""));
	assert(!isValidClaudeHopChain([idA].replicate(33).join(",")));
	assert(!isValidClaudeHopChain("9B849f5b72e29d0431960dd2"));
	assert(!isValidClaudeHopChain(idA[0 .. $ - 1]));
	assert(!isValidClaudeHopChain(idA ~ "0"));
	assert(!isValidClaudeHopChain("0123abcd"));
	assert(!isValidClaudeHopChain(idA ~ ","));
	assert(!isValidClaudeHopChain("," ~ idA));
	assert(!isValidClaudeHopChain(idA ~ ",," ~ idB));
	assert(!isValidClaudeHopChain("9b849f5b72e29d0431960ddg"));
}

@("Claude cross-session hop-chain stripping follows the CLI parser grammar")
unittest
{
	import std.array : join, replicate;

	enum hop = "9b849f5b72e29d0431960dd2";
	enum multiHop = "9b849f5b72e29d0431960dd2,779a4b4aae511b0823547546";
	auto hops33 = [hop].replicate(33).join(",");
	auto session81 = "a".replicate(81);
	auto name65 = "a".replicate(65);

	// Non-wrappers, wrappers without hop-chain, and grammar mismatches yield null without throwing.
	foreach (noAlt; [
		`plain text <cross-session-message hop-chain="` ~ hop ~ `">`,
		"<cross-session-message>\nbody\n</cross-session-message>",
		`<cross-session-message from="uds:a">` ~ "\nbody\n</cross-session-message>",
		`<cross-session-message from="uds:a" hop-chain="example">` ~ "\nbody\n</cross-session-message>",
		`<cross-session-message hop-chain="` ~ hop ~ `" from="uds:a">` ~ "\nbody\n</cross-session-message>",
		`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `" from-mode="prompting" from-name="Relay">` ~ "\nbody\n</cross-session-message>",
		"<cross-session-message\tfrom=\"uds:a\" hop-chain=\"" ~ hop ~ "\">\nbody\n</cross-session-message>",
		`<cross-session-message from="uds:a"  hop-chain="` ~ hop ~ `">` ~ "\nbody\n</cross-session-message>",
		`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `">` ~ "\nbody",
		`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `" extra="1">` ~ "\nbody\n</cross-session-message>",
		`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `" from-mode="other">` ~ "\nbody\n</cross-session-message>",
		"<cross-session-message-example>Plain text prompt</cross-session-message-example>",
		`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `" from-name="">` ~ "\nbody\n</cross-session-message>",
		`<cross-session-message from-session="` ~ session81 ~ `" hop-chain="` ~ hop ~ `">` ~ "\nbody\n</cross-session-message>",
		`<cross-session-message from="uds:a" hop-chain="` ~ hops33 ~ `">` ~ "\nbody\n</cross-session-message>",
		`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `">` ~ "\n</cross-session-message>",
		"<cross-session-message",
		"<cross-session-message >",
		`<cross-session-message from="uds:a" >`,
		`<cross-session-message from="uds:a`,
		`<cross-session-message from="uds:a>`,
		`<cross-session-message from="uds:<a">`,
		"<cross-session-message from=\"uds:a\nb\">",
		`<cross-session-message from=uds:a>`,
		`<cross-session-messagefrom="uds:a">`,
		`<cross-session-message from="uds:a"hop-chain="` ~ hop ~ `">`,
		`<cross-session-message hop-chain="` ~ hop ~ `" hop-chain="` ~ hop ~ `">`,
		`<cross-session-message hop-chain="example" hop-chain="` ~ hop ~ `">`,
	])
		assert(claudeCrossSessionWithoutHopChain(noAlt).isNull, noAlt);

	// Canonical CLI shapes match and yield the stripped form.
	assert(claudeCrossSessionWithoutHopChain(`<cross-session-message hop-chain="` ~ hop ~ `">` ~ "\nbody\n</cross-session-message>").get
		== "<cross-session-message>\nbody\n</cross-session-message>");
	assert(claudeCrossSessionWithoutHopChain(
		`<cross-session-message from="uds:a" from-session="sess_1" hop-chain="` ~ multiHop
		~ `" from-name="Relay" from-mode="bypass" from-plugin="plug">` ~ "\nbody\n</cross-session-message>").get
		== `<cross-session-message from="uds:a" from-session="sess_1" from-name="Relay" from-mode="bypass" from-plugin="plug">`
		~ "\nbody\n</cross-session-message>");
	assert(claudeCrossSessionWithoutHopChain(`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `">` ~ "\nbody\n</cross-session-message>").get
		== `<cross-session-message from="uds:a">` ~ "\nbody\n</cross-session-message>");
	assert(claudeCrossSessionWithoutHopChain(`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `">` ~ "\n\n</cross-session-message>").get
		== `<cross-session-message from="uds:a">` ~ "\n\n</cross-session-message>");

	// Body literal hop-chain is untouched.
	assert(claudeCrossSessionWithoutHopChain(
		`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `">` ~ "\n" ~ `hop-chain="` ~ hop ~ `"` ~ "\n</cross-session-message>").get
		== `<cross-session-message from="uds:a">` ~ "\n" ~ `hop-chain="` ~ hop ~ `"` ~ "\n</cross-session-message>");

	// Round-trip is not ported: inputs matching Ui's regex
	// produce a stripped alternative even when hmn's oT/tVt would rewrite them.
	assert(claudeCrossSessionWithoutHopChain(
		`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `">` ~ "\nbody </cross-session-message> tail\n</cross-session-message>").get
		== `<cross-session-message from="uds:a">` ~ "\nbody </cross-session-message> tail\n</cross-session-message>");
	assert(claudeCrossSessionWithoutHopChain(
		`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `" from-name="Re` ~ "\u200B" ~ `lay">` ~ "\nbody\n</cross-session-message>").get
		== `<cross-session-message from="uds:a" from-name="Re` ~ "\u200B" ~ `lay">` ~ "\nbody\n</cross-session-message>");
	assert(claudeCrossSessionWithoutHopChain(
		`<cross-session-message from="uds:a" hop-chain="` ~ hop ~ `" from-name="` ~ name65 ~ `">` ~ "\nbody\n</cross-session-message>").get
		== `<cross-session-message from="uds:a" from-name="` ~ name65 ~ `">` ~ "\nbody\n</cross-session-message>");
}

@("Claude queue keeps a raw dequeue match ahead of a linked hop-chain alternate")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	enum raw = `"<cross-session-message from=\"uds:a\" hop-chain=\"9b849f5b72e29d0431960dd2\">\nB\n</cross-session-message>"`;
	enum stripped = `"<cross-session-message from=\"uds:a\">\nB\n</cross-session-message>"`;
	enum dequeue = `{"type":"queue-operation","operation":"dequeue"}`;
	enum echo = `{"type":"user","uuid":"echo","message":{"role":"user","content":` ~ raw ~ "}}";
	auto enqueues = [History.start, History.enqueue(raw), History.omittedEnqueue];
	auto steer = [History.remove(History.textUuid, stripped), History.attachment(History.textUuid, stripped)];
	assert(classifyClaudeQueueRecords((enqueues ~ steer).join("\n"), null).outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 4, History.textUuid),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued),
	]);
	foreach (steerFirst; [false, true])
	{
		auto tail = steerFirst ? steer ~ [dequeue, echo] : [dequeue, echo] ~ steer;
		auto content = (enqueues ~ tail).join("\n");
		auto removeLine = steerFirst ? 4 : 6;
		auto echoLine = steerFirst ? 7 : 5;
		assert(classifyClaudeQueueRecords(content, null).outcomes == [
			2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, echoLine, "echo", echoLine - 1),
			3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, removeLine, History.textUuid),
		]);
		assert(claudeQueueRecordsDependentOn(content, line => line == removeLine) == [3: true, removeLine: true]);
		assert(claudeQueueRecordsDependentOn(content, line => line == echoLine) == [2: true, echoLine - 1: true]);
	}
}

@("Claude queue keeps linked omission minimization for a competing raw steering match")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	auto content = [
		History.start, History.enqueue(History.promptText), History.omittedEnqueue,
		`{"type":"queue-operation","operation":"dequeue"}`,
		`{"type":"user","uuid":"echo","message":{"role":"user","content":` ~ History.promptText ~ "}}",
		History.remove(History.textUuid, History.promptText),
		History.attachment(History.textUuid, History.promptText),
	].join("\n");
	assert(classifyClaudeQueueRecords(content, null).outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 6, History.textUuid),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.turnStart, 5, "echo", 4),
	]);
}

@("Claude queue preserves suffix witness outcomes and dependent rows")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	enum same = `"same"`;
	enum other = `"other 😃"`;
	auto prefix = [History.start, History.omittedEnqueue, History.enqueue(same),
		History.remove(History.blockUuid, same), History.attachment(History.blockUuid, same),
		`{"type":"queue-operation","operation":"dequeue"}`];
	auto suffix = [History.omittedEnqueue,
		History.remove(History.textUuid, other), History.attachment(History.textUuid, other)];
	auto before = prefix.join("\n");
	auto after = (prefix ~ suffix).join("\n");
	auto expected = [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 6),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 4, History.blockUuid),
	];
	assert(classifyClaudeQueueRecords(before, null).outcomes == expected);
	assert(claudeQueueRecordsDependentOn(before, line => line == 4) == [3: true, 4: true]);
	expected[7] = ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 8, History.textUuid);
	assert(classifyClaudeQueueRecords(after, null).outcomes == expected);
	assert(claudeQueueRecordsDependentOn(after, line => line == 4) == [3: true, 4: true]);
}

@("Claude queue leaves recorded text for a later unlinked steering remove")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	auto rows = [History.start, History.enqueue(History.promptText), History.omittedEnqueue,
		History.remove(History.textUuid, History.promptText),
		History.attachment(History.textUuid, History.promptText),
		History.remove(History.blockUuid, History.promptText)];
	assert(classifyClaudeQueueRecords(rows.join("\n"), null).outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 6, History.blockUuid),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 4, History.textUuid),
	]);
}

@("Claude queue reassigns a withdrawal when a later strict remove requires its enqueue")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	auto rows = [History.start, History.enqueue(`"old"`), History.enqueue(History.promptText),
		`{"type":"queue-operation","operation":"dequeue"}`, History.enqueue(History.promptText),
		History.remove(History.textUuid, History.promptText)];
	assert(classifyClaudeQueueRecords(rows[0 .. 4].join("\n"), null).outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 4),
	]);
	assert(classifyClaudeQueueRecords(rows.join("\n"), null).outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 4),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 6, History.textUuid),
		5: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued),
	]);
}

@("Claude queue attributes text steering after a contentless enqueue")
unittest
{
	import std.array : join;

	// Claude 2.1.345 omits enqueue content for plain-text prompts too.
	alias History = ClaudeContentlessSteeringHistory;
	auto outcomes = classifyClaudeQueueRecords([
		History.start,
		History.omittedEnqueue,
		History.remove(History.textUuid, History.promptText),
		History.attachment(History.textUuid, History.promptText),
	].join("\n"), null).outcomes;
	assert(outcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 3, History.textUuid)]);
}

@("Claude queue prefers recorded text for linked text steering when available")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	auto rows = [
		History.start,
		History.omittedEnqueue,
		History.enqueue(History.promptText),
		History.remove(History.textUuid, History.promptText),
		History.attachment(History.textUuid, History.promptText),
	];
	auto steering = ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 4, History.textUuid);
	auto queued = ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued);
	assert(classifyClaudeQueueRecords(rows.join("\n"), null).outcomes == [2: queued, 3: steering]);

	rows[2] = History.omittedEnqueue;
	assert(classifyClaudeQueueRecords(rows.join("\n"), null).outcomes == [2: steering, 3: queued]);
}

@("Claude queue rejects a contentless enqueue after its steering remove")
unittest
{
	import std.array : join;
	import std.exception : collectException;
	import std.string : endsWith;

	alias History = ClaudeContentlessSteeringHistory;
	auto error = collectException!ClaudeHistoryError(classifyClaudeQueueRecords([
		History.start,
		History.remove(History.blockUuid, History.promptText),
		History.omittedEnqueue,
		History.attachment(History.blockUuid, History.blockPrompt),
	].join("\n"), null));
	assert(error !is null && error.physicalLine.get == 2);
	assert(error.msg.endsWith("field content]"));
}

@("Claude queue leaves malformed unlinked attachment metadata to context replay")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	foreach (attachment; [
		`{"type":"queued_command","source_uuid":42}`,
		`{"type":42,"source_uuid":"` ~ History.blockUuid ~ `"}`,
		`[]`,
	])
	{
		auto outcomes = classifyClaudeQueueRecords([
			History.start,
			History.enqueue(History.promptText),
			History.remove(History.blockUuid, History.promptText),
			`{"type":"attachment","attachment":` ~ attachment ~ "}",
		].join("\n"), null).outcomes;
		assert(outcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 3, History.blockUuid)]);
	}
}

@("Claude queue requires an exact attachment link for contentless steering")
unittest
{
	import std.array : join;
	import std.exception : assertThrown;

	alias History = ClaudeContentlessSteeringHistory;
	auto rows = [
		History.start,
		History.omittedEnqueue,
		History.remove(History.blockUuid, History.promptText),
	];
	assertThrown!ClaudeHistoryError(classifyClaudeQueueRecords(rows.join("\n"), null));
	rows ~= History.attachment(History.textUuid, History.blockPrompt);
	assertThrown!ClaudeHistoryError(classifyClaudeQueueRecords(rows.join("\n"), null));
}

@("Claude queue distinguishes recorded empty text from omitted enqueue content")
unittest
{
	import std.array : join;
	import std.exception : assertThrown;

	alias History = ClaudeContentlessSteeringHistory;
	enum empty = `""`;
	enum emptyRemove = History.remove(History.textUuid, empty);
	auto outcomes = classifyClaudeQueueRecords([
		History.start,
		History.omittedEnqueue,
		History.enqueue(empty),
		emptyRemove,
	].join("\n"), null).outcomes;
	assert(outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.queued),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 4, History.textUuid),
	]);
	assertThrown!ClaudeHistoryError(classifyClaudeQueueRecords([
		History.start,
		History.omittedEnqueue,
		emptyRemove,
	].join("\n"), null));
	assertThrown!ClaudeHistoryError(classifyClaudeQueueRecords([
		History.start,
		History.enqueue(empty),
		History.remove(History.blockUuid, History.promptText),
		History.attachment(History.blockUuid, History.blockPrompt),
	].join("\n"), null));
}

@("Claude queue links escaped attachment types and UUIDs by decoded value")
unittest
{
	import std.array : join;
	import std.string : replace;

	alias History = ClaudeContentlessSteeringHistory;
	enum escapedUuid = `\u0030` ~ History.blockUuid[1 .. $];
	auto literal = History.attachment(History.blockUuid, History.blockPrompt);
	auto escaped = History.attachment(escapedUuid, History.blockPrompt)
		.replace("queued_command", `queued_\u0063ommand`);
	auto rows = [
		History.start,
		History.omittedEnqueue,
		History.remove(History.blockUuid, History.promptText),
		escaped,
	];
	auto expected = [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 3, History.blockUuid)];
	assert(classifyClaudeQueueRecords(rows.join("\n"), null).outcomes == expected);
	rows[2] = History.remove(escapedUuid, History.promptText);
	rows[3] = literal;
	assert(classifyClaudeQueueRecords(rows.join("\n"), null).outcomes == expected);
	rows[3] = escaped;
	assert(classifyClaudeQueueRecords(rows.join("\n"), null).outcomes == expected);
	rows ~= literal;
	assert(classifyClaudeQueueRecords(rows.join("\n"), null).outcomes == expected);
}

@("Claude queue rejects malformed linked prompts at their attachment line")
unittest
{
	import std.array : join;
	import std.exception : collectException;
	import std.string : endsWith;

	alias History = ClaudeContentlessSteeringHistory;
	auto missing = `{"type":"attachment","attachment":{"type":"queued_command","source_uuid":"`
		~ History.blockUuid ~ `"}}`;
	foreach (index, attachment; [
		History.attachment(History.blockUuid, "[42]"),
		History.attachment(History.blockUuid, "{}"),
		missing,
	])
	{
		auto error = collectException!ClaudeHistoryError(classifyClaudeQueueRecords([
			History.start,
			History.enqueue(History.promptText),
			attachment,
			History.remove(History.blockUuid, History.promptText),
		].join("\n"), null));
		assert(error !is null && error.physicalLine.get == 3);
		assert(error.msg.endsWith(index == 0 ? "field attachment.prompt[0]]" : "field attachment.prompt]"));
	}
}

@("Claude queue rejects contradictory prompt kinds at the second linked attachment")
unittest
{
	import std.array : join;
	import std.exception : collectException;
	import std.string : endsWith;

	alias History = ClaudeContentlessSteeringHistory;
	foreach (prompts; [[History.blockPrompt, History.promptText], [History.promptText, History.blockPrompt]])
	{
		auto error = collectException!ClaudeHistoryError(classifyClaudeQueueRecords([
			History.start,
			History.omittedEnqueue,
			History.attachment(History.blockUuid, prompts[0]),
			History.remove(History.blockUuid, History.promptText),
			History.attachment(History.blockUuid, prompts[1]),
		].join("\n"), null));
		assert(error !is null && error.physicalLine.get == 5);
		assert(error.msg.endsWith("field attachment.prompt]"));
	}
}

@("Claude editor pops distinguish omitted content from empty text")
unittest
{
	import std.array : join;
	import std.exception : collectException;
	import std.string : endsWith;

	alias History = ClaudeContentlessSteeringHistory;
	enum emptyEnqueue = History.enqueue(`""`);
	foreach (operation; ["popAll", "popOne"])
	{
		auto pop = `{"type":"queue-operation","operation":"` ~ operation ~ `"`;
		auto omittedPop = pop ~ "}";
		auto emptyPop = pop ~ `,"content":""}`;
		auto outcomes = classifyClaudeQueueRecords([
			History.start, History.omittedEnqueue, omittedPop,
		].join("\n"), null).outcomes;
		assert(outcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 3)]);

		foreach (mismatch; [
			[emptyEnqueue, omittedPop],
			[History.omittedEnqueue, emptyPop],
			[History.omittedEnqueue, pop ~ `,"content":null}`],
		])
		{
			auto error = collectException!ClaudeHistoryError(classifyClaudeQueueRecords([
				History.start, mismatch[0], mismatch[1],
			].join("\n"), null));
			assert(error !is null && error.physicalLine.get == 3);
			assert(error.msg.endsWith("field content]"));
		}

		outcomes = classifyClaudeQueueRecords([
			History.start, emptyEnqueue, History.omittedEnqueue, omittedPop, emptyPop,
		].join("\n"), null).outcomes;
		assert(outcomes == [
			2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 5),
			3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.cancelled, 4),
		]);
	}
}

@("Claude interactive block steering can claim its recorded text enqueue")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	foreach (entrypoint; ["cli", "sdk-cli"])
	{
		auto outcomes = classifyClaudeQueueRecords([
			History.start,
			History.enqueue(History.promptText),
			History.remove(History.blockUuid, History.promptText),
			History.attachment(History.blockUuid, History.blockPrompt, entrypoint),
		].join("\n"), null).outcomes;
		assert(outcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 3, History.blockUuid)]);
	}
}

@("Claude queue keeps complete matching when block steering could take an exact-text enqueue")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	auto outcomes = classifyClaudeQueueRecords([
		History.start,
		History.enqueue(History.promptText),
		History.omittedEnqueue,
		History.remove(History.blockUuid, History.promptText),
		History.attachment(History.blockUuid, History.blockPrompt),
		History.remove(History.textUuid, History.promptText),
	].join("\n"), null).outcomes;
	assert(outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 6, History.textUuid),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 4, History.blockUuid),
	]);
}

@("Claude queue attribution rejects malformed rows regardless of their type")
unittest
{
	import std.exception : assertThrown;

	enum enqueue = `{"type":"queue-operation","operation":"enqueue","content":"hello"}`;
	enum escapedEnqueue = `{"type":"queue\u002doperation","operation":"enqueue","content":"hello"}`;
	foreach (row; [enqueue, escapedEnqueue])
		assert(classifyClaudeQueueRecords(row, null).outcomes[1].kind == ClaudeQueueOutcomeKind.queued);
	foreach (row; [`"queue-operation"`, `{"type":"user"} garbage`, enqueue ~ " garbage",
		escapedEnqueue ~ " []", `{"type":123} []`])
		assertThrown!ClaudeHistoryError(classifyClaudeQueueRecords(row, null));
}

@("Claude absorbed_mid_turn removes distinguish omitted content from empty text")
unittest
{
	import std.array : join;
	import std.exception : collectException;
	import std.string : endsWith;

	alias History = ClaudeContentlessSteeringHistory;
	enum emptyEnqueue = History.enqueue(`""`);
	enum omittedRemove = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn"}`;
	enum emptyRemove = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":""}`;
	enum nullRemove = `{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":null}`;

	auto outcomes = classifyClaudeQueueRecords([
		History.start, History.omittedEnqueue, omittedRemove,
	].join("\n"), null).outcomes;
	assert(outcomes == [2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 3)]);

	foreach (mismatch; [
		[emptyEnqueue, omittedRemove],
		[History.omittedEnqueue, emptyRemove],
		[History.omittedEnqueue, nullRemove],
	])
	{
		auto error = collectException!ClaudeHistoryError(classifyClaudeQueueRecords([
			History.start, mismatch[0], mismatch[1],
		].join("\n"), null));
		assert(error !is null && error.physicalLine.get == 3);
		assert(error.msg.endsWith("field content]"));
	}

	outcomes = classifyClaudeQueueRecords([
		History.start, emptyEnqueue, History.omittedEnqueue, omittedRemove, emptyRemove,
	].join("\n"), null).outcomes;
	assert(outcomes == [
		2: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 5),
		3: ClaudeQueueOutcome(ClaudeQueueOutcomeKind.steering, 4),
	]);
}

@("Claude queue marks only byte-identical root users and absorbed removals as duplicates")
unittest
{
	import std.array : join;

	alias History = ClaudeContentlessSteeringHistory;
	enum userVariant = `{"type": "user","version":"2.1.330","uuid":"u1","message":{"role":"user","content":"Start"}}`;
	auto removal = History.remove(History.textUuid, History.promptText);
	auto classification = classifyClaudeQueueRecords([
		History.start,
		History.start,
		userVariant,
		History.enqueue(History.promptText),
		removal,
		removal,
	].join("\n"), null);

	assert(classification.duplicateRows == [2: true, 6: true]);
}
