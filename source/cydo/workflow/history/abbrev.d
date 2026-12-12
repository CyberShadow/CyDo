module cydo.workflow.history.abbrev;

import std.logger : tracef;

import ae.utils.json : JSONFragment, JSONOptional, JSONPartial, jsonParse;

import cydo.domain.tasks.model : extractEventFromEnvelope, parseRawTaskEnvelope;
import cydo.workflow.history.user_message_origin : UserMessageOrigin, UserMessageOriginFields, UserMessageOriginHead, classifyUserMessageOrigin, mergeUserOriginSignals;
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

private string abbreviateFinalAssistant(string text, size_t limit)
{
	import std.utf : validate;

	validate(text);
	if (text.length <= limit)
		return text;
	if (limit < omission.length)
		return omission[1 .. $ - 1];
	// Allocate three quarters of the retained bytes to the tail.
	auto available = limit - omission.length;
	auto headBytes = available / 4;
	return truncateMiddle(text, headBytes, available - headBytes);
}

private struct ContextLimits
{
	size_t totalBudget = 5_000;
	size_t perMessageLimit = 512;
	int maxTurns = 4;
	size_t finalAssistantLimit = 4_000;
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
	import cydo.protocol : UserMessageConsumedEvent, UserMessageOriginEvent;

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
	private UserMessageOriginEvent[][string] originUpdates;

	void recordOriginUpdate(UserMessageOriginEvent update)
	{
		originUpdates.require(update.uuid) ~= update;
	}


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

	private string uniqueEcho(string target) const
	{
		string result;
		foreach (echo; incoming.get(target, null))
			if (echo in pendingRows)
			{
				if (result.length)
					return null;
				result = echo;
			}
		return result;
	}

	const(UserMessageConsumedEvent)* inPlaceSteering(string echo) const
	{
		auto consumption = echo in consumptions;
		auto pending = echo in pendingRows;
		if (consumption is null || consumption.count != 1 || pending is null || pending.count != 1)
			return null;
		auto target = consumption.event.native_uuid;
		if (consumption.event.consumed_as != "steering" || !target.length
			|| laterConfirmations(target, pending.index).length || aliases.get(echo, null).length || uniqueEcho(target) != echo)
			return null;
		return &consumption.event;
	}

	string linkedOrigin(string echo, string target, out bool conflict) const
	{
		string kind;
		if (auto consumption = echo in consumptions)
			kind = consumption.event.native_origin;

		conflict = kind == "human";
		foreach (ref update; originUpdates.get(echo, null))
		{
			conflict |= !target.length || update.native_uuid != target || update.native_origin == "human"
				|| (kind !is null && update.native_origin != kind);
			kind = update.native_origin;
		}
		return conflict ? null : kind;
	}

	string linkedTarget(string echo, string confirmation) const
	{
		if (auto consumption = echo in consumptions)
			if (consumption.event.native_uuid.length)
				return consumption.event.native_uuid;
		return confirmation;
	}


}

@JSONPartial private struct QueueEvent
{
	@JSONOptional string item_type, uuid, native_submission_uuid, browser_nonce, correlation_id,
		consumed_as, native_uuid, native_origin, parent_tool_use_id;
	@JSONOptional bool pending, is_replay, is_steering;
}

/// Queue cancellation and echo replacement.
private struct QueuePresentation
{
	private struct VisibleUser
	{
		size_t index;
		string uuid, nonce, parent;
		bool pending;
	}

	private VisibleUser[] users;
	private bool[size_t] removed;
	private size_t[size_t] replacements;

	bool hidden(size_t row) const { return (row in removed) !is null; }

	size_t replacement(size_t row) const
	{
		size_t target = replacements.get(row, size_t.max);
		while (hidden(target))
			target = replacements.get(target, size_t.max);
		return target;
	}

	void supersede(size_t row, size_t replacement)
	{
		removed[row] = true;
		replacements[row] = replacement;
	}

	void observe(string type, QueueEvent event, size_t index)
	{
		switch (type)
		{
			case "item/started":
				auto start = event;
				if (!start.pending || start.is_replay)
				{
					foreach (ref user; users)
						if (!hidden(user.index) && user.parent == start.parent_tool_use_id
							&& !isPendingEnqueue(user.uuid, user.pending)
							&& ((start.native_submission_uuid.length && user.uuid == start.native_submission_uuid)
								|| (user.pending && start.browser_nonce.length && user.nonce == start.browser_nonce)))
						{
							removed[user.index] = true;
							replacements[user.index] = index;
							if (!start.browser_nonce.length && !start.is_replay)
								start.browser_nonce = user.nonce;
							break;
						}
				}
				users ~= VisibleUser(index, start.uuid, start.browser_nonce,
					start.parent_tool_use_id, start.pending);
				return;
			case "user_message/consumed":
				auto consumed = event;
				if (consumed.consumed_as != "cancelled")
					return;
				foreach (ref user; users)
					if (!hidden(user.index) && ((consumed.uuid.length && user.uuid == consumed.uuid)
						|| (consumed.correlation_id.length && user.nonce == consumed.correlation_id)))
					{
						removed[user.index] = true;
						break;
					}
				return;
			default:
				return;
		}
	}
}

package(cydo) struct QueueHistory
{
	import cydo.protocol : UserMessageConsumedEvent, UserMessageOriginEvent;

	private QueueEchoLinks links;
	private QueuePresentation presentation;
	private UserMessageOriginHead[size_t] heads;
	private size_t[size_t] echoesByConfirmation;
	private size_t[][size_t] supersededEchoes;

	void observe(string type, string event, size_t index)
	{
		if (type == "user_message/origin")
		{
			links.recordOriginUpdate(jsonParse!UserMessageOriginEvent(event));
			return;
		}
		if (type != "item/started" && type != "user_message/consumed")
			return;

		auto row = jsonParse!QueueEvent(event);
		if (type == "item/started")
		{
			if (row.item_type != "user_message")
				return;
			auto head = jsonParse!UserMessageOriginHead(event);
			heads[index] = head;
			links.recordUser(head.uuid, row.native_submission_uuid, index, head.pending,
				isPendingEnqueue(head.uuid, head.pending), row.is_steering);
		}
		else if (type == "user_message/consumed")
			links.recordConsumed(UserMessageConsumedEvent(uuid: row.uuid, consumed_as: row.consumed_as,
				native_uuid: row.native_uuid, native_origin: row.native_origin));
		presentation.observe(type, row, index);
	}

	void reconcile()
	{
		foreach (index, ref head; heads)
			if (isPendingEnqueue(head.uuid, head.pending) && !presentation.hidden(index))
			{
				auto target = links.supersedingRow(head.uuid);
				if (target != size_t.max && !presentation.hidden(target))
				{
					presentation.supersede(index, target);
					echoesByConfirmation[target] = index;
				}
			}
		foreach (index, ref head; heads)
		{
			auto target = presentation.replacement(index);
			if (target != size_t.max && echoesByConfirmation.get(target, size_t.max) != index)
				supersededEchoes.require(target) ~= index;
		}
	}

	bool hidden(size_t row) const { return presentation.hidden(row); }

	UserMessageOriginHead originHead(size_t row, string systemKeyword, out bool conflict) const
	{
		import std.typecons : Nullable;

		UserMessageOriginHead head = heads[row];

		if (auto echoIndex = row in echoesByConfirmation)
		{
			auto echo = &heads[*echoIndex];
			auto echoOrigin = classifyUserMessageOrigin(*echo, systemKeyword);
			auto confirmedOrigin = classifyUserMessageOrigin(head, systemKeyword);
			auto target = links.linkedTarget(echo.uuid, head.uuid);
			auto kind = links.linkedOrigin(echo.uuid, target, conflict);
			if (echoOrigin.hasEvidence && confirmedOrigin.hasEvidence && echoOrigin.kind != confirmedOrigin.kind)
				conflict = true;
			if (!mergeUserOriginSignals(head, *echo))
				conflict = true;
			if (kind !is null)
			{
				auto mergedOrigin = classifyUserMessageOrigin(head, systemKeyword);
				if ((head.uuid.length && target != head.uuid)
					|| (mergedOrigin.hasEvidence && mergedOrigin.kind != UserMessageOrigin.Kind.agentInjected)
					|| (!head.native_origin.isNull && kind != head.native_origin.get))
					conflict = true;
			}
			applyKind(head, kind, conflict);
		}
		else if (isPendingEnqueue(head.uuid, head.pending))
		{
			if (auto consumed = links.inPlaceSteering(head.uuid))
			{
				auto kind = links.linkedOrigin(head.uuid, consumed.native_uuid, conflict);
				applyKind(head, kind, conflict);
			}
		}

		foreach (echoIndex; supersededEchoes.get(row, null))
		{
			auto echo = &heads[echoIndex];
			auto echoOrigin = classifyUserMessageOrigin(*echo, systemKeyword);
			auto origin = classifyUserMessageOrigin(head, systemKeyword);
			bool linkedConflict;
			auto kind = links.linkedOrigin(echo.uuid, links.linkedTarget(echo.uuid, head.uuid), linkedConflict);
			conflict |= linkedConflict;
			if (echoOrigin.hasEvidence && (echoOrigin.kind != origin.kind || echoOrigin.nativeKind != origin.nativeKind
				|| echoOrigin.systemKind != origin.systemKind || echoOrigin.label != origin.label || echoOrigin.body != origin.body))
				conflict = true;
			if (kind !is null && (origin.kind != UserMessageOrigin.Kind.agentInjected || kind != origin.nativeKind))
				conflict = true;
		}
		return head;
	}

	private static void applyKind(ref UserMessageOriginHead head, string kind, ref bool conflict)
	{
		import std.typecons : Nullable;

		if (kind is null)
			return;
		if (!head.native_origin.isNull && kind != head.native_origin.get)
			conflict = true;
		else
			head.native_origin = Nullable!string(kind);
	}
}

private enum AssistantTextKind { none, item, completion, delta, result }

@JSONPartial
private struct HistoryEventHead
{
	@JSONOptional size_t row;
	string type;
	@JSONOptional string item_type, item_id, name;
	@JSONOptional bool is_steering;
	@JSONOptional string[] uuids;
	mixin UserMessageOriginFields;
	@JSONOptional JSONFragment tool_result;
	mixin MessageTextFields;

	UserMessageOrigin origin;
	bool originConflict;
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
	removeWithdrawnReplies(history);
	resolveAssistantItems(history, sourcePath);
	queue.reconcile();
	foreach (ref event; history)
		if (event.isUserMessage && !queue.hidden(event.row))
		{
			auto head = queue.originHead(event.row, "SYSTEM", event.originConflict);
			event.origin = classifyUserMessageOrigin(head, "SYSTEM");
		}
	return history.filter!(head => !head.isUserMessage || !queue.hidden(head.row)).array;
}

// Associate the transcript UUID with the same parent-scoped assistant turn
// as the browser. The stop UUID identifies the API message and is only a fallback.
private void removeWithdrawnReplies(ref HistoryEventHead[] history)
{
	import std.algorithm : any;

	if (!history.any!(event => event.type == "turn/retracted"))
		return;

	struct Reply
	{
		string uuid;
		size_t[] rows;
		bool withdrawn;
	}
	Reply*[string] active;
	Reply*[string] byItem;
	Reply*[][string] byUuid;
	Reply*[] replies;

	foreach (i, ref event; history)
	{
		auto parent = event.parent_tool_use_id.isNull ? null : event.parent_tool_use_id.get;
		switch (event.type)
		{
			case "item/started":
				if (event.isUserMessage)
					break;
				auto reply = active.get(parent, null);
				if (reply is null)
				{
					reply = new Reply;
					active[parent] = reply;
					replies ~= reply;
				}
				reply.rows ~= i;
				byItem[event.item_id] = reply;
				break;
			case "item/delta":
			case "item/completed":
			case "item/abandoned":
				if (auto reply = event.item_id in byItem)
					(*reply).rows ~= i;
				break;
			case "turn/delta":
				if (event.uuid.length)
					if (auto reply = parent in active)
						if ((*reply).uuid != event.uuid)
						{
							(*reply).uuid = event.uuid;
							byUuid[event.uuid] ~= *reply;
						}
				break;
			case "turn/stop":
			case "turn/result":
				if (auto reply = parent in active)
				{
					if (event.type == "turn/stop" && !(*reply).uuid.length && event.uuid.length)
					{
						(*reply).uuid = event.uuid;
						byUuid[event.uuid] ~= *reply;
					}
					active.remove(parent);
				}
				break;
			case "turn/retracted":
				foreach (uuid; event.uuids)
					foreach (reply; byUuid.get(uuid, null))
						if (reply.uuid == uuid)
							reply.withdrawn = true;
				break;
			default:
				break;
		}
	}
	foreach (reply; replies)
		if (reply.withdrawn)
			foreach (row; reply.rows)
				history[row].type = null;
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
private string renderUserLine(ref HistoryEventHead event, string text, size_t limit)
{
	auto origin = event.origin;
	if (event.originConflict || origin.kind == UserMessageOrigin.Kind.human)
		return text.length ? "USER: " ~ abbreviateText(text, limit) : null;

	string label;
	final switch (origin.kind)
	{
		case UserMessageOrigin.Kind.human:
			assert(0);
		case UserMessageOrigin.Kind.synthetic:
			label = "synthetic";
			break;
		case UserMessageOrigin.Kind.agentInjected:
			label = origin.nativeKind.length ? origin.nativeKind : "agent injection";
			break;
		case UserMessageOrigin.Kind.cydoSystem:
			label = origin.label.length ? origin.label : "CyDo";
			break;
	}
	return "SYSTEM (" ~ label ~ ")";
}

private struct ScannedSuggestionTags
{
	string stripped;
	string[] extracted;
}

// Suggestion bodies stay on one line and contain only plain text, inline code,
// emphasis, strong or delete. Tags stay within the same Markdown construct in
// a paragraph, list item, heading or blockquote. Links, references, footnotes,
// tables, HTML, directives and malformed input are outside the contract.
// Equal backtick runs form same-line code spans. Fences of at least three
// backticks or tildes may open after whitespace, quote and list markers.
// Closers keep the quote depth, use no list markers, and have a matching run
// at least as long as the opening run, followed only by spaces or tabs.
private ScannedSuggestionTags scanSuggestionTags(string markdown)
{
	import std.algorithm : all, canFind;
	import std.array : appender;
	import std.ascii : isDigit;
	import std.regex : ctRegex, matchAll;
	import std.string : strip;

	enum opener = "<suggestion>";
	enum closer = "</suggestion>";
	if (!markdown.canFind(opener))
		return ScannedSuggestionTags(markdown);

	bool escaped(string line, size_t index)
	{
		auto start = index;
		while (start && line[start - 1] == '\\')
			start--;
		return (index - start) % 2 != 0;
	}

	auto stripped = appender!string();
	ScannedSuggestionTags result;
	size_t copied;
	char fence = 0;
	size_t fenceLength, fenceQuotes;
	foreach (lineMatch; markdown.matchAll(ctRegex!(r"[^\r\n]+")))
	{
		auto line = lineMatch.hit;
		auto lineOffset = markdown.length - line.length - lineMatch.post.length;
		size_t start, quotes;
		bool hasListMarker;
		while (start < line.length)
		{
			auto ch = line[start];
			if (ch == ' ' || ch == '\t')
				start++;
			else if (ch == '>')
			{
				quotes++;
				start++;
			}
			else
			{
				auto end = start;
				while (end < line.length && end - start < 9 && isDigit(line[end]))
					end++;
				bool unordered = ch == '-' || ch == '+' || ch == '*';
				bool ordered = end > start && end < line.length && (line[end] == '.' || line[end] == ')');
				if (!unordered && !ordered)
					break;
				if (end + 1 == line.length || (line[end + 1] != ' ' && line[end + 1] != '\t'))
					break;
				hasListMarker = true;
				start = end + 1;
			}
		}

		auto end = start;
		char marker = start < line.length ? line[start] : 0;
		if (marker == '`' || marker == '~')
			while (end < line.length && line[end] == marker)
				end++;
		auto runLength = end - start;
		auto suffix = line[end .. $];
		if (fence)
		{
			if (marker == fence && runLength >= fenceLength && quotes == fenceQuotes
				&& !hasListMarker && suffix.all!(ch => ch == ' ' || ch == '\t'))
				fence = 0;
			continue;
		}
		if (runLength >= 3 && (marker == '~' || !suffix.canFind('`')))
		{
			fence = marker;
			fenceLength = runLength;
			fenceQuotes = quotes;
			continue;
		}
		if (!line.canFind(opener))
			continue;

		struct Token
		{
			string value;
			size_t offset;
			bool isEscaped;
			size_t codeEnd;
		}
		Token[] tokens;
		foreach (token; line.matchAll(ctRegex!("\x60+|</?suggestion>")))
		{
			auto offset = line.length - token.hit.length - token.post.length;
			tokens ~= Token(token.hit, offset, escaped(line, offset));
		}

		// Record the next equal run so unmatched backticks do not cause repeated scans.
		size_t[size_t] nextRun;
		foreach_reverse (i, ref token; tokens)
		{
			if (token.value[0] != '`')
				continue;
			token.codeEnd = nextRun.get(token.value.length - token.isEscaped, i);
			nextRun[token.value.length] = i;
		}

		size_t opening = size_t.max;
		for (size_t i; i < tokens.length; i++)
		{
			const token = tokens[i];
			if (token.value[0] == '`')
				i = token.codeEnd;
			else if (!token.isEscaped)
			{
				if (token.value == opener)
					opening = token.offset;
				else if (opening != size_t.max)
				{
					auto body = line[opening + opener.length .. token.offset];
					if (body.strip.length)
					{
						stripped.put(markdown[copied .. lineOffset + opening]);
						stripped.put(body);
						copied = lineOffset + token.offset + closer.length;
						result.extracted ~= body;
					}
					opening = size_t.max;
				}
			}
		}
	}

	stripped.put(markdown[copied .. $]);
	result.stripped = stripped.data;
	return result;
}

package(cydo) struct SuggestionContext
{
	string conversation, lastMessage;
	string[] inlineSuggestions;
}

/// A separate final message has its own cap and is excluded from the conversation budget.
package(cydo) SuggestionContext buildSuggestionContext(string[] envelopes, string sourcePath = null)
{
	return buildSuggestionContext(envelopes, productionContext, sourcePath);
}

version (unittest)
private string buildAbbreviatedHistoryFromStrings(string[] envelopes, string sourcePath = null)
{
	return buildSuggestionContext!false(envelopes, ContextLimits(2_500, 256, 4, 256), sourcePath).conversation;
}

private SuggestionContext buildSuggestionContext(bool separateFinalReply = true)(string[] envelopes, ContextLimits limits,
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

	SuggestionContext result;
	Entry[] entries;
	size_t totalLen;
	bool budgetExhausted;
	bool awaitingFinalAssistant = true;
	bool append(string entry, bool userBoundary = false)
	{
		if (budgetExhausted || entry.length > limits.totalBudget - totalLen)
		{
			budgetExhausted = true;
			return separateFinalReply && awaitingFinalAssistant;
		}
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
		static if (separateFinalReply)
		{
			if (awaitingFinalAssistant)
			{
				awaitingFinalAssistant = false;
				auto tags = scanSuggestionTags(text);
				result.inlineSuggestions = tags.extracted;
				result.lastMessage = abbreviateFinalAssistant(tags.stripped, limits.finalAssistantLimit);
				return !budgetExhausted;
			}
		}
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
				return append(renderUserLine(event, text, limits.perMessageLimit), true);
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
	result.conversation = header ~ entries.map!(entry => entry.text)
		.filter!(text => text !is null).join("\n\n");
	return result;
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
	auto history = buildSuggestionContext([
		prompt, envelope(promptContext), reply, envelope(toolContext),
	]).conversation;
	assert(history == buildSuggestionContext([prompt, reply]).conversation, history);
}

unittest
{
	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto history = buildSuggestionContext([
		envelope(`{"type":"item/started","item_type":"user_message","text":"hello from user"}`),
	]).conversation;

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello from user");
}

unittest
{
	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto context = buildSuggestionContext([
		envelope(`{"type":"turn/result","result":"assistant reply"}`),
	]);

	assert(context.conversation == "[Session: 0 user messages, 0 tool uses]\n\n");
	assert(context.lastMessage == "assistant reply");
}

unittest
{
	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto history = buildSuggestionContext([
		envelope(`{"type":"item/started","item_type":"user_message","text":"Run the command"}`),
		envelope(`{"type":"item/started","item_type":"tool_use","text":"shell"}`),
		envelope(`{"type":"item/result","tool_result":{"ok":true}}`),
		envelope(`{"type":"turn/result","result":"Command finished."}`),
	]).conversation;

	assert(history == "[Session: 1 user messages, 1 tool uses]\n\nUSER: Run the command\n\n[...]");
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

string extractTranslatedAssistantText(string event)
{
	@JSONPartial static struct ItemStartedProbe { string type; string item_type; string text; }
	auto probe = translatedEventAs!ItemStartedProbe(event);
	return probe.type == "item/started" && probe.item_type == "text" ? probe.text : "";
}

@("Translated assistant text comes from the top-level text item")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	assertThrown!AssertError(extractTranslatedAssistantText(
		`{"type":"item/started","item_type":"text","text":"assistant reply"`));
	assert(extractTranslatedAssistantText(
		`{"item_id":"text-1","item_type":"text","text":"assistant reply","type":"item\/started"}`)
		== "assistant reply");
	assert(extractTranslatedAssistantText(
		`{"item_id":"tool-1","item_type":"tool_use","text":"observable if misclassified","input":{"type":"item/started","item_type":"text","text":"decoy"},"type":"item/started"}`)
		== "");
	assert(extractTranslatedAssistantText(
		`{"item_type":"text","text":"observable if misclassified","input":{"type":"item/started"},"type":"item/completed"}`)
		== "");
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
	auto history = buildSuggestionContext([
		`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"user_message","text":"Run the command"}}`,
		`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"tool_use","text":"shell","input":{"query":"user_message"}}}`,
	]).conversation;

	assert(history == "[Session: 1 user messages, 1 tool uses]\n\nUSER: Run the command");
}

unittest
{
	auto history = buildSuggestionContext([
		`{"tid":1,"ts":0,"event":{"item_type":"user_message","text":"hello from user","type":"item\/started"}}`,
	]).conversation;

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello from user");
}

unittest
{
	string historyWithResult(string result)
	{
		return buildSuggestionContext([
			`{"tid":1,"ts":0,"event":` ~ result ~ `}`,
			`{"tid":1,"ts":0,"event":{"type":"turn/result","result":"Command finished."}}`,
		]).conversation;
	}

	enum header = "[Session: 0 user messages, 0 tool uses]\n\n";
	assert(historyWithResult(`{"tool_result":{"ok":true},"type":"item\/result"}`)
		== header ~ "[...]");
	assert(historyWithResult(`{"type":"item/result"}`)
		== header);
	assert(historyWithResult(`{"type":"item/result","metadata":{"tool_result":{"ok":true}}}`)
		== header);
}

@("Abbreviated history counts and collapses only outer tool starts")
unittest
{
	enum tool = `{"tid":1,"event":{"item_type":"tool_use","type":"item\/started"}}`;
	enum decoy = `{"tid":1,"event":{"item_type":"text","input":{"item_type":"tool_use"},"type":"item/started"}}`;
	enum reply = `{"tid":1,"event":{"result":"reply","type":"turn/result"}}`;
	enum oneTool = "[Session: 0 user messages, 1 tool uses]\n\n";
	enum noTools = "[Session: 0 user messages, 0 tool uses]\n\n";

	assert(buildSuggestionContext([tool]).conversation == oneTool);
	assert(buildSuggestionContext([decoy]).conversation == noTools);
	assert(buildSuggestionContext([tool, reply]).conversation == oneTool ~ "[...]");
	assert(buildSuggestionContext([decoy, reply]).conversation == noTools);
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
	assert(buildSuggestionContext([
		`{"tid":1,"ts":0,"event":{"result":"turn reply","type":"turn\/result"}}`,
	]).lastMessage == "turn reply");
	assert(buildSuggestionContext([
		`{"tid":1,"ts":0,"event":{"item_type":"text","text":"completed reply","type":"item\/completed"}}`,
	]).lastMessage == "completed reply");
	assert(buildSuggestionContext([
		`{"tid":1,"ts":0,"event":{"content":"streamed reply","delta_type":"text_delta","type":"item\/delta"}}`,
	]).lastMessage == "streamed reply");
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
		assert(buildSuggestionContext([envelope]).conversation == header);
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
	auto history = buildSuggestionContext([toJson(unconfirmed), toJson(canonical)]).conversation;

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: confirmed");
}

@("Abbreviated live history rejects envelopes without a history event")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	assertThrown!AssertError(buildSuggestionContext([`{"tid":1,"ts":0}`]));
}

@("Abbreviated live history rejects a malformed translated event")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	assertThrown!AssertError(buildSuggestionContext([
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
		auto message = collectExceptionMsg(buildSuggestionContext([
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
	auto history = buildSuggestionContext([
		`{"sid":1,"timestamp":0}`,
		"",
		`{"sid":1,"timestamp":0,"event":{"type":"item/started","item_type":"user_message","text":"hello"}}`,
		" \t",
		`{"sid":1,"timestamp":0,"metadata":{"event":{"type":"turn/result","result":"hidden"}}}`,
	], "/replay/context.jsonl").conversation;

	assert(history == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello");
}

@("Abbreviated history parses one translated event per live envelope")
unittest
{
	import cydo.protocol : translatedEventParses;
	import cydo.domain.tasks.model : taskEnvelopeParses;
	auto envelopesBefore = taskEnvelopeParses;
	auto before = translatedEventParses;
	auto text = buildSuggestionContext([
		`{"tid":7,"event":{"type":"item/started","item_type":"user_message","text":"hello"}}`,
		`{"tid":7,"event":{"type":"turn/result","result":"reply"}}`,
	]).conversation;
	assert(translatedEventParses == before + 2);
	assert(taskEnvelopeParses == envelopesBefore + 2);
	assert(text == "[Session: 1 user messages, 0 tool uses]\n\nUSER: hello");
}

@("Production context retains four turns and separates the final reply")
unittest
{
	import std.array : replicate;
	import ae.utils.json : toJson;

	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	string user(string text)
	{
		return envelope(`{"type":"item/started","item_type":"user_message","text":` ~ toJson(text) ~ "}");
	}

	auto envelopes = [
		user("Oldest question"),
		envelope(`{"type":"turn/result","result":"Oldest reply"}`),
		user("Check\n the logs"),
		envelope(`{"type":"item/started","item_type":"tool_use","text":"read logs"}`),
		envelope(`{"type":"item/result","tool_result":{"ok":true}}`),
		envelope(`{"type":"turn/result","result":"Logs checked."}`),
		user("Summarize"),
		envelope(`{"type":"item/started","item_type":"text","item_id":"summary"}`),
		envelope(`{"type":"item/completed","item_id":"summary","text":"Summary from completed."}`),
		envelope(`{"type":"turn/result","result":"Summary from result."}`),
		user("Confirm"),
		envelope(`{"type":"item/delta","delta_type":"text_delta","content":"Confirmed from delta."}`),
		envelope(`{"type":"item/completed","item_type":"text","text":"Confirmed from completed."}`),
		envelope(`{"type":"turn/result","result":"Confirmed from result."}`),
		user("Long question " ~ "x".replicate(270) ~ " end"),
		envelope(`{"type":"turn/result","result":` ~ toJson("Long reply " ~ "y".replicate(270) ~ " end") ~ "}"),
	];

	auto expected = "[Session: 5 user messages, 1 tool uses]" ~ "\n\n"
		~ "USER: Check the logs" ~ "\n\n"
		~ "[...]" ~ "\n\n"
		~ "A: Logs checked." ~ "\n\n"
		~ "USER: Summarize" ~ "\n\n"
		~ "A: Summary from completed." ~ "\n\n"
		~ "USER: Confirm" ~ "\n\n"
		~ "A: Confirmed from delta." ~ "\n\n"
		~ "USER: Long question " ~ "x".replicate(270) ~ " end";
	auto actual = buildSuggestionContext(envelopes, productionContext);
	assert(actual.conversation == expected, actual.conversation);
	assert(actual.lastMessage == "Long reply " ~ "y".replicate(270) ~ " end", actual.lastMessage);
}

@("Assistant history anchor preserves raw text and event precedence")
unittest
{
	import std.array : replicate;
	import ae.utils.json : toJson;

	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto previous = envelope(`{"type":"item/delta","delta_type":"text_delta","content":"Previous turn"}`);
	auto user = envelope(`{"type":"item/started","item_type":"user_message","text":"Latest question"}`);
	auto rawDelta = "  Latest\n reply " ~ "x".replicate(270) ~ "  ";
	auto delta = envelope(`{"type":"item/delta","delta_type":"text_delta","content":` ~ toJson(rawDelta) ~ "}");
	auto started = envelope(`{"type":"item/started","item_type":"text","item_id":"reply"}`);
	auto completed = envelope(`{"type":"item/completed","item_id":"reply","text":"Completed reply"}`);
	auto result = envelope(`{"type":"turn/result","result":"Result reply"}`);
	auto thinking = envelope(`{"type":"item/delta","delta_type":"thinking_delta","text":"Internal note"}`);

	assert(buildSuggestionContext([previous, user, result, thinking]).lastMessage == "Result reply");
	assert(buildSuggestionContext([previous, user, started, completed, result, thinking]).lastMessage == "Completed reply");
	assert(buildSuggestionContext([previous, user, delta, result, thinking]).lastMessage == rawDelta);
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

	enum expected = "[Session: 1 user messages, 0 tool uses]\n\nUSER: Latest question\n\n[...]";
	assert(buildSuggestionContext(live).lastMessage == "Latest reply");
	assert(buildSuggestionContext(live).conversation == expected);

	enum sourcePath = "history.jsonl";
	foreach (history; [replayVisible, replay])
	{
		assert(buildSuggestionContext(history, sourcePath).lastMessage == "Latest reply");
		assert(buildSuggestionContext(history, sourcePath).conversation == expected);
	}
}

@("Only the latest assistant reply uses the final assistant limit")
unittest
{
	import std.array : replicate;
	import ae.utils.json : toJson;

	string envelope(string event)
	{
		return `{"tid":1,"ts":0,"event":` ~ event ~ `}`;
	}

	auto earlier = toJson("e".replicate(600));
	auto latest = toJson("l".replicate(600));
	auto options = productionContext;

	auto expected = "[Session: 2 user messages, 0 tool uses]\n\n"
		~ "USER: First question\n\nA: " ~ "e".replicate(253) ~ " [...] " ~ "e".replicate(253)
		~ "\n\nUSER: Second question";

	foreach (replace; [false, true])
	{
		auto envelopes = [
			envelope(`{"type":"item/started","item_type":"user_message","text":"First question"}`),
		];
		if (replace)
			envelopes ~= [
				envelope(`{"type":"item/started","item_type":"text","item_id":"reply"}`),
				envelope(`{"type":"item/completed","item_id":"reply","text":` ~ earlier ~ "}"),
			];
		envelopes ~= envelope(`{"type":"turn/result","result":` ~ (replace ? `"fallback"` : earlier) ~ "}");
		envelopes ~= envelope(`{"type":"item/started","item_type":"user_message","text":"Second question"}`);
		if (replace)
			envelopes ~= [
				envelope(`{"type":"item/started","item_type":"text","item_id":"reply"}`),
				envelope(`{"type":"item/completed","item_id":"reply","text":` ~ latest ~ "}"),
			];
		envelopes ~= envelope(`{"type":"turn/result","result":` ~ (replace ? `"fallback"` : latest) ~ "}");

		auto actual = buildSuggestionContext(envelopes, options);
		assert(actual.conversation == expected, actual.conversation);
		assert(actual.lastMessage == "l".replicate(600), actual.lastMessage);
	}
}

@("Image-only user messages separate assistant turns in production and replay")
unittest
{
	string[] lines = [
		`{"event":{"type":"item/delta","delta_type":"text_delta","text":"Earlier"}}`,
		`{"event":{"type":"item/started","item_type":"user_message","content":[{"type":"image"}]}}`,
		`{"event":{"type":"turn/result","result":"Later"}}`,
	];
	enum expected = "[Session: 1 user messages, 0 tool uses]\n\nA: Earlier";
	assert(buildSuggestionContext(lines).conversation == expected);
	assert(buildSuggestionContext(lines, "context.jsonl").conversation == expected);
	assert(buildSuggestionContext(lines, "context.jsonl").lastMessage == "Later");

}

@("Abbreviated history preserves UTF-8 at both truncation boundaries")
unittest
{
	import std.utf : validate;

	auto history = buildSuggestionContext([
		`{"tid":1,"event":{"type":"item/started","item_type":"user_message","text":"aéabcdefghéz"}}`,
	], ContextLimits(perMessageLimit: 10)).conversation;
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
		`{"tid":1,"event":{"type":"item/started","item_type":"user_message","text":"Next"}}`,
		`{"tid":1,"event":{"type":"turn/result","result":"Latest"}}`,
	];
	enum header = "[Session: 2 user messages, 0 tool uses]\n\n";
	assert(buildSuggestionContext(history, ContextLimits(totalBudget: 16)).conversation == header ~ "USER: Next");

	history[1] = `{"tid":1,"event":{"type":"item/delta","delta_type":"text_delta","text":"Yes"}}`;
	assert(buildSuggestionContext(history, ContextLimits(totalBudget: 24)).conversation
		== header ~ "USER: Hi\n\nA: Yes\n\nUSER: Next");
}

@("Final assistant preserves formatting and retains choices near the middle at a 4k cap")
unittest
{
	import std.algorithm : canFind, endsWith, startsWith;
	import std.array : replicate;
	import ae.utils.json : toJson;

	string render(string reply)
	{
		auto context = buildSuggestionContext([
			`{"event":{"type":"turn/result","result":` ~ toJson(reply) ~ "}}",
		], productionContext);
		assert(!context.conversation.canFind("Head ") && !context.conversation.canFind(" Tail"));
		return context.lastMessage;
	}

	enum choices = "\n(a) Retry\n(b) Wait\n(c) Tell the implementer to proceed\n";
	assert(render("Three options:" ~ choices) == "Three options:" ~ choices);

	auto text = "Head " ~ "é".replicate(1049) ~ choices ~ "x".replicate(2100) ~ " Tail";
	auto clipped = render(text);
	assert(clipped.length <= 4000, clipped);
	assert(clipped.startsWith("Head ") && clipped.endsWith(" Tail"), clipped);
	assert(clipped.canFind(omission) && clipped.canFind(choices), clipped);
	import std.utf : validate;
	validate(clipped);
}

@("Production labels system origins without including their bodies")
unittest
{
	import std.algorithm : canFind;
	import ae.utils.json : toJson;
	import cydo.foundation.system.framing : wrapSystemMessage;

	string user(string text, string flags = "")
	{
		return `{"event":{"type":"item/started","item_type":"user_message","text":` ~ toJson(text)
			~ flags ~ "}}";
	}

	auto history = [
		user("Review the build"),
		user(wrapSystemMessage("SYSTEM", "Mode switch: oversee -> back", "hidden mode body")),
		user("<task-notification>hidden native body</task-notification>", `,"native_origin":"task-notification"`),
		user(wrapSystemMessage("SYSTEM", "Question from task 42 (qid=7)", "Should I retry?")),
		user("result wrapper", `,"meta":{"label":"Sub-task results","bodyVar":"results","vars":{"results":"Build passed."}}`),
	];
	auto context = buildSuggestionContext(history, ContextLimits(maxTurns: 5)).conversation;
	assert(context.canFind("USER: Review the build"), context);
	assert(!context.canFind("USER: [") && !context.canFind("USER: <")
		&& !context.canFind("USER: result wrapper"), context);
	assert(!context.canFind("hidden mode body") && !context.canFind("hidden native body"), context);
	foreach (label; ["Mode switch: back", "task-notification", "Question from task", "Sub-task results"])
		assert(context.canFind("SYSTEM (" ~ label ~ ")"), context);
	foreach (body; ["Should I retry?", "Build passed."])
		assert(!context.canFind(body), context);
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
		assert(buildSuggestionContext([echo, consumed, canonical, reply]).conversation
			== "[Session: 1 user messages, 0 tool uses]\n\nUSER: Confirmed request");
		assert(buildSuggestionContext([echo, canonical, reply]).conversation
			== "[Session: 2 user messages, 0 tool uses]\n\nUSER: Provisional request\n\nUSER: Confirmed request");
	}
}

@("A consumption without an echo does not block a valid confirmation")
unittest
{
	enum pending = `{"event":{"type":"item/started","item_type":"user_message","uuid":"enqueue-1","pending":true,"content":[{"type":"text","text":"Provisional request"}]}}`;
	enum stray = `{"event":{"type":"user_message/consumed","uuid":"enqueue-2","consumed_as":"turn_start","native_uuid":"confirmed"}}`;
	enum valid = `{"event":{"type":"user_message/consumed","uuid":"enqueue-1","consumed_as":"turn_start","native_uuid":"confirmed"}}`;
	enum confirmed = `{"event":{"type":"item/started","item_type":"user_message","uuid":"confirmed","text":"Confirmed request"}}`;
	assert(buildSuggestionContext([pending, stray, valid, confirmed]).conversation ==
		"[Session: 1 user messages, 0 tool uses]\n\nUSER: Confirmed request");
}

@("Live suggestion history labels in-place steering from the linked native origin")
unittest
{
	enum pending = `{"event":{"type":"item/started","item_type":"user_message","uuid":"enqueue-1","pending":true,"content":[{"type":"text","text":"Queued notification"}]}}`;
	enum consumed = `{"event":{"type":"user_message/consumed","uuid":"enqueue-1","consumed_as":"steering","native_uuid":"command"}}`;
	enum typed = `{"event":{"type":"user_message/consumed","uuid":"enqueue-1","consumed_as":"steering","native_uuid":"command","native_origin":"task-notification"}}`;
	enum update = `{"event":{"type":"user_message/origin","uuid":"enqueue-1","native_uuid":"command","native_origin":"task-notification"}}`;
	enum mismatched = `{"event":{"type":"user_message/origin","uuid":"enqueue-1","native_uuid":"other-command","native_origin":"task-notification"}}`;
	enum conflicting = `{"event":{"type":"user_message/origin","uuid":"enqueue-1","native_uuid":"command","native_origin":"peer"}}`;
	enum reply = `{"event":{"type":"turn/result","result":"Ready."}}`;
	enum header = "[Session: 1 user messages, 0 tool uses]\n\n";

	foreach (history; [[pending, typed, reply], [pending, consumed, reply, update]])
	{
		auto context = buildSuggestionContext(history, productionContext);
		assert(context.conversation == header ~ "SYSTEM (task-notification)", context.conversation);
		assert(context.lastMessage == "Ready.", context.lastMessage);
	}

	foreach (invalidUpdate; [mismatched, conflicting])
	{
		auto context = buildSuggestionContext([pending, typed, reply, invalidUpdate],
			productionContext);
		assert(context.conversation == header ~ "USER: Queued notification", context.conversation);
		assert(context.lastMessage == "Ready.", context.lastMessage);
	}
}

@("Live suggestion history keeps a unique confirmation and inherits queued CyDo metadata")
unittest
{
	enum consumed = `{"event":{"type":"user_message/consumed","uuid":"enqueue-1","consumed_as":"turn_start","native_uuid":"confirmed"}}`;
	enum confirmed = `{"event":{"type":"item/started","item_type":"user_message","uuid":"confirmed","text":"Confirmed request"}}`;
	enum header = "[Session: 1 user messages, 0 tool uses]\n\n";

	foreach (label; ["Mode switch: back", "Question from task"])
	{
		auto pending = `{"event":{"type":"item/started","item_type":"user_message","uuid":"enqueue-1","pending":true,"content":[{"type":"text","text":"Provisional request"}],"meta":{"label":"`
			~ label ~ `"}}}`;
		auto history = [pending, consumed, confirmed];
		auto labeled = buildSuggestionContext(history, productionContext);
		assert(labeled.conversation == header ~ "SYSTEM (" ~ label ~ ")", labeled.conversation);
	}
}

@("Only confirmations after the echo count toward supersession")
unittest
{
	enum prior = `{"event":{"type":"item/started","item_type":"user_message","uuid":"confirmed","text":"Earlier request"}}`;
	enum pending = `{"event":{"type":"item/started","item_type":"user_message","uuid":"enqueue-1","pending":true,"content":[{"type":"text","text":"Provisional request"}]}}`;
	enum link = `{"event":{"type":"user_message/consumed","uuid":"enqueue-1","consumed_as":"turn_start","native_uuid":"confirmed"}}`;
	enum confirmed = `{"event":{"type":"item/started","item_type":"user_message","uuid":"confirmed","text":"Confirmed request"}}`;
	assert(buildSuggestionContext([prior, pending, link, confirmed]).conversation ==
		"[Session: 2 user messages, 0 tool uses]\n\nUSER: Earlier request\n\nUSER: Confirmed request");
}

@("Abbreviated history preserves ambiguous queue echoes")
unittest
{
	import std.algorithm : canFind;
	enum pending = `{"event":{"type":"item/started","item_type":"user_message","item_id":"synthetic-user","uuid":"enqueue-1","pending":true,"content":[{"type":"text","text":"Provisional request"}]}}`;
	enum link = `{"event":{"type":"user_message/consumed","uuid":"enqueue-1","consumed_as":"turn_start","native_uuid":"confirmed"}}`;
	enum confirmed = `{"event":{"type":"item/started","item_type":"user_message","uuid":"confirmed","text":"Confirmed request"}}`;
	enum kept = "[Session: 2 user messages, 0 tool uses]\n\nUSER: Provisional request\n\nUSER: Confirmed request";
	assert(buildSuggestionContext([pending, link, link, confirmed]).conversation == kept);
	assert(buildSuggestionContext([pending, confirmed, link, confirmed]).conversation.canFind("USER: Provisional request"));
	assert(buildSuggestionContext([confirmed, pending, link]).conversation.canFind("USER: Provisional request"));
}

@("Suggestion context omits abandoned text and joins stored spans of visible items")
unittest
{
	auto history = [
		`{"event":{"type":"item/started","item_type":"text","item_id":"visible","text":"One"}}`,
		`{"event":{"type":"item/delta","item_id":"visible","delta_type":"text_delta","content":" two"}}`,
		`{"event":{"type":"item/delta","item_id":"visible","delta_type":"text_delta","content":" three."}}`,
		`{"event":{"type":"item/completed","item_id":"visible"}}`,
		`{"event":{"type":"item/started","item_type":"text","item_id":"abandoned"}}`,
		`{"event":{"type":"item/delta","item_id":"abandoned","delta_type":"text_delta","content":"Discard this"}}`,
		`{"event":{"type":"item/completed","item_id":"abandoned"}}`,
		`{"event":{"type":"item/abandoned","item_id":"abandoned"}}`,
		`{"event":{"type":"turn/result","result":"Discard this"}}`,
	];
	foreach (sourcePath; [null, "context.jsonl"])
	{
		auto context = buildSuggestionContext(history, sourcePath);
		assert(context.lastMessage == "One two three.", context.lastMessage);
		context = buildSuggestionContext(history[4 .. $], sourcePath);
		assert(context.lastMessage is null, context.lastMessage);
	}
}

@("A completed text block cannot replace a later block that reused its item ID")
unittest
{
	auto history = [
		`{"event":{"type":"item/started","item_type":"text","item_id":"reused"}}`,
		`{"event":{"type":"item/delta","item_id":"reused","delta_type":"text_delta","content":"Earlier"}}`,
		`{"event":{"type":"item/completed","item_id":"reused"}}`,
		`{"event":{"type":"turn/result","result":"Earlier"}}`,
		`{"event":{"type":"item/started","item_type":"text","item_id":"reused"}}`,
		`{"event":{"type":"item/delta","item_id":"reused","delta_type":"text_delta","content":"Later"}}`,
		`{"event":{"type":"item/completed","item_id":"reused"}}`,
		`{"event":{"type":"turn/result","result":"Later"}}`,
	];
	assert(buildSuggestionContext(history).lastMessage == "Later");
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

@("A non-text delta with a nested text_delta cannot populate the final reply")
unittest
{
	auto context = buildSuggestionContext([
		`{"tid":1,"event":{"type":"item/started","item_type":"text","item_id":"reply"}}`,
		`{"tid":1,"event":{"item_id":"reply","text":"observable if misclassified","delta_type":"thinking_delta",`
			~ `"input":{"delta_type":"text_delta"},"type":"item/delta"}}`,
	]);
	assert(context.lastMessage is null);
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
		assert(buildSuggestionContext(prefix ~ result).lastMessage == "assistant reply");
}

@("Suggestion tag scanner matches the shared strip and extract fixture")
unittest
{
	import std.file : readText;
	import cydo.foundation.testing : repositoryTestPath;

	struct FixtureCase
	{
		string input, stripped;
		string[] extracted;
	}

	auto fixture = readText(repositoryTestPath("tests/fixtures/suggestion-tags.json"));
	foreach (ref testCase; jsonParse!(FixtureCase[])(fixture))
	{
		auto actual = scanSuggestionTags(testCase.input);
		assert(actual.stripped == testCase.stripped, "Strip mismatch for: " ~ testCase.input);
		assert(actual.extracted == testCase.extracted, "Extraction mismatch for: " ~ testCase.input);
	}
}

@("Suggestion context keeps stripped bodies and extracts suggestions omitted by the final reply cap")
unittest
{
	import std.algorithm : canFind, startsWith;
	import std.array : replicate;
	import ae.utils.json : toJson;

	auto padding = "x".replicate(productionContext.finalAssistantLimit);
	auto reply = "Try <suggestion>review **now**</suggestion>.\n" ~ padding
		~ "\nOr <suggestion>wait for feedback</suggestion>.\n" ~ padding;
	auto context = buildSuggestionContext([
		`{"event":{"type":"turn/result","result":` ~ toJson(reply) ~ "}}",
	]);

	assert(context.lastMessage.startsWith("Try review **now**.\n"), context.lastMessage);
	assert(context.lastMessage.length <= productionContext.finalAssistantLimit);
	assert(!context.lastMessage.canFind("wait for feedback"));
	assert(context.inlineSuggestions == ["review **now**", "wait for feedback"]);
}

@("Suggestion context omits the latest withdrawn Claude reply")
unittest
{
	import std.algorithm : canFind;

	auto history = [
		`{"event":{"type":"item/started","item_type":"user_message","text":"Check the relay"}}`,
		`{"event":{"type":"item/started","item_type":"text","item_id":"a","text":"Relay ready"}}`,
		`{"event":{"type":"turn/delta","uuid":"kept"}}`,
		`{"event":{"type":"turn/stop","uuid":"api-a"}}`,
		`{"event":{"type":"item/started","item_type":"text","item_id":"b","text":"Withdrawn reply","parent_tool_use_id":"tool"}}`,
		`{"event":{"type":"turn/delta","uuid":"earlier-row","parent_tool_use_id":"tool"}}`,
		`{"event":{"type":"item/delta","item_id":"b","delta_type":"text_delta","content":" continued"}}`,
		`{"event":{"type":"turn/delta","uuid":"kept"}}`,
		`{"event":{"type":"turn/delta","uuid":"withdrawn","parent_tool_use_id":"tool"}}`,
		`{"event":{"type":"turn/stop","uuid":"api-b","parent_tool_use_id":"tool"}}`,
	];
	assert(buildSuggestionContext(history).lastMessage == "Withdrawn reply continued");
	auto context = buildSuggestionContext(history ~
		`{"event":{"type":"turn/retracted","uuids":["withdrawn","unknown"]}}`);
	assert(context.lastMessage == "Relay ready");
	assert(!context.conversation.canFind("Withdrawn reply") && !context.conversation.canFind("continued"));
}
