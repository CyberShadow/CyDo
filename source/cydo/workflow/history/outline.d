module cydo.workflow.history.outline;

import cydo.foundation.json : JSONFragment, JSONPartial, jsonParse;
import cydo.domain.tasks.model : HistoryStore;
import cydo.domain.tasks.outline_text : OutlineUserBody, TextPrefix, selectOutlineUser;
package(cydo) import cydo.domain.tasks.outline_text : isOutlineWhitespaceOnly, outlineTextPrefix;
import cydo.protocol : Base, HistoryOutlineEntry, HistoryOutlineKind;
import cydo.protocol.user_event : UserEventInput;
import cydo.protocol.references : DisplayOrder, EventFlag, EventKind, UserConsumption;
import std.algorithm : sort;
import std.typecons : Nullable, nullable;

package(cydo):

private Payload readPayload(Payload, string field = "event")(ref HistoryStore history, size_t seq)
{
	@JSONPartial static struct Envelope
	{
		mixin("Payload " ~ field ~ ";");
	}

	Payload payload;
	history[seq].enter((scope const(ubyte)[] bytes) {
		payload = __traits(getMember, jsonParse!Envelope(cast(const(char)[]) bytes), field);
	});
	return payload;
}

@JSONPartial private struct TextEvent
{
	Nullable!string text;
}

@JSONPartial private struct Delta
{
	string content;
}

private struct User
{
	DisplayOrder order;
	bool pending, hidden, steering, synthetic;
	string nativeOrigin;
}

@JSONPartial private struct Ask
{
	@JSONPartial static struct Question { string question; }
	@JSONPartial static struct Answer
	{
		Nullable!string joined;
		string[] selectedOptions;
		string customText;
	}

	Question[] questions;
	Nullable!Answer[] answers;
	string comment;
}

private struct Block
{
	int row;
	bool ask, completed, denied;
	TextPrefix text;
	bool hasText, hasAnswer;
	int questionCount;
	string answer;

	void appendText(string value)
	{
		if (text.points < TextPrefix.limit)
			text.append(value);
		hasText = hasText || !isOutlineWhitespaceOnly(value);
	}

	void replaceQuestions(JSONFragment data)
	{
		const questions = data.json.length ? jsonParse!Ask(data.json).questions : null;
		questionCount = cast(int) questions.length;
		text = TextPrefix.init;
		if (questions.length)
			text.append(questions[0].question);
		hasAnswer = false;
		answer = null;
	}

	void replaceAnswer(JSONFragment data)
	{
		auto result = data.json.length ? jsonParse!Ask(data.json) : Ask.init;
		TextPrefix prefix;
		void appendPart(string part)
		{
			if (prefix.points == TextPrefix.limit || isOutlineWhitespaceOnly(part))
				return;
			if (prefix.points)
				prefix.append(" · ");
			prefix.append(part);
		}
		hasAnswer = result.comment.length != 0;
		foreach (value; result.answers)
		{
			if (value.isNull) continue;
			hasAnswer = true;
			const fields = value.get;
			if (!fields.joined.isNull)
				appendPart(fields.joined.get);
			else
			{
				foreach (option; fields.selectedOptions)
					appendPart(option);
				appendPart(fields.customText);
			}
		}
		appendPart(result.comment);
		answer = prefix.text;
	}
}

private struct OrderedEntry
{
	DisplayOrder order;
	HistoryOutlineEntry entry;

	bool before(ref const OrderedEntry other) const
	{
		if (order.before(other.order)) return true;
		if (other.order.before(order)) return false;
		return entry.origin == other.entry.origin
			? entry.kind < other.entry.kind
			: entry.origin < other.entry.origin;
	}
}

private OutlineUserBody selectUserOrigin(ref HistoryStore history, size_t origin,
	scope string delegate(ref const UserEventInput) replayUserMeta)
{
	if (history.factsAt(origin).kind == EventKind.receipt)
	{
		auto event = readPayload!(UserEventInput, "unconfirmedUserEvent")(history, origin);
		return selectOutlineUser(event, event.meta, true);
	}
	return history.memoizedOutlineUser(origin, replayUserMeta);
}

private OutlineUserBody selectVisibleUser(ref HistoryStore history, size_t origin,
	scope string delegate(ref const UserEventInput) replayUserMeta)
{
	// An echo inherits the first non-null metadata in its reconciliation
	// chain, even if the source itself no longer has a visible entry.
	int[] ancestors;
	auto seq = origin;
	while (true)
	{
		const facts = history.factsAt(seq);
		if (facts.kind != EventKind.userStart || (facts.flags & EventFlag.pending)) break;
		const predecessor = history.primaryBaseAt(seq);
		if (predecessor < 0) break;
		ancestors ~= predecessor;
		seq = predecessor;
	}
	foreach_reverse (ancestor; ancestors)
	{
		auto body = selectUserOrigin(history, ancestor, replayUserMeta);
		if (body.hasMeta)
			return body;
	}
	return selectUserOrigin(history, origin, replayUserMeta);
}

// Keep the fold in parity with the browser's full-replay capture in
// web/src/testing/outlineStreams.test.ts, checked by outline_test.d.
// Window parity is exercised by tests/harness/conversation-outline-window.test.ts.
HistoryOutlineEntry[] historyOutline(ref HistoryStore history, size_t windowStart,
	scope string delegate(ref const UserEventInput) replayUserMeta)
{
	assert(windowStart <= history.length);
	if (!windowStart) return null;

	// Row scope and abandonment can arrive after a block's last text
	// update. Resolve these exclusions before reading any block payload.
	bool[int] sidechainRows, abandonedBlocks;
	foreach (seq, facts; history.eventFacts)
	{
		if ((facts.kind == EventKind.turnStop || facts.kind == EventKind.turnDelta) &&
			(facts.flags & EventFlag.sidechain))
		{
			const row = history.rowBaseAt(seq);
			if (row >= 0)
				sidechainRows[row] = true;
		}
		else if (facts.kind == EventKind.itemAbandoned)
		{
			const origin = history.primaryBaseAt(seq);
			if (origin >= 0 && origin < windowStart)
				abandonedBlocks[origin] = true;
		}
	}

	User[int] users;
	Block[int] blocks;
	bool[int] completedRows;
	foreach (seq, facts; history.eventFacts)
	{
		if (facts.kind == EventKind.other || facts.kind == EventKind.itemOutputDelta ||
			facts.kind == EventKind.sessionInit || facts.kind == EventKind.sessionMetadata ||
			facts.kind == EventKind.turnDelta || facts.kind == EventKind.itemAbandoned)
			continue;

		const origin = cast(int) seq;
		const base = history.baseAt(seq);
		foreach (confirmed; base.confirmed)
			if (confirmed < windowStart)
				users[confirmed].pending = false;

		switch (facts.kind)
		{
		case EventKind.receipt:
			if (seq < windowStart && base.primary == Base.missing)
				users[origin] = User(order: DisplayOrder(seq), pending: true);
			break;

		case EventKind.userStart:
			// Echoes move the origin forward, even across the cut.
			if (seq >= windowStart)
			{
				users.remove(base.primary);
				break;
			}
			const pending = (facts.flags & EventFlag.pending) != 0;
			User user = User(
				order: base.row >= 0 ? DisplayOrder(base.row, seq) : DisplayOrder(seq),
				pending: pending || base.echoPending,
				hidden: (facts.flags & (EventFlag.nested | EventFlag.meta | EventFlag.sidechain)) != 0 ||
					facts.isCompactSummary,
				steering: facts.isSteeringUser,
				synthetic: (facts.flags & EventFlag.synthetic) != 0);
			if (base.primary >= 0)
			{
				user.steering |= !pending && facts.isReplayUser && users[base.primary].steering;
				// A loaded browser echo cannot inherit from an unloaded predecessor.
				if (!pending) user.nativeOrigin = users[base.primary].nativeOrigin;
				users.remove(base.primary);
			}
			auto nativeOrigin = history.nativeUserOriginAt(seq);
			if (!nativeOrigin.isNull) user.nativeOrigin = nativeOrigin.get;
			users[origin] = user;
			break;

		case EventKind.userConsumed:
			if (base.primary < 0 || base.primary >= windowStart) break;
			const consumption = history.userConsumptionAt(seq);
			if (consumption == UserConsumption.remove)
				users.remove(base.primary);
			else
			{
				auto user = &users[base.primary];
				user.pending = false;
				user.steering |= consumption == UserConsumption.steering;
				auto nativeOrigin = history.nativeUserOriginAt(seq);
				if (!nativeOrigin.isNull) user.nativeOrigin = nativeOrigin.get;
			}
			break;

		case EventKind.userOrigin:
			if (auto user = base.primary in users)
				user.nativeOrigin = history.nativeUserOriginAt(seq).get;
			break;

		case EventKind.turnStop:
		case EventKind.turnResult:
			if (base.row >= 0)
				completedRows[base.row] = true;
			break;

		case EventKind.textStart:
		case EventKind.toolStart:
			if (base.row in sidechainRows) break;
			if (base.primary >= 0)
			{
				if (auto block = base.primary in blocks)
					if (block.ask && (facts.flags & EventFlag.hasInput))
						block.replaceQuestions(base.ask);
				break;
			}
			// Block entries use the start sequence, independently of
			// where their containing row began.
			if (seq >= windowStart || origin in abandonedBlocks ||
				(facts.flags & (EventFlag.sidechain | EventFlag.nested))) break;
			if (facts.kind == EventKind.textStart)
			{
				Block block = Block(row: base.row);
				if (facts.flags & EventFlag.hasText)
					block.appendText(readPayload!TextEvent(history, seq).text.get);
				blocks[origin] = block;
			}
			else if (facts.flags & EventFlag.ask)
			{
				Block block = Block(row: base.row, ask: true);
				block.replaceQuestions(base.ask);
				blocks[origin] = block;
			}
			break;

		case EventKind.itemDelta:
			if (auto block = base.primary in blocks)
				if (!block.ask && (block.text.points < TextPrefix.limit || !block.hasText))
				{
					block.appendText(readPayload!Delta(history, seq).content);
				}
			break;

		case EventKind.itemCompleted:
			if (auto block = base.primary in blocks)
			{
				block.completed = true;
				if (block.ask)
				{
					if (facts.flags & EventFlag.hasInput)
						block.replaceQuestions(base.ask);
				}
				else if (facts.flags & EventFlag.hasText)
				{
					block.text = TextPrefix.init;
					block.hasText = false;
					block.appendText(readPayload!TextEvent(history, seq).text.get);
				}
			}
			break;

		case EventKind.itemResult:
			if (auto block = base.primary in blocks)
				if (block.ask && block.questionCount)
					block.replaceAnswer(base.ask);
			break;

		case EventKind.itemDenied:
			if (auto block = base.primary in blocks)
				block.denied = true;
			break;

		case EventKind.assistantStart:
			break;

		default: assert(0);
		}
	}

	OrderedEntry[] entries;
	foreach (origin, user; users)
	{
		if (user.pending || user.hidden) continue;
		auto body = selectVisibleUser(history, origin, replayUserMeta);
		entries ~= OrderedEntry(user.order, HistoryOutlineEntry(origin, HistoryOutlineKind.user,
			body.text, body.label, body.labelIsPreview, user.steering, user.synthetic,
			native_origin: user.nativeOrigin));
	}
	foreach (origin, block; blocks)
	{
		auto order = DisplayOrder(block.row);
		if (block.ask)
		{
			if (!block.questionCount) continue;
			entries ~= OrderedEntry(order, HistoryOutlineEntry(origin, HistoryOutlineKind.question,
				block.text.text, question_count: block.questionCount, row: nullable(block.row)));
			if ((block.completed || block.row in completedRows) && !block.denied && block.hasAnswer)
				entries ~= OrderedEntry(order, HistoryOutlineEntry(origin, HistoryOutlineKind.answer,
					block.answer, row: nullable(block.row)));
		}
		else if (block.hasText)
			entries ~= OrderedEntry(order, HistoryOutlineEntry(origin, HistoryOutlineKind.agent,
				block.text.text, row: nullable(block.row)));
	}
	sort!((ref a, ref b) => a.before(b))(entries);
	auto result = new HistoryOutlineEntry[entries.length];
	foreach (i, ref entry; entries)
		result[i] = entry.entry;
	return result;
}
