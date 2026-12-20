/// Decode the user records shared by Claude history rendering and queue replay.
module cydo.agent.drivers.claude_history_user;

import std.typecons : Nullable;

import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse;
import cydo.foundation.owned_string_set : ownedString;
import cydo.protocol : ContentBlock, LocalCommandRecovery, LocalCommandRecoveryRole;

package(cydo) enum ClaudeScalarUserKind { prompt, localCommandRecord, commandOutput, commandInvocation }

package(cydo) ClaudeScalarUserKind classifyClaudeScalarUser(string text, bool isMeta, bool hasOrigin)
{
	import std.algorithm : endsWith, startsWith;

	// Only absent origin metadata can identify an SDK local-command record.
	if (hasOrigin)
		return ClaudeScalarUserKind.prompt;

	if (isMeta && text.startsWith("<local-command-caveat>"))
		return ClaudeScalarUserKind.localCommandRecord;
	// set_model emits a stdout replay, but defers its journal rows until
	// the next prompt. Those rows follow that prompt's dequeue, not their own.
	if (text.startsWith("<command-name>/model</command-name>")
		&& text.endsWith("</command-args>"))
		return ClaudeScalarUserKind.localCommandRecord;
	if (isScalarCommandOutput(text))
		return ClaudeScalarUserKind.commandOutput;
	if (legacyCommandInvocation(text).length)
		return ClaudeScalarUserKind.commandInvocation;
	return ClaudeScalarUserKind.prompt;
}

private bool isScalarCommandOutput(string text)
{
	import std.regex : ctRegex, matchAll;
	return !text.matchAll(ctRegex!`^<local-command-(stdout|stderr)>(?:(?!</?local-command-(?:stdout|stderr)>)[\s\S])*</local-command-\1>$`).empty;
}

private string legacyCommandInvocation(string text)
{
	import std.algorithm : startsWith;
	import std.regex : ctRegex, matchAll;
	import std.string : strip;

	text = text.strip();
	if (!text.startsWith("<command-name>"))
		return null;
	enum invocation = ctRegex!(r"^<command-name>(/[^<>\s]+)</command-name>\s*"
		~ r"<command-message>[^<>]*</command-message>\s*"
		~ r"<command-args>([\s\S]*)</command-args>$");
	auto command = text.matchAll(invocation).front;
	if (command.empty)
		return null;
	auto args = command[2].strip();
	return args.length ? command[1] ~ " " ~ args : command[1];
}

// The transcript row and its split message buffer outlive the borrowed fragments.
@JSONPartial struct ClaudeHistoryUser
{
	@JSONPartial static struct Message { JSONFragment content; }
	@JSONPartial static struct Origin { @JSONOptional JSONFragment kind; }
	@JSONPartial static struct ImageSource
	{
		@JSONOptional string data;
		@JSONOptional string media_type;
	}
	@JSONPartial static struct Item
	{
		string type;
		@JSONOptional string tool_use_id;
		@JSONOptional JSONFragment content;
		@JSONOptional bool is_error;
		@JSONOptional string text;
		@JSONOptional ImageSource source;

		bool isUserBlock() const { return type == "text" || type == "image"; }

		bool isCaveat() const
		{
			import std.algorithm : startsWith;
			return type == "text" && text.startsWith("<local-command-caveat>");
		}
	}

	Message message;
	@JSONOptional bool isReplay;
	@JSONOptional bool isSynthetic;
	@JSONOptional bool isMeta;
	@JSONOptional bool dataFlowOn;
	@JSONOptional bool isSteering;
	@JSONOptional bool pending;
	@JSONOptional string parent_tool_use_id;
	@JSONOptional bool isSidechain;
	@JSONOptional JSONFragment turnCompanion;
	@JSONOptional JSONFragment mergedSendUuids;
	@JSONOptional JSONFragment toolUseResult;
	@JSONOptional JSONFragment tool_use_result;

	// The generic JSONFragment[] decoder can reserialize object elements and
	// collapse repeated keys. Borrow each element's original bytes instead.
	private static struct ContentSplit
	{
		const(char)[][] fragments;

		void handle(V)(V value)
		{
			import cydo.foundation.json : isProtocolArray;

			static if (isProtocolArray!V)
			{
				static struct BlockSliceSink
				{
					const(char)[][]* fragments;

					void putRawJson(const(char)[] raw) { *fragments ~= raw; }
					void handle(V)(V) { assert(false, "Claude content blocks require raw JSON"); }
				}

				import std.traits : Parameters;

				static assert(is(typeof(value.reader.parser.slice(0, 0)) == Parameters!(BlockSliceSink.putRawJson)[0]),
					"Claude content blocks require raw JSON with a matching character qualifier");
				value.reader(BlockSliceSink(&fragments));
			}
			else
				assert(0, "Expected a Claude content array");
		}
	}

	private static struct BlockHeaderProbe
	{
		BlockHeader header;
		bool promptTypeDecoded = true;
		string promptType;

		void handle(V)(V value)
		{
			import cydo.foundation.json : jsonCustomDeserializer;
			import cydo.foundation.json : isProtocolField, isProtocolMap;

			static if (isProtocolMap!V)
				value.reader(&this);
			else static if (isProtocolField!V)
			{
				string name;
				value.nameReader(jsonCustomDeserializer(&name));
				if (name == "type")
				{
					value.valueReader(jsonCustomDeserializer(&header.type));
					header.type = JSONFragment(header.type.json.idup);
					promptType = null;
					try promptType = jsonParse!string(header.type.json);
					catch (Exception error)
					{
						if (header.type.json[0] == '"')
							throw error;
						promptTypeDecoded = false;
					}
				}
				else if (name == "tool_use_id")
				{
					value.valueReader(jsonCustomDeserializer(&header.tool_use_id));
					header.tool_use_id = JSONFragment(header.tool_use_id.json.idup);
				}
			}
		}
	}

	static struct BlockHeader
	{
		JSONFragment type, tool_use_id;
	}

	static struct Decoded
	{
		ClaudeHistoryUser user;
		Item[] items;
		BlockHeader[] blocks;
		size_t toolResultCount;
		bool promptContent, userDecoded;
		string displayDecodeError;
	}

	version (unittest) private static void delegate(const(char)[]) observeContentForTest;

	static Decoded parse(string line, JSONFragment message)
	{
		Decoded decoded;
		const(char)[] content;
		if (message.json.length && message.json[0] == '{')
		{
			@JSONPartial static struct MessageHeader { @JSONOptional JSONFragment content; }
			content = jsonParse!MessageHeader(message.json).content.json;
		}

		ContentSplit split;
		if (content.length && content[0] == '[')
		{
			version (unittest)
				if (observeContentForTest !is null)
					observeContentForTest(content);
			JSONFragment(content).read(&split);
			decoded.blocks = new BlockHeader[split.fragments.length];
			bool allTypesDecoded = true;
			bool hasUserBlock;
			foreach (i, fragment; split.fragments)
			{
				if (fragment[0] != '{')
				{
					allTypesDecoded = false;
					continue;
				}
				BlockHeaderProbe probe;
				JSONFragment(fragment).read(&probe);
				decoded.blocks[i] = probe.header;
				allTypesDecoded = allTypesDecoded && probe.promptTypeDecoded;
				hasUserBlock = hasUserBlock || probe.promptType == "text" || probe.promptType == "image";
				if (probe.promptType == "tool_result")
					++decoded.toolResultCount;
			}
			decoded.promptContent = allTypesDecoded && hasUserBlock;
		}
		else
			decoded.promptContent = content.length && content[0] == '"';

		try
		{
			decoded.user = jsonParse!ClaudeHistoryUser(line);
			if (content.length && content[0] == '[')
			{
				decoded.items = new Item[split.fragments.length];
				foreach (i, fragment; split.fragments)
					decoded.items[i] = jsonParse!Item(fragment);
			}
			else if (decoded.promptContent)
			{
				string text;
				try text = jsonParse!string(content);
				catch (Exception) {}
				decoded.items = [Item(type: "text", text: text)];
			}
			decoded.userDecoded = true;
		}
		catch (Exception error)
			decoded.displayDecodeError = error.msg;
		return decoded;
	}

	struct QueueEcho
	{
		string text;
		bool hasText;
		bool hasImage;
	}

	package(cydo) static Nullable!string decodeOriginKind(JSONFragment origin)
	{
		if (origin.json is null || origin.json == "null")
			return Nullable!string.init;
		auto object = claudeQueueObject!Origin(origin, 0, "origin");
		if (object.kind.json is null)
			throw new ClaudeHistoryError("missing required field", 0, "origin.kind");
		return Nullable!string(claudeQueueString(object.kind, 0, "origin.kind", false));
	}

	package(cydo) static bool hasExactHumanOrigin(JSONFragment origin)
	{
		if (!origin.json.length || origin.json[0] != '{')
			return false;
		auto fields = jsonParse!(JSONFragment[string])(origin.json);
		auto kind = fields.get("kind", JSONFragment.init).json;
		return fields.length == 1 && kind.length && kind[0] == '"' && jsonParse!string(kind) == "human";
	}

	package(cydo) static Nullable!string decodeQueueOriginKind(JSONFragment origin)
	{
		auto kind = decodeOriginKind(origin);
		return kind == "human" && !hasExactHumanOrigin(origin) ? Nullable!string.init : kind;
	}

	package(cydo) static string nativeOrigin(Nullable!string originKind)
	{
		if (originKind.isNull || originKind.get == "human")
			return null;
		return originKind.get;
	}

	static LocalCommandRecovery localCommandKind(const ContentBlock[] blocks,
		bool hasOrigin, bool generated)
	{
		if (generated || blocks.length != 1 || blocks[0].type != "text")
			return LocalCommandRecovery.init;
		auto text = blocks[0].text;
		final switch (classifyClaudeScalarUser(text, false, hasOrigin))
		{
			case ClaudeScalarUserKind.prompt:
				return LocalCommandRecovery.init;
			case ClaudeScalarUserKind.commandInvocation:
				return LocalCommandRecovery(LocalCommandRecoveryRole.invocation, legacyCommandInvocation(text));
			case ClaudeScalarUserKind.localCommandRecord:
			case ClaudeScalarUserKind.commandOutput:
				return LocalCommandRecovery(LocalCommandRecoveryRole.output);
		}
	}

	bool canEchoQueue(const Item[] items, bool scalar, bool hasOrigin, out QueueEcho echo) const
	{
		import std.algorithm : any, endsWith, filter, map, startsWith;
		import std.array : join;

		if (parent_tool_use_id.length || isSidechain)
			return false;
		auto evidence = items.filter!(item => item.isUserBlock && !(isMeta && item.isCaveat));
		if (evidence.empty)
			return false;
		auto texts = evidence.filter!(item => item.type == "text")
			.map!(item => item.text);
		echo.hasImage = evidence.any!(item => item.type == "image");
		echo.hasText = texts.any!(block => block.length > 0);
		auto text = echo.text = texts.join("\n");

		if (scalar)
		{
			auto kind = classifyClaudeScalarUser(text, isMeta, hasOrigin);
			if (kind == ClaudeScalarUserKind.localCommandRecord || kind == ClaudeScalarUserKind.commandOutput)
				return false;
		}
		// Retain the queue rule for older arrays containing wrapped output.
		if (!scalar && !hasOrigin && ((text.startsWith("<local-command-stdout>") && text.endsWith("</local-command-stdout>"))
			|| (text.startsWith("<local-command-stderr>") && text.endsWith("</local-command-stderr>"))))
			return false;
		// These rendered meta items accompany the turn without delivering a send.
		if (isMeta && text.startsWith("<system-reminder>", "<command-name>"))
			return false;
		return true;
	}


}

/// Claude session data violates a history invariant.
class ClaudeHistoryError : Exception
{
	Nullable!int physicalLine;
	string detail, field, sessionPath, kind;

	this(string message, int line, string field, string sessionPath = null, string uuid = null)
	{
		import std.format : format;

		this.detail = message;
		this.field = field;
		this.sessionPath = sessionPath;
		if (line > 0)
			physicalLine = Nullable!int(line);
		auto location = sessionPath.length ? format!"Claude history %s%s: "(sessionPath,
			uuid.length ? format!" (uuid %s)"(uuid) : "") : "";
		super(location ~ (physicalLine.isNull ? format!"%s [field %s]"(message, field)
			: format!"%s [line %d, field %s]"(message, physicalLine.get, field)));
	}
}

package(cydo) string mergePersistedUserMessage(string stored, string persisted)
{
	import std.meta : AliasSeq, staticIndexOf;
	import std.traits : FieldNameTuple;
	import cydo.foundation.json : toJson;
	import cydo.protocol : ItemStartedEvent;

	alias identity = AliasSeq!("type", "item_id", "item_type", "name", "tool_server", "tool_source",
		"input", "text", "content", "meta_kinds", "uuid", "parent_tool_use_id", "is_sidechain",
		"native_origin", "local_command_recovery");
	alias projected = AliasSeq!("is_meta");
	alias enrichable = AliasSeq!("isCompactSummary");
	alias streamOnly = AliasSeq!("is_replay", "is_synthetic", "is_steering", "pending");
	alias annotation = AliasSeq!("history_boundary", "native_uuid_ambiguous", "native_submission_uuid",
		"correlation_id", "browser_nonce", "extras", "meta");
	alias fields = FieldNameTuple!ItemStartedEvent;
	static assert(fields.length == AliasSeq!(identity, projected, enrichable, streamOnly, annotation).length);

	auto live = jsonParse!ItemStartedEvent(stored);
	auto transcript = jsonParse!ItemStartedEvent(persisted);
	static foreach (field; fields)
	{{
		enum isIdentity = staticIndexOf!(field, identity) >= 0;
		enum isProjected = staticIndexOf!(field, projected) >= 0;
		enum isEnrichable = staticIndexOf!(field, enrichable) >= 0;
		enum isStreamOnly = staticIndexOf!(field, streamOnly) >= 0;
		enum isAnnotation = staticIndexOf!(field, annotation) >= 0;
		static assert(cast(int) isIdentity + isProjected + isEnrichable + isStreamOnly + isAnnotation == 1, field);

		auto lhs = __traits(getMember, live, field);
		auto rhs = __traits(getMember, transcript, field);
		static if (field == "content")
			auto agrees = toJson(lhs) == toJson(rhs);
		else static if (isIdentity)
			auto agrees = lhs == rhs;
		else static if (isProjected)
			// Claude 2.1.348 projects retry and refusal meta rows as synthetic on stdout.
			// Keep the live synthetic badge and outline entry; reload renders them as meta.
			auto agrees = lhs == rhs || (!lhs && rhs && live.is_synthetic);
		else static if (isEnrichable)
			auto agrees = !lhs || rhs;
		else static if (isStreamOnly)
			auto agrees = !rhs || lhs;
		else
			auto agrees = rhs == typeof(rhs).init;
		if (!agrees)
			throw new ClaudeHistoryError("Claude stdout user message " ~ live.uuid
				~ " disagrees with its transcript row: " ~ field, 0, field);
	}}
	if (live.isCompactSummary == transcript.isCompactSummary)
		return null;
	return stored[0 .. $ - 1] ~ `,"isCompactSummary":true}`;
}

package(cydo) ClaudeHistoryError claudeHistoryError(string path, string row, int line, string field, string kind)
{
	@JSONPartial static struct Identity { JSONFragment uuid; }
	Identity identity;
	try jsonParse(row, identity);
	catch (Exception) {} // A complete UUID read before a syntax error still identifies the row.
	return new ClaudeHistoryError(kind, line, field,
		path.length ? path : "<unknown session file>", partialClaudeQueueString(identity.uuid));
}

package(cydo) string claudeHistoryValueKind(JSONFragment fragment)
{
	if (!fragment.json.length)
		return "missing";
	switch (fragment.json[0])
	{
		case '"': return "string";
		case '{': return "object";
		case '[': return "array";
		case 't', 'f': return "boolean";
		case 'n': return "null";
		default: return "number";
	}
}

private ClaudeHistoryError queueTypeError(string message, int line, string field,
	string expected, JSONFragment value)
{
	auto error = new ClaudeHistoryError(message, line, field);
	error.kind = "expected " ~ expected ~ ", got " ~ claudeHistoryValueKind(value);
	return error;
}

/// Decode only the fields named by a typed queue probe.
T claudeQueueProbe(T)(const(char)[] json, int line, string field)
{
	try return jsonParse!T(json);
	catch (Exception error)
		throw new ClaudeHistoryError(error.msg, line, field);
}

T claudeQueueObject(T)(JSONFragment value, int line, string field)
{
	if (!value.json.length || value.json[0] != '{')
		throw queueTypeError("Claude queue " ~ field ~ " must be an object", line, field, "object", value);
	return claudeQueueProbe!T(value.json, line, field);
}

string claudeQueueString(JSONFragment value, int line, string field, bool nullable = true)
{
	if (!value.json.length || (nullable && value.json[0] == 'n'))
		return null;
	if (value.json[0] != '"')
		throw queueTypeError("Claude queue " ~ field ~ " must be a string", line, field, "string", value);
	return claudeQueueProbe!string(value.json, line, field);
}

/// Decode a complete string retained by a probe whose enclosing row failed to parse.
package(cydo) string partialClaudeQueueString(JSONFragment value)
{
	if (!value.json.length || value.json[0] != '"')
		return null;
	try return jsonParse!string(value.json);
	catch (Exception) return null;
}

bool claudeQueueBoolean(JSONFragment value, int line, string field, bool nullable = false)
{
	if (value.json.length == 0)
		return false;
	switch (value.json[0])
	{
		case 't': return true;
		case 'f': return false;
		case 'n':
			if (nullable)
				return false;
			goto default;
		default:
			throw queueTypeError("Invalid Claude queue echo candidate: expected a boolean",
				line, field, "boolean", value);
	}
}

package(cydo) bool isCanonicalClaudeQueueUuid(string text)
{
	import std.uuid : UUIDParsingException, parseUUID;

	auto input = text;
	try
	{
		auto uuid = parseUUID(input);
		return !uuid.empty && uuid.toString() == text;
	}
	catch (UUIDParsingException)
		return false;
}

package(cydo) void requireClaudeQueueUuid(string text, int line, string field)
{
	if (!isCanonicalClaudeQueueUuid(text))
		throw new ClaudeHistoryError("Claude queue identity must be a canonical UUID", line, field);
}

/// Decode membership recorded by older, unflagged Claude sends.
string[] claudeMergeMembers(JSONFragment value, int line, string canonicalUuid)
{
	import std.format : format;
	if (!value.json.length)
		return null;
	if (value.json[0] != '[')
		throw queueTypeError("Claude merge membership must be an array of canonical UUIDs",
			line, "mergedSendUuids", "array", value);
	auto values = claudeQueueProbe!(JSONFragment[])(value.json, line, "mergedSendUuids");
	string[] members;
	bool[string] seen;
	foreach (index, value_; values)
	{
		auto field = format!"mergedSendUuids[%d]"(index);
		auto text = claudeQueueString(value_, line, field, false);
		requireClaudeQueueUuid(text, line, field);
		if (text == canonicalUuid || text in seen)
			throw new ClaudeHistoryError("Claude merge member repeats an identity", line, field);
		seen[text] = true;
		members ~= text;
	}
	if (members.length)
		requireClaudeQueueUuid(canonicalUuid, line, "uuid");
	return members;
}

/// A root user record owns its UUID independently of echo attribution.
package(cydo) bool isClaudeRootUser(JSONFragment parent, JSONFragment sidechain)
{
	auto json = parent.json;
	return (!json.length || json[0] == 'n' || (json[0] == '"' && jsonParse!string(json).length == 0))
		&& (!sidechain.json.length || sidechain.json[0] != 't');
}

/// Persisted identity ownership within a Claude transcript lineage.
package(cydo) struct ClaudeIdentityReservations
{
	private enum Use : size_t { plain, merge }
	private Use[string] used;

	void check(string uuid, string[] members, int line, string field = "uuid") const
	{
		import std.format : format;

		if (auto priorMerge = uuid in used)
			if (*priorMerge == Use.merge || members.length)
				throw new ClaudeHistoryError("Claude send UUID was already used: " ~ uuid, line, field);
		foreach (index, member; members)
			if (member in used)
				throw new ClaudeHistoryError("Claude merge member was already used: " ~ member,
					line, format!"mergedSendUuids[%d]"(index));
	}

	void record(string uuid, string[] members)
	{
		void reserve(string key, Use use)
		{
			if (auto previous = key in used)
				*previous = use;
			else
				used[ownedString(key)] = use;
		}

		if (uuid.length)
			reserve(uuid, members.length ? Use.merge : Use.plain);
		foreach (member; members)
			reserve(member, Use.merge);
	}
}

@("Claude shared prompt and display decoders match their array oracles")
unittest
{
	static bool oracle(JSONFragment contentFragment)
	{
		auto content = contentFragment.json;
		if (content is null || content.length == 0)
			return false;
		if (content[0] == '"')
			return true;
		if (content[0] != '[')
			return false;

		@JSONPartial static struct ContentItem { string type; }
		ContentItem[] items;
		try
			items = jsonParse!(ContentItem[])(content);
		catch (Exception)
			return false;
		foreach (item; items)
			if (item.type == "text" || item.type == "image")
				return true;
		return false;
	}

	import std.exception : collectException;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	string[] scalars = [`null`, `42`, `true`, `false`, `"text"`, `""`,
		`"te\u0078t"`, `{}`, `{"type":"text"}`, `[]`];
	string[] elements = [
		`null`, `42`, `true`, `"text"`, `[]`, `["text"]`, `{}`,
		`{"unexpected":"value"}`, `{"type":null}`, `{"type":42}`, `{"type":true}`,
		`{"type":false}`, `{"type":[]}`, `{"type":{}}`, `{"type":""}`,
		`{"type":"tool_result"}`, `{"type":"text"}`, `{"type":"image"}`,
		`{"type":"te\u0078t"}`, `{"ty\u0070e":"image"}`,
		`{"type":"text","type":"image"}`, `{"type":"text","type":"unknown"}`,
		`{"type":1,"type":"text"}`, `{"type":"text","type":1}`,
		`{"type":null,"type":"text"}`, `{"type":"text","type":null}`,
		`{"type":false,"type":"text"}`, `{"type":"text","type":false}`,
		`{"type":"tool_result","tool_use_id":{},"tool_use_id":"valid"}`,
		`{"type":"tool_result","tool_use_id":"valid","tool_use_id":[]}`,
		`{"type":"tool_result","tool_use_id":"first","tool_use_id":"last"}`,
		`{"type":"text","text":42}`, `{"type":"text","text":null}`,
		`{"type":"image","source":[]}`, `{"type":"image","source":null}`,
		`{"type":"image","source":{"data":false}}`,
		`{"type":"tool_result","tool_use_id":42}`,
		`{"type":"tool_result","is_error":"x"}`,
		`{"type":"tool_result","is_error":null}`,
		`{"type":"tool_result","content":{"x":true}}`,
	];
	auto matrix = scalars.dup;
	foreach (element; elements)
		matrix ~= ["[" ~ element ~ "]", `[{"type":"text"},` ~ element ~ "]",
			"[" ~ element ~ `,{"type":"image"}]`];

	foreach (content; matrix)
	{
		auto message = `{"content":` ~ content ~ "}";
		auto raw = `{"type":"user","uuid":"prompt","message":` ~ message;
		auto user = ClaudeHistoryUser.parse(raw ~ "}", JSONFragment(message));
		foreach (meta; [false, true])
		{
			auto row = ClaudeCodeAgent.parseHistoryRow(raw ~ (meta ? `,"isMeta":true}` : "}"));
			assert((row.kind == ClaudeCodeAgent.HistoryRowKind.prompt) ==
				(!meta && oracle(JSONFragment(content))), content);
		}

		if (content[0] != '[')
			continue;
		ClaudeHistoryUser.Item[] expected;
		auto error = collectException(expected = jsonParse!(ClaudeHistoryUser.Item[])(content));
		if (error is null)
			assert(user.userDecoded && user.items == expected, content);
		else
			assert(!user.userDecoded && user.displayDecodeError == error.msg, content);
	}
}

@("Claude display and queue preserve their duplicate block key rules")
unittest
{
	import std.exception : collectException;
	import cydo.agent.drivers.claude_queue : decodeClaudeQueueUser;

	static struct Case
	{
		string block;
		bool prompt, display, queue;
		string lastType, lastId;
	}
	foreach (test; [
		Case(`"type":false,"type":"text"`, false, false, true, `"text"`),
		Case(`"type":"text","type":false`, false, false, false, "false"),
		Case(`"type":"image","type":"text"`, true, true, true, `"text"`),
		Case(`"type":"text","tool_use_id":{},"tool_use_id":"last"`, true, false, true, `"text"`, `"last"`),
		Case(`"type":"text","tool_use_id":"first","tool_use_id":[]`, true, false, false, `"text"`, "[]"),
		Case(`"type":"text","tool_use_id":"first","tool_use_id":"last"`, true, true, true, `"text"`, `"last"`),
	])
	{
		auto message = `{"content":[{"text":"ok",` ~ test.block ~ "}]}";
		auto row = `{"type":"user","uuid":"00000000-0000-4000-8000-000000000002",`
			~ `"mergedSendUuids":["00000000-0000-4000-8000-000000000001"],"message":` ~ message ~ "}";
		auto decoded = ClaudeHistoryUser.parse(row, JSONFragment(message));
		assert(decoded.promptContent == test.prompt && decoded.userDecoded == test.display, row);
		assert(decoded.blocks[0].type.json == test.lastType && decoded.blocks[0].tool_use_id.json == test.lastId, row);
		assert((collectException(decodeClaudeQueueUser(row, 1)) is null) == test.queue, row);
	}
}

@("Claude scalar command output requires a single matching wrapper")
unittest
{
	enum stdoutOpen = "<local-command-stdout>";
	enum stdoutClose = "</local-command-stdout>";
	enum stderrOpen = "<local-command-stderr>";
	enum stderrClose = "</local-command-stderr>";

	foreach (text; [
		stdoutOpen ~ "first line\nsecond line" ~ stdoutClose,
		stderrOpen ~ "error" ~ stderrClose,
	])
		assert(isScalarCommandOutput(text), text);

	foreach (text; [
		stdoutOpen ~ stdoutOpen ~ "output" ~ stdoutClose,
		stdoutOpen ~ stderrOpen ~ "output" ~ stdoutClose,
		stderrOpen ~ stdoutClose ~ "output" ~ stderrClose,
		stderrOpen ~ stderrClose ~ "output" ~ stderrClose,
		stdoutOpen ~ "output" ~ stderrClose,
		stdoutOpen ~ "output" ~ stdoutClose ~ " trailing text",
		stdoutOpen ~ "output" ~ stdoutClose ~ "\n",
	])
		assert(!isScalarCommandOutput(text), text);
}

@("Claude legacy command invocations recover the command and trimmed arguments")
unittest
{
	enum invocation = "<command-name>/compact</command-name>\n"
		~ "<command-message>compact</command-message>\n";
	assert(legacyCommandInvocation(invocation ~ "<command-args></command-args>") == "/compact");
	assert(legacyCommandInvocation(" \n" ~ invocation ~ "<command-args> keep X\nkeep Y </command-args>\n")
		== "/compact keep X\nkeep Y");
	assert(legacyCommandInvocation(invocation ~ "<command-args></command-args> trailing text") is null);
}

@("Claude identity reservations own send UUIDs and merge members")
unittest
{
	import cydo.foundation.testing.ownership : assertDetachedSlices;

	import std.exception : assertThrown;

	enum sendUuid = "00000000-0000-4000-8000-000000000001";
	enum memberUuid = "00000000-0000-4000-8000-000000000002";
	auto buffer = ("xx" ~ sendUuid ~ memberUuid ~ "yy").idup;
	auto uuid = buffer[2 .. 2 + sendUuid.length];
	auto member = buffer[2 + sendUuid.length .. $ - 2];
	ClaudeIdentityReservations reservations;
	reservations.record(uuid, [member]);
	assertThrown!ClaudeHistoryError(reservations.check(uuid, null, 2));
	assertThrown!ClaudeHistoryError(reservations.check(member, null, 2));
	assertDetachedSlices(reservations, cast(const(void)[]) buffer);
}

@("JSON ingress 5: Claude history user block headers own their bytes")
unittest
{
	import core.memory : GC;
	import std.array : array;
	import std.range : repeat;

	auto message = `{"content":[{"type":"tool_result","tool_use_id":"tool-id","content":"`
		~ 'x'.repeat(1024 * 1024).array.idup ~ `"}]}`;
	auto line = `{"type":"user","uuid":"record-id","message":` ~ message ~ "}";
	auto messageBlock = GC.addrOf(message.ptr);
	auto lineBlock = GC.addrOf(line.ptr);
	assert(messageBlock !is null && lineBlock !is null);
	const(char)[] splitContent;
	ClaudeHistoryUser.observeContentForTest = (content) { splitContent = content; };
	scope (exit) ClaudeHistoryUser.observeContentForTest = null;
	auto user = ClaudeHistoryUser.parse(line, JSONFragment(message));
	auto splitBlock = GC.addrOf(splitContent.ptr);
	assert(splitBlock !is null);
	assert(user.userDecoded && user.toolResultCount == 1 && user.blocks.length == 1);
	assert(user.items.length == 1 && user.items[0].tool_use_id == "tool-id");
	assert(user.items[0].content.json.length == 1024 * 1024 + 2);
	auto header = user.blocks[0];
	assert(header.type.json == `"tool_result"` && header.tool_use_id.json == `"tool-id"`);
	auto itemContentBlock = GC.addrOf(user.items[0].content.json.ptr);
	assert(itemContentBlock !is lineBlock, "tool result content aliases the row");
	assert(itemContentBlock !is splitBlock, "tool result content aliases the split input");
	assert(itemContentBlock !is messageBlock, "tool result content aliases the message");
	auto toolIdBlock = GC.addrOf(user.items[0].tool_use_id.ptr);
	assert(toolIdBlock !is lineBlock, "decoded tool ID aliases the row");
	assert(toolIdBlock !is splitBlock, "decoded tool ID aliases the split input");
	assert(toolIdBlock !is messageBlock, "decoded tool ID aliases the message");
	auto typeBlock = GC.addrOf(header.type.json.ptr);
	assert(typeBlock !is splitBlock, "block type aliases the split input");
	assert(typeBlock !is messageBlock, "block type aliases the message");
	auto headerIdBlock = GC.addrOf(header.tool_use_id.json.ptr);
	assert(headerIdBlock !is splitBlock, "block tool ID aliases the split input");
	assert(headerIdBlock !is messageBlock, "block tool ID aliases the message");
}
