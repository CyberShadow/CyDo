module cydo.workflow.history.abbrev;

import std.logger : tracef;

import ae.utils.json : JSONFragment, JSONOptional, JSONPartial, jsonParse;

import cydo.domain.tasks.model : extractEventFromEnvelope, parseRawTaskEnvelope;
import cydo.foundation.text.jsonl : JsonlRowError;
import cydo.protocol : translatedEventAs;

/// Fields used to extract message text after the site's outer parse.
package(cydo) mixin template MessageTextFields()
{
	@JSONOptional JSONFragment text, result, content, message, params;
	@JSONOptional bool pending;
	@JSONOptional string delta_type;
}

/// Read the first available message text from the already-parsed event.
package(cydo) string messageText(P)(const ref P event)
{
	static string stringText(JSONFragment value)
	{
		return value.json.length && value.json[0] == '"' ? jsonParse!string(value.json) : null;
	}
	static string blockText(JSONFragment value)
	{
		@JSONPartial static struct Block { string type, text; }
		string text;
		foreach (ref block; jsonParse!(Block[])(value.json))
			if (block.type == "text")
				text ~= block.text;
		return text;
	}

	string text;
	if (!event.pending && (text = stringText(event.text)).length)
		return text;
	if ((text = stringText(event.result)).length)
		return text;
	if (event.delta_type == "text_delta" && (text = stringText(event.content)).length)
		return text;

	JSONFragment wrappedContent;
	if (event.message.json.length && event.message.json[0] == '{')
	{
		@JSONPartial static struct Message { JSONFragment content; }
		wrappedContent = jsonParse!Message(event.message.json).content;
		if (!event.pending && (text = stringText(wrappedContent)).length)
			return text;
	}

	if (event.params.json.length && event.params.json[0] == '{')
	{
		@JSONPartial static struct Params { JSONFragment item; }
		auto item = jsonParse!Params(event.params.json).item;
		if (item.json.length && item.json[0] == '{')
		{
			@JSONPartial static struct Item { JSONFragment text; }
			if ((text = stringText(jsonParse!Item(item.json).text)).length)
				return text;
		}
	}

	if (event.content.json.length && event.content.json[0] == '[')
	{
		try
		{
			if ((text = blockText(event.content)).length)
				return text;
		}
		catch (Exception) {}
	}
	if (wrappedContent.json.length && wrappedContent.json[0] == '[')
	{
		try return blockText(wrappedContent);
		catch (Exception e)
			tracef("messageText: wrapped block parse error: %s", e.msg);
	}
	return "";
}

// The middle truncation keeps up to threshold / 2 - 3 bytes on each side.
private enum minimumMessageLimit = 6;

private string abbreviateText(string text, size_t threshold)
{
	import std.regex : replaceAll;
	import std.utf : validate;
	import ae.utils.regex : re;

	validate(text);
	text = text.replaceAll(re!`\s+`, " ");
	if (text.length <= threshold)
		return text;
	auto keepEach = threshold / 2 - 3;
	return truncateMiddle(text, keepEach, keepEach);
}

private enum omission = " [...] ";

private string truncateMiddle(string text, size_t headEnd, size_t tailBytes)
{
	auto tailStart = text.length - tailBytes;
	while ((text[headEnd] & 0xC0) == 0x80)
		--headEnd;
	while (tailStart < text.length && (text[tailStart] & 0xC0) == 0x80)
		++tailStart;
	return text[0 .. headEnd] ~ omission ~ text[tailStart .. $];
}

private struct ContextLimits
{
	size_t totalBudget = 2_500;
	size_t perMessageLimit = 256;
	int maxTurns = 4;
}

private enum productionContext = ContextLimits();

package(cydo) bool isPendingEnqueue(string uuid, bool pending)
{
	import std.algorithm : all, startsWith;
	import std.ascii : isDigit;

	enum prefix = "enqueue-";
	return pending && uuid.length > prefix.length && uuid.startsWith(prefix)
		&& uuid[prefix.length .. $].all!isDigit;
}

private struct QueueEchoLinks
{
	import cydo.protocol : UserMessageConsumedEvent;

	private struct UserRow
	{
		size_t index, count;
		bool steering;
		string uuid, aliasUuid;
	}

	private struct Consumption
	{
		UserMessageConsumedEvent event;
		size_t count;
	}

	private UserRow[string] pendingRows;
	private UserRow[][string] confirmedRows, aliases;
	private Consumption[string] consumptions;
	private string[][string] incoming;
	void recordConsumed(UserMessageConsumedEvent event)
	{
		auto consumption = &consumptions.require(event.uuid);
		consumption.event = event;
		++consumption.count;
		if (event.native_uuid.length)
			incoming.require(event.native_uuid) ~= event.uuid;
	}

	void recordUser(string uuid, string aliasUuid, size_t index, bool pending, bool queueEcho, bool steering)
	{
		if (pending)
		{
			if (queueEcho)
			{
				auto row = &pendingRows.require(uuid);
				row.index = index;
				++row.count;
			}
			return;
		}

		auto row = UserRow(index, 1, steering, uuid, aliasUuid);
		if (uuid.length)
			confirmedRows.require(uuid) ~= row;
		if (aliasUuid.length)
			aliases.require(aliasUuid) ~= row;
	}

	private const(UserRow)[] laterConfirmations(string target, size_t echoIndex) const
	{
		const(UserRow)[] rows = confirmedRows.get(target, null);
		while (rows.length && rows[0].index <= echoIndex)
			rows = rows[1 .. $];
		return rows;
	}

	size_t supersedingRow(string echo) const
	{
		auto consumption = echo in consumptions;
		auto pending = echo in pendingRows;
		if (pending is null || pending.count != 1 || (consumption !is null && consumption.count != 1))
			return size_t.max;
		auto target = consumption is null ? null : consumption.event.native_uuid;
		auto confirmations = laterConfirmations(target, pending.index);
		const(UserRow)[] aliasRows = aliases.get(echo, null);
		while (aliasRows.length && aliasRows[0].index <= pending.index)
			aliasRows = aliasRows[1 .. $];
		if (confirmations.length > 1 || aliasRows.length > 1
			|| (confirmations.length && aliasRows.length && confirmations[0].index != aliasRows[0].index))
			return size_t.max;
		if (!confirmations.length && !aliasRows.length)
			return size_t.max;
		auto row = confirmations.length ? confirmations[0] : aliasRows[0];
		if (row.aliasUuid != echo)
			if (auto aliased = row.aliasUuid in pendingRows)
				if (aliased.index < row.index)
					return size_t.max;
		foreach (other; incoming.get(row.uuid, null))
			if (other != echo && other in pendingRows)
				return size_t.max;
		if (confirmations.length && consumption.event.consumed_as != (row.steering ? "steering" : "turn_start"))
			return size_t.max;
		if (consumption !is null && consumption.event.consumed_as == "cancelled")
			return size_t.max;
		return row.index;
	}


}

@JSONPartial private struct QueueEvent
{
	@JSONOptional string item_type, uuid, native_submission_uuid, browser_nonce, correlation_id,
		consumed_as, native_uuid, parent_tool_use_id;
	@JSONOptional bool pending, is_replay, is_sidechain, is_steering;
	@JSONOptional string[] merged_uuids;
}

/// Explicit conversation merge and cancellation events.
private struct QueuePresentation
{
	private struct VisibleUser
	{
		size_t index;
		string uuid, aliasUuid, nonce, parent;
		bool sidechain, pending;
		string[] merged;

		bool matches(string identity) const
		{
			import std.algorithm : canFind;
			return identity.length && (identity == uuid || identity == aliasUuid || identity == nonce || merged.canFind(identity));
		}
	}

	private VisibleUser[] users;
	private bool[size_t] removed;
	private size_t[string] mergeOwners;

	bool hidden(size_t row) const { return (row in removed) !is null; }

	void observe(string type, QueueEvent event, size_t index)
	{
		import std.algorithm : any;

		switch (type)
		{
			case "item/started":
				auto start = event;
				if (auto owner = start.uuid in mergeOwners)
					if (!hidden(*owner))
					{
						removed[index] = true;
						return;
					}
				string[] mergedMembers;
				if (!start.pending || start.is_replay)
				{
					foreach (ref user; users)
						if (!hidden(user.index) && user.parent == start.parent_tool_use_id
							&& !isPendingEnqueue(user.uuid, user.pending)
							&& ((start.native_submission_uuid.length && user.uuid == start.native_submission_uuid)
								|| (user.pending && start.browser_nonce.length && user.nonce == start.browser_nonce)))
						{
							removed[user.index] = true;
							mergedMembers = user.merged;
							if (!start.native_submission_uuid.length)
								start.native_submission_uuid = user.aliasUuid;
							if (!start.browser_nonce.length && !start.is_replay)
								start.browser_nonce = user.nonce;
							break;
						}
					foreach (member; mergedMembers)
						mergeOwners[member] = index;
				}
				users ~= VisibleUser(index, start.uuid, start.native_submission_uuid, start.browser_nonce,
					start.parent_tool_use_id, start.is_sidechain, start.pending, mergedMembers);
				return;
			case "user_message/consumed":
				auto consumed = event;
				foreach (ref user; users)
					if (!hidden(user.index) && ((consumed.uuid.length && user.uuid == consumed.uuid)
						|| (consumed.correlation_id.length && user.nonce == consumed.correlation_id)))
					{
						if (consumed.consumed_as == "cancelled")
							removed[user.index] = true;
						else if (consumed.native_uuid.length)
							user.aliasUuid = consumed.native_uuid;
						break;
					}
				return;
			case "user_message/merged":
				auto merge = event;
				VisibleUser* canonical;
				foreach (ref user; users)
					if (!hidden(user.index) && !user.parent.length && !user.sidechain && !user.pending
						&& user.matches(merge.uuid))
					{
						if (canonical !is null)
							return;
						canonical = &user;
					}
				foreach (ref user; users)
					if (&user != canonical && !hidden(user.index) && !user.parent.length && !user.sidechain
						&& (canonical !is null || !isPendingEnqueue(user.uuid, user.pending))
						&& merge.merged_uuids.any!(member => user.matches(member)))
						removed[user.index] = true;
				if (canonical !is null)
				{
					foreach (member; canonical.merged)
						mergeOwners.remove(member);
					canonical.merged = merge.merged_uuids;
					foreach (member; canonical.merged)
					{
						mergeOwners[member] = canonical.index;
					}
				}
				return;
			default:
				return;
		}
	}
}

package(cydo) struct QueueHistory
{
	import cydo.protocol : UserMessageConsumedEvent;

	private QueueEchoLinks links;
	private QueuePresentation presentation;
	private string[size_t] pendingEchoes;

	void observe(string type, string event, size_t index)
	{
		if (type != "item/started" && type != "user_message/consumed" && type != "user_message/merged")
			return;

		auto row = jsonParse!QueueEvent(event);
		if (type == "item/started")
		{
			if (row.item_type != "user_message")
				return;
			auto queueEcho = isPendingEnqueue(row.uuid, row.pending);
			if (queueEcho)
				pendingEchoes[index] = row.uuid;
			links.recordUser(row.uuid, row.native_submission_uuid, index, row.pending, queueEcho, row.is_steering);
		}
		else if (type == "user_message/consumed")
			links.recordConsumed(UserMessageConsumedEvent(uuid: row.uuid, consumed_as: row.consumed_as,
				native_uuid: row.native_uuid));
		presentation.observe(type, row, index);
	}

	void reconcile()
	{
		foreach (index, uuid; pendingEchoes)
			if (!presentation.hidden(index))
			{
				auto target = links.supersedingRow(uuid);
				if (target != size_t.max && !presentation.hidden(target))
					presentation.removed[index] = true;
			}
	}

	bool hidden(size_t row) const { return presentation.hidden(row); }
}

private enum AssistantTextKind { none, item, completion, delta, result }

@JSONPartial
private struct HistoryEventHead
{
	@JSONOptional size_t row;
	string type;
	@JSONOptional string item_type, item_id, name;
	@JSONOptional bool is_steering;
	@JSONOptional JSONFragment tool_result;
	mixin MessageTextFields;
	string resolvedText;
	AssistantTextKind assistantTextKind;

	bool isUserMessage() const { return type == "item/started" && item_type == "user_message"; }
	bool isToolStart() const { return type == "item/started" && item_type == "tool_use"; }
}

private HistoryEventHead[] parseHistory(string[] envelopes, string sourcePath)
{
	import std.algorithm : filter;
	import std.array : array;
	import std.string : strip;

	QueueHistory queue;
	HistoryEventHead[] history;
	foreach (i, envelope; envelopes)
	{
		if (sourcePath !is null && envelope.strip.length == 0)
			continue;

		string event;
		HistoryEventHead head;
		if (sourcePath is null)
		{
			auto view = parseRawTaskEnvelope(envelope);
			if (view.isUnconfirmed)
				continue;
			event = view.event;
			head = translatedEventAs!HistoryEventHead(event);
			if (head.type != "item/started" || head.isUserMessage)
				queue.observe(head.type, event, i);
		}
		else
		{
			try
			{
				event = extractEventFromEnvelope(envelope);
				if (event.length == 0)
					continue;
				head = jsonParse!HistoryEventHead(event);
				if (head.type != "item/started" || head.isUserMessage)
					queue.observe(head.type, event, i);
			}
			catch (Exception e)
				throw new JsonlRowError(sourcePath, i + 1, e);
		}
		head.row = i;
		history ~= head;
	}
	resolveAssistantItems(history, sourcePath);
	queue.reconcile();
	return history.filter!(head => !head.isUserMessage || !queue.hidden(head.row)).array;
}

// Resolve text blocks in display order before the reverse context walk.
private void resolveAssistantItems(HistoryEventHead[] history, string sourcePath)
{
	import std.array : appender;

	struct Item
	{
		string kind;
		size_t row;
		typeof(appender!string()) text;
	}

	Item[string] items;
	size_t turnStart;
	bool abandonedText;
	foreach (i, ref event; history)
	{
		try
		{
			if (event.isUserMessage)
			{
				turnStart = i + 1;
				abandonedText = false;
			}
			else if (event.type == "turn/result")
			{
				import std.algorithm : any;

				if (!abandonedText && !history[turnStart .. i].any!(
					row => row.assistantTextKind == AssistantTextKind.item && row.resolvedText.length))
				{
					event.assistantTextKind = AssistantTextKind.result;
					event.resolvedText = messageText(event);
					if (event.resolvedText.length)
						foreach (ref row; history[turnStart .. i])
							if (row.assistantTextKind == AssistantTextKind.completion)
							{
								row.assistantTextKind = AssistantTextKind.none;
								row.resolvedText = null;
							}
				}
				turnStart = i + 1;
				abandonedText = false;
			}

			if (event.type == "item/started" && event.item_id.length)
			{
				auto item = Item(event.item_type, i, appender!string());
				if (item.kind == "text")
				{
					if (event.text.json.length && event.text.json != "null")
						item.text.put(jsonParse!string(event.text.json));
					event.assistantTextKind = AssistantTextKind.item;
					event.resolvedText = item.text.data;
				}
				items[event.item_id] = item;
				continue;
			}

			auto item = event.item_id in items;
			if (event.type == "item/completed")
			{
				if (item is null)
				{
					if (event.item_type == "text")
					{
						event.assistantTextKind = AssistantTextKind.completion;
						event.resolvedText = messageText(event);
					}
				}
				else if (item.kind == "text" && event.text.json.length && event.text.json != "null")
				{
					item.text = appender!string();
					item.text.put(jsonParse!string(event.text.json));
					history[item.row].resolvedText = item.text.data;
				}
			}
			else if (event.type == "item/delta" && event.delta_type == "text_delta")
			{
				if (item is null)
				{
					event.assistantTextKind = AssistantTextKind.delta;
					event.resolvedText = messageText(event);
				}
				else if (item.kind == "text")
				{
					item.text.put(messageText(event));
					history[item.row].resolvedText = item.text.data;
				}
			}
			else if (event.type == "item/abandoned" && item !is null)
			{
				if (item.kind == "text")
				{
					auto start = &history[item.row];
					abandonedText |= start.resolvedText.length > 0;
					start.assistantTextKind = AssistantTextKind.none;
					start.resolvedText = null;
				}
				item.kind = null;
			}
		}
		catch (Exception e)
		{
			if (sourcePath is null)
				throw e;
			throw new JsonlRowError(sourcePath, event.row + 1, e);
		}
	}
}

private enum EntryKind { user, assistant, replaceAssistant, collapsed, tool }

private void walkHistoryInReverse(HistoryEventHead[] history, bool delegate(EntryKind, string, ref HistoryEventHead) visit,
	string sourcePath = null)
{
	bool seenAssistantText = false;
	bool turnCollapsed = false;
	// True when the most-recent "A:" entry came from a non-streaming source
	// (turn/result or item/completed) that can be superseded by a later
	// item/delta text_delta event for the same turn.  This prevents spurious
	// "[...]" entries when multiple event types carry the same assistant text:
	//   Claude live:   item/delta (set) -> item/completed (no text) -> turn/result (skip)
	//   Claude history: item/completed (set, no delta follows) -> correct
	//   Codex:         turn/result (set, no delta follows) -> correct
	//   Copilot:       turn/result (set) -> item/completed (replace) -> item/delta (replace)
	bool lastEntryFromNonDelta = false;
	string lastItemId;

	string readMessage(ref HistoryEventHead head)
	{
		try
			return messageText(head);
		catch (Exception e)
		{
			if (sourcePath is null)
				throw e;
			throw new JsonlRowError(sourcePath, head.row + 1, e);
		}
	}

	foreach_reverse (ref head; history)
	{
		EntryKind kind;
		string text;
		if (head.isUserMessage)
		{
			text = readMessage(head);
			seenAssistantText = false;
			turnCollapsed = false;
			lastEntryFromNonDelta = false;
			lastItemId = null;
			kind = EntryKind.user;
		}
		else if (head.assistantTextKind == AssistantTextKind.result)
		{
			if (seenAssistantText || !head.resolvedText.length)
				continue;
			text = head.resolvedText;
			seenAssistantText = true;
			lastEntryFromNonDelta = true;
			kind = EntryKind.assistant;
		}
		else if (head.assistantTextKind != AssistantTextKind.none && head.resolvedText.length)
		{
			text = head.resolvedText;

			if (!seenAssistantText)
			{
				seenAssistantText = true;
				lastEntryFromNonDelta = head.assistantTextKind == AssistantTextKind.completion;
				lastItemId = head.item_id;
				kind = EntryKind.assistant;
			}
			else if (lastEntryFromNonDelta && !turnCollapsed && (!lastItemId.length || lastItemId == head.item_id))
			{
				kind = EntryKind.replaceAssistant;
				lastEntryFromNonDelta = head.assistantTextKind == AssistantTextKind.completion;
				lastItemId = head.item_id;
			}
			else
			{
				if (!turnCollapsed)
				{
					turnCollapsed = true;
					kind = EntryKind.collapsed;
				}
				else
					continue;
			}
		}
		else if (head.isToolStart || (head.type == "item/result" && head.tool_result.json !is null))
		{
			if (!seenAssistantText || (turnCollapsed && !head.isToolStart))
				continue;
			turnCollapsed = true;
			lastEntryFromNonDelta = false;
			kind = head.isToolStart ? EntryKind.tool : EntryKind.collapsed;
			text = head.name;
		}
		else
			continue;

		if (!visit(kind, text, head))
			break;
	}
}

/// Visit selected assistant text with the index of the preceding user envelope.
private string buildAbbreviatedHistoryFromStrings(string[] envelopes, ContextLimits limits,
	string sourcePath = null)
{
	import std.algorithm : filter, map, reverse;
	import std.array : join;
	import std.conv : to;
	auto history = parseHistory(envelopes, sourcePath);
	int userMsgCount = 0;
	int toolUseCount = 0;
	foreach (ref head; history)
	{
		if (head.isUserMessage)
			userMsgCount++;
		if (head.isToolStart)
			toolUseCount++;
	}

	struct Entry
	{
		string text;
		bool userBoundary;
	}

	Entry[] entries;
	size_t totalLen;
	bool append(string entry, bool userBoundary = false)
	{
		if (entry.length > limits.totalBudget - totalLen)
			return false;
		totalLen += entry.length;
		entries ~= Entry(entry, userBoundary);
		return true;
	}

	string pendingAssistant;
	bool flushAssistant()
	{
		if (!pendingAssistant.length)
			return true;
		auto text = pendingAssistant;
		pendingAssistant = null;
		return append("A: " ~ abbreviateText(text, limits.perMessageLimit));
	}

	bool pendingCollapse;
	bool flushCollapse()
	{
		if (!pendingCollapse)
			return true;
		pendingCollapse = false;

		return append("[...]");
	}

	walkHistoryInReverse(history, (EntryKind kind, string text, ref HistoryEventHead event) {
		if (kind != EntryKind.replaceAssistant && !flushAssistant())
			return false;
		if (kind != EntryKind.tool && kind != EntryKind.collapsed && !flushCollapse())
			return false;

		final switch (kind)
		{
			case EntryKind.user:
				return append(text.length ? "USER: " ~ abbreviateText(text, limits.perMessageLimit) : null, true);
			case EntryKind.assistant:
			case EntryKind.replaceAssistant:
				pendingAssistant = text;
				return true;
			case EntryKind.tool:
			case EntryKind.collapsed:
				pendingCollapse = true;
				return true;
		}
	}, sourcePath);
	flushAssistant();
	flushCollapse();

	entries.reverse();
	int turnCount;
	size_t sliceFrom;
	foreach_reverse (i, ref entry; entries)
	{
		if (entry.userBoundary)
		{
			turnCount++;
			if (turnCount <= limits.maxTurns)
				sliceFrom = i;
		}
	}
	if (turnCount > limits.maxTurns)
		entries = entries[sliceFrom .. $];

	string header = "[Session: " ~ userMsgCount.to!string ~ " user messages, "
		~ toolUseCount.to!string ~ " tool uses]\n\n";
	return header ~ entries.map!(entry => entry.text)
		.filter!(text => text !is null).join("\n\n");
}

package(cydo) string buildAbbreviatedHistoryFromStrings(string[] envelopes, string sourcePath = null)
{
	return buildAbbreviatedHistoryFromStrings(envelopes, productionContext, sourcePath);
}

@("Claude context is excluded from the abbreviated conversation")
unittest
{
	string envelope(string event)
	{
		return `{"sid":1,"timestamp":0,"event":` ~ event ~ `}`;
	}

	enum promptContext = `{"type":"agent/context","anchor_kind":"user_message","text":"prompt hook"}`;
	enum toolContext = `{"type":"agent/context","anchor_kind":"tool_result","text":"tool hook","extras":{"type":"item/started","item_type":"user_message"}}`;
	auto prompt = envelope(`{"type":"item/started","item_type":"user_message","text":"prompt"}`);
	auto reply = envelope(`{"type":"turn/result","result":"reply"}`);
	auto history = buildAbbreviatedHistoryFromStrings([
		prompt, envelope(promptContext), reply, envelope(toolContext),
	]);
	assert(history == buildAbbreviatedHistoryFromStrings([prompt, reply]), history);
}

unittest
{
	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto history = buildAbbreviatedHistoryFromStrings([
		envelope(`{"type":"item/started","item_type":"user_message","text":"hello from user"}`),
	]);

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello from user");
}

unittest
{
	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto history = buildAbbreviatedHistoryFromStrings([
		envelope(`{"type":"turn/result","result":"assistant reply"}`),
	]);

	assert(history == "[Session: 0 user messages, 0 tool uses]\n\nA: assistant reply");
}

unittest
{
	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto history = buildAbbreviatedHistoryFromStrings([
		envelope(`{"type":"item/started","item_type":"user_message","text":"Run the command"}`),
		envelope(`{"type":"item/started","item_type":"tool_use","text":"shell"}`),
		envelope(`{"type":"item/result","tool_result":{"ok":true}}`),
		envelope(`{"type":"turn/result","result":"Command finished."}`),
	]);

	assert(history == "[Session: 1 user messages, 1 tool uses]\n\nUSER: Run the command\n\n[...]\n\nA: Command finished.");
}

unittest
{
	import std.array : replicate;
	import std.algorithm : canFind;

	auto original = ("a" ~ "\n") ~ ("b" ~ " ").replicate(200);
	auto abbreviated = abbreviateText(original, 256);

	assert(abbreviated.canFind(" [...] "));
	assert(abbreviated.length == 257);
	assert(!abbreviated.canFind("\n"));
}

@("Message text decodes fields in priority order and preserves legacy fallbacks")
unittest
{
	@JSONPartial static struct Probe
	{
		mixin MessageTextFields;
	}
	foreach (event, expected; [
		`{"text":"top","result":"later"}`: "top",
		`{"text":"","result":"result"}`: "result",
		`{"content":"delta","delta_type":"text_delta"}`: "delta",
		`{"message":{"content":"wrapped"}}`: "wrapped",
		`{"params":{"item":{"text":"item"}}}`: "item",
		`{"content":[{"type":"text","text":"flat"}]}`: "flat",
		`{"message":{"content":[{"type":"text","text":"wrapped blocks"}]}}`: "wrapped blocks",
		`{}`: "",
		`{"pending":true,"text":"ignore","content":[{"type":"text","text":"blocks"}]}`: "blocks",
		`{"content":"thought","delta_type":"thinking_delta"}`: "",
		`{"content":[[],{"type":"text","text":"ignore"}],"message":{"content":[{"type":"text","text":"fallback"}]}}`: "fallback",
	])
	{
		auto probe = jsonParse!Probe(event);
		assert(messageText(probe) == expected, event);
	}
}

unittest
{
	auto history = buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"user_message","text":"Run the command"}}`,
		`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"tool_use","text":"shell","input":{"query":"user_message"}}}`,
	]);

	assert(history == "[Session: 1 user messages, 1 tool uses]\n\nUSER: Run the command");
}

unittest
{
	auto history = buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"item_type":"user_message","text":"hello from user","type":"item\/started"}}`,
	]);

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello from user");
}

unittest
{
	string historyWithResult(string result)
	{
		return buildAbbreviatedHistoryFromStrings([
			`{"tid":1,"ts":0,"event":` ~ result ~ `}`,
			`{"tid":1,"ts":0,"event":{"type":"turn/result","result":"Command finished."}}`,
		]);
	}

	enum header = "[Session: 0 user messages, 0 tool uses]\n\n";
	assert(historyWithResult(`{"tool_result":{"ok":true},"type":"item\/result"}`)
		== header ~ "[...]\n\nA: Command finished.");
	assert(historyWithResult(`{"type":"item/result"}`)
		== header ~ "A: Command finished.");
	assert(historyWithResult(`{"type":"item/result","metadata":{"tool_result":{"ok":true}}}`)
		== header ~ "A: Command finished.");
}

@("Abbreviated history counts and collapses only outer tool starts")
unittest
{
	enum tool = `{"tid":1,"event":{"item_type":"tool_use","type":"item\/started"}}`;
	enum decoy = `{"tid":1,"event":{"item_type":"text","input":{"item_type":"tool_use"},"type":"item/started"}}`;
	enum reply = `{"tid":1,"event":{"result":"reply","type":"turn/result"}}`;
	enum oneTool = "[Session: 0 user messages, 1 tool uses]\n\n";
	enum noTools = "[Session: 0 user messages, 0 tool uses]\n\n";

	assert(buildAbbreviatedHistoryFromStrings([tool]) == oneTool);
	assert(buildAbbreviatedHistoryFromStrings([decoy]) == noTools);
	assert(buildAbbreviatedHistoryFromStrings([tool, reply]) == oneTool ~ "[...]\n\nA: reply");
	assert(buildAbbreviatedHistoryFromStrings([decoy, reply]) == noTools ~ "A: reply");
}

@("Abbreviated history ignores nested text_delta on a non-text delta")
unittest
{
	assert(buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"event":{"type":"item/started","item_type":"text","item_id":"reply"}}`,
		`{"tid":1,"event":{"item_id":"reply","text":"observable if misclassified","delta_type":"thinking_delta",`
			~ `"input":{"delta_type":"text_delta"},"type":"item/delta"}}`,
	]) == "[Session: 0 user messages, 0 tool uses]\n\n");
}

@("Abbreviated history recognizes escaped assistant event types")
unittest
{
	enum header = "[Session: 0 user messages, 0 tool uses]\n\n";
	assert(buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"result":"turn reply","type":"turn\/result"}}`,
	]) == header ~ "A: turn reply");
	assert(buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"item_type":"text","text":"completed reply","type":"item\/completed"}}`,
	]) == header ~ "A: completed reply");
	assert(buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"content":"streamed reply","delta_type":"text_delta","type":"item\/delta"}}`,
	]) == header ~ "A: streamed reply");
}

@("Abbreviated history ignores assistant event types in tool inputs")
unittest
{
	enum header = "[Session: 0 user messages, 1 tool uses]\n\n";
	foreach (input; [
		`{"type":"turn/result","result":"nested reply"}`,
		`{"type":"item/completed","item_type":"text","text":"nested reply"}`,
		`{"type":"item/delta","delta_type":"text_delta","content":"nested reply"}`,
	])
	{
		auto envelope = `{"tid":1,"ts":0,"event":{"item_type":"tool_use","text":"tool label","input":`
			~ input ~ `,"type":"item/started"}}`;
		assert(buildAbbreviatedHistoryFromStrings([envelope]) == header);
	}
}

@("Abbreviated live history skips unconfirmed user messages")
unittest
{
	import ae.utils.json : JSONFragment, toJson;
	import cydo.protocol : TaskEventEnvelope, UnconfirmedUserEventEnvelope;

	auto unconfirmed = UnconfirmedUserEventEnvelope(1, JSONFragment(
		`{"type":"item/started","item_type":"user_message","text":"queued"}`), "nonce");
	auto canonical = TaskEventEnvelope(1, 0, JSONFragment(
		`{"type":"item/started","item_type":"user_message","text":"confirmed"}`));
	auto history = buildAbbreviatedHistoryFromStrings([toJson(unconfirmed), toJson(canonical)]);

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: confirmed");
}

@("Abbreviated live history rejects envelopes without a history event")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	assertThrown!AssertError(buildAbbreviatedHistoryFromStrings([`{"tid":1,"ts":0}`]));
}

@("Abbreviated live history rejects a malformed translated event")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	assertThrown!AssertError(buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":[]}}`,
	]));
}

@("replay history reports malformed rows at their physical line")
unittest
{
	import std.algorithm : startsWith;
	import std.exception : collectExceptionMsg;

	enum path = "/replay/context.jsonl";
	foreach (badRow; [
		`{"sid":1,"timestamp":0,`,
		`{"sid":1,"timestamp":0,"event":{"type":"item/started","item_type":[]}}`,
	])
	{
		auto message = collectExceptionMsg(buildAbbreviatedHistoryFromStrings([
			`{"sid":1,"timestamp":0}`,
			" \t",
			badRow,
		], path));
		assert(message.startsWith(path ~ ":3: "), message);
	}
}

@("replay history skips blank lines and valid envelopes without events")
unittest
{
	auto history = buildAbbreviatedHistoryFromStrings([
		`{"sid":1,"timestamp":0}`,
		"",
		`{"sid":1,"timestamp":0,"event":{"type":"item/started","item_type":"user_message","text":"hello"}}`,
		" \t",
		`{"sid":1,"timestamp":0,"metadata":{"event":{"type":"turn/result","result":"hidden"}}}`,
	], "/replay/context.jsonl");

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello");
}

@("Abbreviated history parses one translated event per live envelope")
unittest
{
	import cydo.protocol : translatedEventParses;
	import cydo.domain.tasks.model : taskEnvelopeParses;
	auto envelopesBefore = taskEnvelopeParses;
	auto before = translatedEventParses;
	auto text = buildAbbreviatedHistoryFromStrings([
		`{"tid":7,"event":{"type":"item/started","item_type":"user_message","text":"hello"}}`,
		`{"tid":7,"event":{"type":"turn/result","result":"reply"}}`,
	]);
	assert(translatedEventParses == before + 2);
	assert(taskEnvelopeParses == envelopesBefore + 2);
	assert(text == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello\n\nA: reply");
}

@("Claude live and replay history select the latest visible text block")
unittest
{
	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto user = envelope(`{"type":"item/started","item_type":"user_message","text":"Latest question"}`);
	auto earlier = envelope(`{"type":"item/started","item_id":"cc-block-0","item_type":"text"}`);
	auto latest = envelope(`{"type":"item/started","item_id":"cc-block-1","item_type":"text"}`);
	auto thinking = envelope(`{"type":"item/started","item_id":"cc-block-2","item_type":"thinking"}`);
	auto live = [
		user,
		earlier,
		envelope(`{"type":"item/delta","item_id":"cc-block-0","delta_type":"text_delta","content":"Earlier reply"}`),
		envelope(`{"type":"item/completed","item_id":"cc-block-0"}`),
		latest,
		envelope(`{"type":"item/delta","item_id":"cc-block-1","delta_type":"text_delta","content":"Latest reply"}`),
		envelope(`{"type":"item/completed","item_id":"cc-block-1"}`),
		thinking,
		envelope(`{"type":"item/delta","item_id":"cc-block-2","delta_type":"thinking_delta","content":"Internal note"}`),
		envelope(`{"type":"item/completed","item_id":"cc-block-2"}`),
	];
	auto replayVisible = [
		user,
		earlier,
		envelope(`{"type":"item/completed","item_id":"cc-block-0","text":"Earlier reply"}`),
		latest,
		envelope(`{"type":"item/completed","item_id":"cc-block-1","text":"Latest reply"}`),
	];
	auto replay = replayVisible ~ [
		thinking,
		envelope(`{"type":"item/completed","item_id":"cc-block-2","text":"Internal note"}`),
	];

	enum expected = "[Session: 1 user messages, 0 tool uses]\n\nUSER: Latest question\n\n[...]\n\nA: Latest reply";
	assert(buildAbbreviatedHistoryFromStrings(live) == expected);

	enum sourcePath = "history.jsonl";
	foreach (history; [replayVisible, replay])
	{
		assert(buildAbbreviatedHistoryFromStrings(history, sourcePath) == expected);
	}
}

@("Abbreviated history preserves UTF-8 at both truncation boundaries")
unittest
{
	import std.utf : validate;

	auto history = buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"event":{"type":"item/started","item_type":"user_message","text":"aéabcdefghéz"}}`,
	], ContextLimits(perMessageLimit: 10));
	validate(history);
	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: a [...] z", history);
}


@("Replacement assistant text stays within the abbreviated history budget")
unittest
{
	string[] history = [
		`{"tid":1,"event":{"type":"item/started","item_type":"user_message","text":"Hi"}}`,
		`{"tid":1,"event":{"type":"item/delta","delta_type":"text_delta","text":"A much longer streamed reply"}}`,
		`{"tid":1,"event":{"type":"turn/result","result":"Short"}}`,
	];
	enum header = "[Session: 1 user messages, 0 tool uses]\n\n";
	assert(buildAbbreviatedHistoryFromStrings(history, ContextLimits(totalBudget: 16)) == header);

	history[1] = `{"tid":1,"event":{"type":"item/delta","delta_type":"text_delta","text":"Yes"}}`;
	assert(buildAbbreviatedHistoryFromStrings(history, ContextLimits(totalBudget: 14))
		== header ~ "USER: Hi\n\nA: Yes");
}


@("Abbreviated history drops only queue echoes superseded by a confirmed user message")
unittest
{
	import std.string : replace;

	enum pending = `{"event":{"type":"item/started","item_type":"user_message","item_id":"synthetic-user","uuid":"enqueue-107","pending":true,"content":[{"type":"text","text":"Provisional request"}]}}`;
	enum consumed = `{"event":{"type":"user_message/consumed","uuid":"enqueue-107","consumed_as":"turn_start","native_uuid":"confirmed"}}`;
	enum canonical = `{"event":{"type":"item/started","item_type":"user_message","uuid":"confirmed","text":"Confirmed request"}}`;
	enum reply = `{"event":{"type":"turn/result","result":"Ready."}}`;
	foreach (echo; [pending, pending.replace(`"item_id":"synthetic-user",`, ""),
		pending.replace("synthetic-user", "another-item")])
	{
		assert(buildAbbreviatedHistoryFromStrings([echo, consumed, canonical, reply])
			== "[Session: 1 user messages, 0 tool uses]\n\nUSER: Confirmed request\n\nA: Ready.");
		assert(buildAbbreviatedHistoryFromStrings([echo, canonical, reply])
			== "[Session: 2 user messages, 0 tool uses]\n\nUSER: Provisional request\n\nUSER: Confirmed request\n\nA: Ready.");
	}
}


@("Abbreviated history preserves ambiguous queue echoes")
unittest
{
	import std.algorithm : canFind;
	enum pending = `{"event":{"type":"item/started","item_type":"user_message","item_id":"synthetic-user","uuid":"enqueue-1","pending":true,"content":[{"type":"text","text":"Provisional request"}]}}`;
	enum link = `{"event":{"type":"user_message/consumed","uuid":"enqueue-1","consumed_as":"turn_start","native_uuid":"confirmed"}}`;
	enum confirmed = `{"event":{"type":"item/started","item_type":"user_message","uuid":"confirmed","text":"Confirmed request"}}`;
	enum kept = "[Session: 2 user messages, 0 tool uses]\n\nUSER: Provisional request\n\nUSER: Confirmed request";
	assert(buildAbbreviatedHistoryFromStrings([pending, link, link, confirmed]) == kept);
	assert(buildAbbreviatedHistoryFromStrings([pending, confirmed, link, confirmed]).canFind("USER: Provisional request"));
	assert(buildAbbreviatedHistoryFromStrings([confirmed, pending, link]).canFind("USER: Provisional request"));
}

@("Text abbreviation keeps whole UTF-8 characters at both cuts")
unittest
{
	import std.array : replicate;
	import std.utf : validate;

	auto original = "🙂".replicate(40) ~ "🚀".replicate(40);
	auto abbreviated = abbreviateText(original, 256);

	validate(abbreviated);
	assert(abbreviated == "🙂".replicate(31) ~ " [...] " ~ "🚀".replicate(31));
}

@("Text abbreviation rejects malformed UTF-8 before truncating")
unittest
{
	import std.array : replicate;
	import std.exception : assertThrown;
	import std.utf : UTFException;

	assertThrown!UTFException(abbreviateText("\x80".replicate(300), 256));
}


@("Abbreviated history preserves UTF-8 across matched assistant text deltas")
unittest
{
	import std.array : replicate;
	import std.utf : validate;

	string delta(string content)
	{
		return `{"tid":1,"event":{"type":"item/delta","item_id":"reply","delta_type":"text_delta","content":"`
			~ content ~ `"}}`;
	}

	auto history = buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"event":{"type":"item/started","item_type":"text","item_id":"reply"}}`,
		delta("🙂".replicate(25)),
		delta("🙂".replicate(10) ~ "🚀".replicate(15)),
		delta("🚀".replicate(25)),
		`{"tid":1,"event":{"type":"item/completed","item_id":"reply"}}`,
	]);

	validate(history);
	assert(history == "[Session: 0 user messages, 0 tool uses]\n\nA: "
		~ "🙂".replicate(31) ~ " [...] " ~ "🚀".replicate(31));
}

@("Abbreviated live history prefers completion text over streamed text")
unittest
{
	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto history = buildAbbreviatedHistoryFromStrings([
		envelope(`{"type":"item/started","item_type":"user_message","item_id":"user","text":"prompt"}`),
		envelope(`{"type":"item/completed","item_id":"user","text":"user completion"}`),
		envelope(`{"type":"item/started","item_type":"text","item_id":"reply"}`),
		envelope(`{"type":"item/delta","item_id":"reply","delta_type":"text_delta","content":"assistant "}`),
		envelope(`{"type":"item/delta","item_id":"reply","delta_type":"text_delta","content":"draft"}`),
		envelope(`{"type":"item/completed","item_id":"reply","text":"assistant reply"}`),
		envelope(`{"type":"turn/result","result":"fallback reply"}`),
	]);

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: prompt\n\nA: assistant reply", history);
}

@("Abbreviated replay history shows the assistant completion without streamed text")
unittest
{
	string envelope(string event)
	{
		return `{"sid":1,"timestamp":0,"event":` ~ event ~ `}`;
	}

	auto history = buildAbbreviatedHistoryFromStrings([
		envelope(`{"type":"item/started","item_type":"user_message","item_id":"user","text":"prompt"}`),
		envelope(`{"type":"item/completed","item_id":"user","text":"user completion"}`),
		envelope(`{"type":"item/started","item_type":"text","item_id":"reply"}`),
		envelope(`{"type":"item/completed","item_id":"reply","text":"assistant reply"}`),
	], "/replay/context.jsonl");

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: prompt\n\nA: assistant reply", history);
}

@("Abbreviated history ignores thinking completions and keeps the turn result fallback")
unittest
{
	auto history = buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"event":{"type":"item/started","item_type":"thinking","item_id":"thought"}}`,
		`{"tid":1,"event":{"type":"item/completed","item_id":"thought","text":"private reasoning"}}`,
		`{"tid":1,"event":{"type":"turn/result","result":"assistant reply"}}`,
	]);

	assert(history == "[Session: 0 user messages, 0 tool uses]\n\nA: assistant reply", history);
}

@("Abbreviated history elides earlier replies from distinct assistant text items")
unittest
{
	auto history = buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"event":{"type":"item/started","item_type":"text","item_id":"first"}}`,
		`{"tid":1,"event":{"type":"item/delta","item_id":"first","delta_type":"text_delta","content":"earlier reply"}}`,
		`{"tid":1,"event":{"type":"item/started","item_type":"text","item_id":"last"}}`,
		`{"tid":1,"event":{"type":"item/completed","item_id":"last","text":"latest reply"}}`,
	]);

	assert(history == "[Session: 0 user messages, 0 tool uses]\n\n[...]\n\nA: latest reply", history);
}

@("Abbreviated history resolves reused IDs by the kind of each matching start")
unittest
{
	enum first = `{"tid":1,"event":{"type":"item/started","item_type":"user_message","text":"first prompt"}}`;
	enum second = `{"tid":1,"event":{"type":"item/started","item_type":"user_message","text":"second prompt"}}`;
	enum textStart = `{"tid":1,"event":{"type":"item/started","item_type":"text","item_id":"cc-block-0"}}`;
	enum thinkingStart = `{"tid":1,"event":{"type":"item/started","item_type":"thinking","item_id":"cc-block-0"}}`;
	enum reply = `{"tid":1,"event":{"type":"item/completed","item_id":"cc-block-0","text":"reply"}}`;
	enum thought = `{"tid":1,"event":{"type":"item/completed","item_id":"cc-block-0","item_type":"text","text":"private reasoning"}}`;
	enum header = "[Session: 2 user messages, 0 tool uses]\n\n";

	auto textFirst = buildAbbreviatedHistoryFromStrings([
		first, textStart, reply, second, thinkingStart, thought,
	]);
	assert(textFirst == header ~ "USER: first prompt\n\nA: reply\n\nUSER: second prompt", textFirst);

	auto thinkingFirst = buildAbbreviatedHistoryFromStrings([
		first, thinkingStart, thought, second, textStart, reply,
	]);
	assert(thinkingFirst == header ~ "USER: first prompt\n\nUSER: second prompt\n\nA: reply", thinkingFirst);
}

@("Abbreviated history shows complete-only replies that reuse an ID across turns")
unittest
{
	auto history = buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"event":{"type":"item/started","item_type":"user_message","text":"first prompt"}}`,
		`{"tid":1,"event":{"type":"item/started","item_type":"text","item_id":"cc-block-0"}}`,
		`{"tid":1,"event":{"type":"item/completed","item_id":"cc-block-0","text":"first reply"}}`,
		`{"tid":1,"event":{"type":"item/started","item_type":"user_message","text":"second prompt"}}`,
		`{"tid":1,"event":{"type":"item/started","item_type":"text","item_id":"cc-block-0"}}`,
		`{"tid":1,"event":{"type":"item/completed","item_id":"cc-block-0","text":"second reply"}}`,
	]);

	assert(history == "[Session: 2 user messages, 0 tool uses]\n\n"
		~ "USER: first prompt\n\nA: first reply\n\nUSER: second prompt\n\nA: second reply", history);
}

@("Abbreviated history elides a distinct earlier reply with the same ID in a tool turn")
unittest
{
	auto history = buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"event":{"type":"item/started","item_type":"user_message","text":"prompt"}}`,
		`{"tid":1,"event":{"type":"item/started","item_type":"text","item_id":"cc-block-0"}}`,
		`{"tid":1,"event":{"type":"item/completed","item_id":"cc-block-0","text":"earlier reply"}}`,
		`{"tid":1,"event":{"type":"item/started","item_type":"text","item_id":"cc-block-0"}}`,
		`{"tid":1,"event":{"type":"item/completed","item_id":"cc-block-0","text":"latest reply"}}`,
		// In the reverse scan these events precede any reply and cannot produce the marker.
		`{"tid":1,"event":{"type":"item/started","item_type":"tool_use","item_id":"tool"}}`,
		`{"tid":1,"event":{"type":"item/result","item_id":"tool","tool_result":{"ok":true}}}`,
	]);

	assert(history == "[Session: 1 user messages, 1 tool uses]\n\n"
		~ "USER: prompt\n\n[...]\n\nA: latest reply", history);
}

@("Abbreviated history joins streamed reply fragments in order after a textless completion")
unittest
{
	string[] events = [
		`{"tid":1,"event":{"type":"item/started","item_type":"text","item_id":"cc-block-0"}}`,
		`{"tid":1,"event":{"type":"item/delta","item_id":"cc-block-0","delta_type":"text_delta","content":"first fragment "}}`,
		`{"tid":1,"event":{"type":"item/delta","item_id":"cc-block-0","delta_type":"text_delta","content":"second fragment"}}`,
		`{"tid":1,"event":{"type":"item/completed","item_id":"cc-block-0"}}`,
	];
	enum expected = "[Session: 0 user messages, 0 tool uses]\n\nA: first fragment second fragment";

	auto history = buildAbbreviatedHistoryFromStrings(events);
	assert(history == expected, history);

	history = buildAbbreviatedHistoryFromStrings(events ~
		`{"tid":1,"event":{"type":"turn/result","result":"first fragment second fragment plus result text"}}`);
	assert(history == expected, history);
}

@("Abbreviated history ignores an untyped completion without a matching start")
unittest
{
	auto history = buildAbbreviatedHistoryFromStrings([
		`{"tid":1,"event":{"type":"item/completed","item_id":"orphan","text":"untyped completion"}}`,
		`{"tid":1,"event":{"type":"turn/result","result":"assistant reply"}}`,
	]);

	assert(history == "[Session: 0 user messages, 0 tool uses]\n\nA: assistant reply", history);
}

@("Empty text and orphan completions preserve the result fallback")
unittest
{
	enum result = `{"event":{"type":"turn/result","result":"assistant reply"}}`;
	foreach (prefix; [
		[`{"event":{"type":"item/completed","text":"untyped completion"}}`],
		[`{"event":{"type":"item/completed","item_id":"orphan","text":"untyped completion"}}`],
		[`{"event":{"type":"item/completed","item_type":"text","text":"orphan completion"}}`],
		[`{"event":{"type":"item/completed","item_type":"text","item_id":"orphan","text":"orphan completion"}}`],
		[
			`{"event":{"type":"item/started","item_type":"text","item_id":"empty"}}`,
			`{"event":{"type":"item/completed","item_id":"empty"}}`,
		],
	])
		assert(buildAbbreviatedHistoryFromStrings(prefix ~ result) == "[Session: 0 user messages, 0 tool uses]\n\nA: assistant reply");
}
