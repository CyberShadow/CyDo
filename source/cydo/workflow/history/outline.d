module cydo.workflow.history.outline;

import cydo.foundation.json : JSONFragment, JSONPartial, isOwnedJson, jsonParse;
import cydo.domain.tasks.model : HistoryStore;
import cydo.domain.tasks.outline_text : OutlineUserBody, TextPrefix, selectOutlineUser;
package(cydo) import cydo.domain.tasks.outline_text : isOutlineWhitespaceOnly, outlineTextPrefix;
import cydo.protocol : Base, HistoryOutlineEntry, HistoryOutlineKind;
import cydo.protocol.user_event : UserEventInput;
import cydo.protocol.references : DisplayOrder, EventFlag, EventKind, UserConsumption;
import std.algorithm : sort;
import std.typecons : Nullable, nullable;

package(cydo):

auto readPayload(Payload, string field, alias project)
	(ref HistoryStore history, size_t seq)
{
	@JSONPartial static struct Envelope
	{
		mixin("Payload " ~ field ~ ";");
	}
	typeof(project(Payload.init)) result;
	static assert(isOwnedJson!(typeof(result)));
	history[seq].enter((scope const(ubyte)[] bytes) {
		auto envelope = jsonParse!Envelope(cast(const(char)[]) bytes);
		result = project(__traits(getMember, envelope, field));
	});
	return result;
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
	bool ask, denied;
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
		@JSONPartial static struct Receipt { UserEventInput unconfirmedUserEvent; }
		OutlineUserBody body;
		history[origin].enter((scope const(ubyte)[] bytes) {
			auto event = jsonParse!Receipt(cast(const(char)[]) bytes).unconfirmedUserEvent;
			body = selectOutlineUser(event, event.meta, true);
		});
		return body;
	}
	return history.memoizedOutlineUser(origin, replayUserMeta);
}

auto selectVisibleUser(alias hasMeta, Selector)(ref HistoryStore history, size_t origin,
	scope Selector select)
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
		auto body = select(ancestor);
		if (hasMeta(body))
			return body;
	}
	return select(origin);
}

auto foldOutlineUsers(ref HistoryStore history, size_t windowStart)
{
	User[int] users;
	foreach (seq, facts; history.eventFacts)
	{
		if (facts.kind == EventKind.other || facts.kind == EventKind.itemOutputDelta ||
			facts.kind == EventKind.sessionInit || facts.kind == EventKind.sessionMetadata ||
			facts.kind == EventKind.turnDelta || facts.kind == EventKind.itemAbandoned ||
			facts.kind == EventKind.turnStop || facts.kind == EventKind.turnResult)
			continue;

		const origin = cast(int) seq;
		const base = history.baseAt(seq);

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
				pending: pending,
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

		default: break;
		}
	}
	return users;
}

struct HiddenBlockOrigins
{
	private bool[int] sidechainRows, abandonedBlocks;

	bool hidesRow(int row)
	{
		return (row in sidechainRows) !is null;
	}

	bool hides(int origin, int row, ubyte flags)
	{
		return hidesRow(row) || (origin in abandonedBlocks) !is null ||
			(flags & (EventFlag.sidechain | EventFlag.nested)) != 0;
	}
}

HiddenBlockOrigins hiddenBlockOrigins(ref HistoryStore history)
{
	// Row scope and abandonment can arrive after a block's last text
	// update. Resolve these exclusions before reading any block payload.
	HiddenBlockOrigins hidden;
	foreach (seq, facts; history.eventFacts)
	{
		if ((facts.kind == EventKind.turnStop || facts.kind == EventKind.turnDelta) &&
			(facts.flags & EventFlag.sidechain))
		{
			const row = history.rowBaseAt(seq);
			if (row >= 0)
				hidden.sidechainRows[row] = true;
		}
		else if (facts.kind == EventKind.itemAbandoned)
		{
			const origin = history.primaryBaseAt(seq);
			if (origin >= 0)
				hidden.abandonedBlocks[origin] = true;
		}
	}
	return hidden;
}

// Keep the fold in parity with the browser's full-replay capture in
// web/src/testing/outlineStreams.test.ts, checked by outline_test.d.
// Window parity is exercised by tests/harness/conversation-outline-window.test.ts.
HistoryOutlineEntry[] historyOutline(ref HistoryStore history, size_t windowStart,
	scope string delegate(ref const UserEventInput) replayUserMeta)
{
	assert(windowStart <= history.length);
	if (!windowStart) return null;

	auto hidden = hiddenBlockOrigins(history);
	auto users = foldOutlineUsers(history, windowStart);
	Block[int] blocks;
	foreach (seq, facts; history.eventFacts)
	{
		const origin = cast(int) seq;
		const base = history.baseAt(seq);
		switch (facts.kind)
		{
		case EventKind.textStart:
		case EventKind.toolStart:
			if (base.primary >= 0)
			{
				if (hidden.hidesRow(base.row)) break;
				if (auto block = base.primary in blocks)
					if (block.ask && (facts.flags & EventFlag.hasInput))
						block.replaceQuestions(JSONFragment(base.ask.json));
				break;
			}
			// Block entries use the start sequence, independently of
			// where their containing row began.
			if (seq >= windowStart || hidden.hides(origin, base.row, facts.flags)) break;
			if (facts.kind == EventKind.textStart)
			{
				Block block = Block(row: base.row);
				if (facts.flags & EventFlag.hasText)
					block.appendText(readPayload!(TextEvent, "event", (TextEvent event) => event.text.get)(history, seq));
				blocks[origin] = block;
			}
			else if (facts.flags & EventFlag.ask)
			{
				Block block = Block(row: base.row, ask: true);
				block.replaceQuestions(JSONFragment(base.ask.json));
				blocks[origin] = block;
			}
			break;

		case EventKind.itemDelta:
			if (auto block = base.primary in blocks)
				if (!block.ask && (block.text.points < TextPrefix.limit || !block.hasText))
				{
					block.appendText(readPayload!(Delta, "event", (Delta event) => event.content)(history, seq));
				}
			break;

		case EventKind.itemCompleted:
			if (auto block = base.primary in blocks)
			{
				if (block.ask)
				{
					if (facts.flags & EventFlag.hasInput)
						block.replaceQuestions(JSONFragment(base.ask.json));
				}
				else if (facts.flags & EventFlag.hasText)
				{
					block.text = TextPrefix.init;
					block.hasText = false;
					block.appendText(readPayload!(TextEvent, "event", (TextEvent event) => event.text.get)(history, seq));
				}
			}
			break;

		case EventKind.itemResult:
			if (auto block = base.primary in blocks)
				if (block.ask && block.questionCount)
					block.replaceAnswer(JSONFragment(base.ask.json));
			break;

		case EventKind.itemDenied:
			if (auto block = base.primary in blocks)
				block.denied = true;
			break;

		default: break;
		}
	}

	OrderedEntry[] entries;
	foreach (origin, user; users)
	{
		if (user.pending || user.hidden) continue;
		auto body = selectVisibleUser!(body => body.hasMeta)(history, origin,
			(size_t seq) => selectUserOrigin(history, seq, replayUserMeta));
		entries ~= OrderedEntry(user.order, HistoryOutlineEntry(origin, HistoryOutlineKind.user,
			body.text, body.label, body.labelIsPreview, body.hasMeta ? body.markdown : user.synthetic,
			user.steering, user.synthetic,
			native_origin: user.nativeOrigin));
	}
	foreach (origin, block; blocks)
	{
		auto order = DisplayOrder(block.row);
		if (block.ask)
		{
			if (!block.questionCount) continue;
			entries ~= OrderedEntry(order, HistoryOutlineEntry(origin, HistoryOutlineKind.question,
				block.text.text, markdown: true, question_count: block.questionCount, row: nullable(block.row)));
			if (!block.denied && block.hasAnswer)
				entries ~= OrderedEntry(order, HistoryOutlineEntry(origin, HistoryOutlineKind.answer,
					block.answer, row: nullable(block.row)));
		}
		else if (block.hasText)
			entries ~= OrderedEntry(order, HistoryOutlineEntry(origin, HistoryOutlineKind.agent,
				block.text.text, markdown: true, row: nullable(block.row)));
	}
	sort!((ref a, ref b) => a.before(b))(entries);
	auto result = new HistoryOutlineEntry[entries.length];
	foreach (i, ref entry; entries)
		result[i] = entry.entry;
	return result;
}
