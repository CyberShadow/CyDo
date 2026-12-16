module cydo.agent.drivers.claude_context;

import std.exception : enforce;
import std.algorithm : canFind;
import std.string : startsWith;
import std.sumtype : SumType, match;

import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.time.types : AbsTime;

import cydo.foundation.owned_string_set : OwnedStringSet, ownedString;
import cydo.agent.drivers.claude : ClaudeCodeAgent, ClaudeHistoryProjection, historyContextOwner;
import cydo.protocol : AgentContextEvent, ContextOwner, ContextOwnerKind, ContextRecordKind,
	TranslatedEvent, makeUnrecognizedEvent, parseIso8601Timestamp, translatedEventAs;

package(cydo) enum contextDiagnosticPrefix = "Claude context parse error: ";

private alias HistoryRow = ClaudeCodeAgent.HistoryRow;
private alias HistoryRowKind = ClaudeCodeAgent.HistoryRowKind;

@JSONPartial private struct Attachment
{
	@JSONOptional JSONFragment type;
	@JSONOptional JSONFragment source_uuid;
}

@JSONPartial private struct RenderedBlock
{
	JSONFragment content;
}

private struct RenderedTextBlock
{
	JSONFragment type;
	JSONFragment text;
}

private struct ContextFields
{
	string type, uuid, parent, subtype;
	AbsTime ts;
	bool sidechain, compactSummary;
	string toolId, content, category;
	string[] modelText;
}

private struct OwnerEntry
{
	ContextOwner owner;
	string setupAnchor;
}

private struct DeferredRecord
{
	AgentContextEvent event;
	string raw;
	AbsTime ts;
	int sourceLine;

	TranslatedEvent bind(OwnerEntry entry)
	{
		event.owner = entry.owner;
		event.setup_anchor = entry.setupAnchor;
		return TranslatedEvent(toJson(event), raw, ts, sourceLine);
	}
}

private enum SetupTransition { none, boundary, end, prompt }

private struct ValidContextRow
{
	string uuid;
	string parent;
	ContextOwner owner;
	SetupTransition setup;
	DeferredRecord record;
}

private alias ContextClassification = SumType!(ValidContextRow, TranslatedEvent);

/// Deduplicates context parse diagnostics independently of held records.
package(cydo) struct ClaudeContextDiagnosticLedger
{
	private OwnedStringSet diagnostics;

	TranslatedEvent[] take(TranslatedEvent[] events, string rowUuid, bool deliverUuidless)
	{
		@JSONPartial static struct Identity { string type; }
		size_t count;
		foreach (ref event; events)
		{
			if (translatedEventAs!Identity(event.translated).type != "agent/context")
			{
				if (rowUuid.length)
				{
					if (rowUuid in diagnostics)
						continue;
					diagnostics.insert(rowUuid);
				}
				else if (!deliverUuidless)
					continue;
			}
			events[count++] = event;
		}
		return events[0 .. count];
	}
}

struct ClaudeContextChains
{
	private OwnerEntry[string] owners;
	private string[] deferredUuids;
	private DeferredRecord[] deferredRecords;
	private bool setupOpen = true;
	private string setupAnchor;

	version (unittest)
	package(cydo) bool hasDeferredRecords() const
	{
		return deferredRecords.length > 0;
	}

	void observe(string raw, const ref HistoryRow row, int sourceLine = 0)
	{
		process(raw, row, sourceLine, false, null);
	}

	package(cydo) TranslatedEvent[] translate(string raw, const ref HistoryRow row, int sourceLine = 0,
		const(ClaudeHistoryProjection)* projection = null)
	{
		return process(raw, row, sourceLine, true, projection);
	}

	private TranslatedEvent[] process(string raw, const ref HistoryRow row, int sourceLine, bool emit,
		const(ClaudeHistoryProjection)* projection)
	{
		return classify(raw, row, sourceLine, projection).match!(
			(ValidContextRow valid) => apply(valid, emit),
			(TranslatedEvent diagnostic) => emit ? [diagnostic] : null,
		);
	}

	private ContextClassification classify(string raw, const ref HistoryRow row, int sourceLine,
		const(ClaudeHistoryProjection)* projection) const
	{
		validateToolResultCardinality(row);

		ContextFields fields;
		try
			fields = decodeContextFields(row);
		catch (Exception e)
			return row.type == "attachment" ? diagnostic(raw, sourceLine, e.msg)
				: ContextClassification(ValidContextRow.init);

		ValidContextRow valid;
		if (fields.sidechain)
			return ContextClassification(valid);
		valid.uuid = fields.uuid;
		valid.parent = fields.parent;
		try
		{
			if (fields.type == "attachment")
			{
				enforce(fields.uuid !in owners, "duplicate Claude attachment uuid: " ~ fields.uuid);
				AgentContextEvent event;
				event.uuid = fields.uuid;
				event.category = fields.category;
				event.model_text = fields.modelText;
				event.kind = fields.modelText.length ? ContextRecordKind.model_context : ContextRecordKind.bookkeeping;
				valid.record = DeferredRecord(event, raw, fields.ts, sourceLine);
			}
			else
			{
				valid.owner = historyContextOwner(raw, row, projection, fields.toolId);
				if (valid.owner.id.length)
				{
					if (fields.type == "system" && fields.subtype == "compact_boundary")
						valid.setup = SetupTransition.boundary;
					else if (fields.type == "assistant" || valid.owner.kind == ContextOwnerKind.tool)
						valid.setup = SetupTransition.end;
					else if (row.kind == HistoryRowKind.prompt && isSetupPrompt(fields))
						valid.setup = SetupTransition.prompt;
				}
			}
		}
		catch (Exception e)
			return row.type == "attachment" ? diagnostic(raw, sourceLine, e.msg)
				: ContextClassification(ValidContextRow.init);
		return ContextClassification(valid);
	}

	private static ContextClassification diagnostic(string raw, int sourceLine, string reason)
	{
		return ContextClassification(TranslatedEvent(makeUnrecognizedEvent(
			contextDiagnosticPrefix ~ reason), raw, AbsTime.init, sourceLine));
	}

	package(cydo) static void validateToolResultCardinality(const ref HistoryRow row)
	{
		enforce(row.toolResultCount <= 1,
			"Claude tool result row must contain at most one tool result");
	}

	private static ContextFields decodeContextFields(const ref HistoryRow row)
	{
		auto wire = &row.wire;
		ContextFields fields;
		fields.type = strictString(wire.type, "type");
		enforce(fields.type.length, row.structuralError.length ? row.structuralError : "type requires a non-empty string");
		enforce(!row.structuralError.length, row.structuralError);
		fields.sidechain = strictBool(wire.isSidechain, "isSidechain");
		if (fields.sidechain)
			return fields;
		enforce(!row.displayDecodeError.length, row.displayDecodeError);
		enforce(!row.classificationError.length, row.classificationError);

		fields.uuid = strictString(wire.uuid, "uuid");
		fields.parent = strictString(wire.parentUuid, "parentUuid", true);
		fields.subtype = strictString(wire.subtype, "subtype");
		auto timestamp = strictString(wire.timestamp, "timestamp");
		if (wire.timestamp.json.length)
			fields.ts = parseIso8601Timestamp(timestamp);
		strictString(wire.parent_tool_use_id, "parent_tool_use_id", true);
		strictBool(wire.isMeta, "isMeta");
		enforce(!row.compactSummary.isNull, "isCompactSummary must be a boolean");
		fields.compactSummary = row.compactSummary.get;
		strictBool(wire.isApiErrorMessage, "isApiErrorMessage");
		strictBool(wire.is_api_error_message, "is_api_error_message");
		strictBool(wire.joinedApiReply, "joinedApiReply");
		strictInt(wire.apiBlockIndex, "apiBlockIndex");
		strictString(wire.operation, "operation");

		requireToken(wire.message, "{", "message must be an object");
		strictString(row.message.id, "message.id");
		auto content = row.message.content;
		requireToken(content, "\"[", "message.content must be a string or array");
		if (content.json.startsWith("\""))
			fields.content = strictString(content, "message.content");
		foreach (ref block; row.userBlocks)
		{
			enforce(block.type.json.length, "Claude user content block requires a type");
			if (strictString(block.type, "message.content[].type") == "tool_result")
			{
				fields.toolId = strictString(block.tool_use_id, "tool_use_id");
				enforce(block.tool_use_id.json.length, "Claude tool result row requires a string tool_use_id");
			}
		}

		requireToken(wire.attachment, "{", "attachment must be an object");
		Attachment attachment;
		if (wire.attachment.json.length)
		{
			attachment = jsonParse!Attachment(wire.attachment.json);
			fields.category = strictString(attachment.type, "attachment.type");
			strictString(attachment.source_uuid, "attachment.source_uuid");
		}
		if (fields.type == "attachment")
		{
			enforce(fields.uuid.length, "attachment requires a non-empty string uuid");
			enforce(timestamp.length, "attachment requires a timestamp");
			enforce(wire.attachment.json.length, "attachment is required");
			enforce(attachment.type.json.length, "attachment type is required");
		}

		requireToken(wire.rendered, "[", "rendered must be an array");
		if (wire.rendered.json.length)
		{
			auto blocks = jsonParse!(RenderedBlock[])(wire.rendered.json);
			enforce(blocks.length, "rendered must be non-empty");
			foreach (ref block; blocks)
			{
				enforce(block.content.json.length, "rendered content is required");
				requireToken(block.content, "\"[", "rendered[].content must be a string or array");
				if (block.content.json.startsWith("\""))
					fields.modelText ~= strictString(block.content, "rendered[].content");
				else
				{
					auto items = jsonParse!(RenderedTextBlock[])(block.content.json);
					enforce(items.length, "rendered[].content must be non-empty");
					foreach (ref item; items)
					{
						enforce(item.type.json.length, "rendered[].content[].type is required");
						auto itemType = strictString(item.type, "rendered[].content[].type");
						enforce(itemType == "text", "rendered[].content[].type must be \"text\", got \"" ~ itemType ~ "\"");
						enforce(item.text.json.length, "rendered[].content[].text is required");
						fields.modelText ~= strictString(item.text, "rendered[].content[].text");
					}
				}
			}
		}
		return fields;
	}

	private TranslatedEvent[] apply(ref ValidContextRow row, bool emit)
	{
		auto entry = owners.get(row.parent, OwnerEntry.init);
		if (row.record.event.uuid.length)
		{
			auto uuid = register(row.uuid, entry);
			if (!entry.owner.id.length)
			{
				auto record = row.record;
				record.raw = record.raw.idup;
				record.event.uuid = uuid;
				record.event.category = ownedString(record.event.category);
				foreach (ref text; record.event.model_text)
					text = ownedString(text);
				deferredRecords ~= record;
				return null;
			}
			return emit ? [row.record.bind(entry)] : null;
		}

		if (row.owner.id.length)
		{
			row.owner.id = row.owner.id.idup;
			if (row.setup == SetupTransition.boundary)
			{
				setupOpen = true;
				setupAnchor = row.owner.id;
			}
			else if (row.setup == SetupTransition.end)
				setupOpen = false;
			if (setupOpen && !setupAnchor.length)
				setupAnchor = row.owner.id;
			entry = OwnerEntry(row.owner, setupOpen ? setupAnchor : null);
		}
		if (row.uuid.length)
			register(row.uuid, entry);

		if (row.setup != SetupTransition.prompt)
			return null;
		setupOpen = false;

		foreach (uuid; deferredUuids)
			owners[uuid] = entry;
		deferredUuids = null;
		TranslatedEvent[] events;
		if (emit)
			foreach (ref deferred; deferredRecords)
				events ~= deferred.bind(entry);
		deferredRecords = null;
		return events;
	}

	private static void requireToken(JSONFragment field, string tokens, string error)
	{
		enforce(!field.json.length || tokens.canFind(field.json[0]), error);
	}

	private static string strictString(JSONFragment field, string name, bool nullable = false)
	{
		if (!field.json.length || (nullable && field.json[0] == 'n'))
			return null;
		requireToken(field, "\"", name ~ " must be a string");
		return jsonParse!string(field.json);
	}

	package(cydo) static bool strictBool(JSONFragment field, string name)
	{
		requireToken(field, "tf", name ~ " must be a boolean");
		return field.json.length && field.json[0] == 't';
	}

	private static const(char)[] strictInt(JSONFragment field, string name)
	{
		auto token = field.json;
		if (!token.length)
			return null;
		enforce("-0123456789".canFind(token[0]) && !token.canFind('.', 'e', 'E'),
			name ~ " must be an integer");
		return token;
	}

	private static bool isSetupPrompt(const ref ContextFields fields)
	{
		return !fields.compactSummary &&
			!fields.content.startsWith("<local-command-stdout>", "<local-command-stderr>", "<command-name>/");
	}

	private string register(string uuid, OwnerEntry entry)
	{
		uuid = uuid.idup;
		owners[uuid] = entry;
		if (!entry.owner.id.length)
			deferredUuids ~= uuid;
		return uuid;
	}

}

@("Claude context diagnostic ledger owns diagnostic UUIDs")
unittest
{
	import cydo.foundation.testing.ownership : assertDetachedSlices;

	auto buffer = "xx00000000-0000-4000-8000-000000000001yy".idup;
	auto uuid = buffer[2 .. $ - 2];
	auto diagnostic = TranslatedEvent(makeUnrecognizedEvent("Claude context parse error"),
		null, AbsTime.init, 1);
	ClaudeContextDiagnosticLedger ledger;
	assert(ledger.take([diagnostic], uuid, false).length == 1);
	assert(ledger.take([diagnostic], uuid, false).length == 0);
	assertDetachedSlices(ledger, cast(const(void)[]) buffer);
}
