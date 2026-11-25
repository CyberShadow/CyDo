/// Decode the user records shared by Claude history rendering and queue replay.
module cydo.agent.drivers.claude_history_user;

import std.typecons : Nullable;

import ae.utils.json : JSONFragment, JSONName, JSONOptional, JSONPartial, jsonParse;

/// Fields interpreted before routing a Claude transcript record.
@JSONPartial struct ClaudeHistoryRecord
{
	string type;
	string subtype;
	@JSONOptional @JSONName("version") JSONFragment version_;
	@JSONOptional JSONFragment timestamp;
	@JSONOptional JSONFragment apiBlockIndex;

	static ClaudeHistoryRecord parse(string line)
	{
		return jsonParse!ClaudeHistoryRecord(line);
	}

	static bool isStringOrAbsent(JSONFragment value)
	{
		auto json = value.json;
		return json.length == 0 || json == "null" || json[0] == '"';
	}

	Nullable!string timestampText() const
	{
		import std.exception : enforce;

		enforce(isStringOrAbsent(timestamp), "Claude history timestamp must be a string");
		return timestamp.json.length && timestamp.json != "null"
			? Nullable!string(jsonParse!string(timestamp.json)) : Nullable!string.init;
	}
}

@JSONPartial struct ClaudeHistoryUser
{
	@JSONPartial static struct Message { JSONFragment content; }
	@JSONPartial static struct Origin { @JSONOptional string kind; }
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
	@JSONOptional bool isSteering;
	@JSONOptional bool pending;
	@JSONOptional string uuid;
	@JSONOptional string parent_tool_use_id;
	@JSONOptional bool isSidechain;
	@JSONOptional JSONFragment turnCompanion;
	@JSONOptional JSONFragment origin;
	@JSONOptional JSONFragment mergedSendUuids;
	@JSONOptional JSONFragment toolUseResult;
	@JSONOptional JSONFragment tool_use_result;

	static ClaudeHistoryUser parse(string line, out Item[] items)
	{
		auto raw = jsonParse!ClaudeHistoryUser(line);
		auto content = raw.message.content.json;
		if (content.length && content[0] == '[')
			items = jsonParse!(Item[])(content);
		else if (content.length && content[0] == '"')
		{
			string text;
			try text = jsonParse!string(content);
			catch (Exception) {}
			items = [Item(type: "text", text: text)];
		}
		return raw;
	}

	struct QueueEcho
	{
		string text;
		bool hasText;
		bool hasImage;
	}

	bool canEchoQueue(const Item[] items, out QueueEcho echo) const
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

		// Legacy CLIs persisted wrapped local output as a non-meta user row.
		if ((text.startsWith("<local-command-stdout>") && text.endsWith("</local-command-stdout>"))
			|| (text.startsWith("<local-command-stderr>") && text.endsWith("</local-command-stderr>")))
			return false;
		// These rendered meta items accompany the turn without delivering a send.
		if (isMeta && text.startsWith("<system-reminder>", "<command-name>"))
			return false;
		return true;
	}


}

/// The persisted queue records cannot be attributed to a complete history.
class ClaudeQueueHistoryError : Exception
{
	Nullable!int physicalLine;

	this(string message, int line, string field)
	{
		import std.format : format;

		if (line > 0)
			physicalLine = Nullable!int(line);
		super(physicalLine.isNull ? format!"%s [field %s]"(message, field)
			: format!"%s [line %d, field %s]"(message, physicalLine.get, field));
	}
}

/// Decode only the fields named by a typed queue probe.
T claudeQueueProbe(T)(string json, int line, string field)
{
	try return jsonParse!T(json);
	catch (Exception error)
		throw new ClaudeQueueHistoryError(error.msg, line, field);
}

T claudeQueueObject(T)(JSONFragment value, int line, string field)
{
	if (!value.json.length || value.json[0] != '{')
		throw new ClaudeQueueHistoryError("Claude queue " ~ field ~ " must be an object", line, field);
	return claudeQueueProbe!T(value.json, line, field);
}

string claudeQueueString(JSONFragment value, int line, string field, bool nullable = true)
{
	if (!value.json.length || (nullable && value.json == "null"))
		return null;
	if (value.json[0] != '"')
		throw new ClaudeQueueHistoryError("Claude queue " ~ field ~ " must be a string", line, field);
	return claudeQueueProbe!string(value.json, line, field);
}

bool claudeQueueBoolean(JSONFragment value, int line, string field, bool nullable = false)
{
	switch (value.json)
	{
		case "true": return true;
		case "", "false": return false;
		case "null":
			if (nullable)
				return false;
			goto default;
		default:
			throw new ClaudeQueueHistoryError("Invalid Claude queue echo candidate: expected a boolean", line, field);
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
		throw new ClaudeQueueHistoryError("Claude queue identity must be a canonical UUID", line, field);
}

/// Decode merge metadata only at the queue or registered mirror boundary.
string[] claudeMergeMembers(JSONFragment value, int line, string canonicalUuid)
{
	import std.format : format;
	if (!value.json.length)
		return null;
	if (value.json[0] != '[')
		throw new ClaudeQueueHistoryError("Claude merge membership must be an array of canonical UUIDs",
			line, "mergedSendUuids");
	auto values = claudeQueueProbe!(JSONFragment[])(value.json, line, "mergedSendUuids");
	string[] members;
	bool[string] seen;
	foreach (index, value_; values)
	{
		auto field = format!"mergedSendUuids[%d]"(index);
		auto text = claudeQueueString(value_, line, field, false);
		requireClaudeQueueUuid(text, line, field);
		if (text == canonicalUuid || text in seen)
			throw new ClaudeQueueHistoryError("Claude merge member repeats an identity", line, field);
		seen[text] = true;
		members ~= text;
	}
	requireClaudeQueueUuid(canonicalUuid, line, "uuid");
	return members;
}

/// A root user record owns its UUID independently of echo attribution.
package(cydo) bool isClaudeRootUser(JSONFragment parent, JSONFragment sidechain)
{
	return (!parent.json.length || parent.json == "null" || parent.json == `""`)
		&& sidechain.json != "true";
}

/// Persisted identity ownership within a Claude transcript lineage.
package(cydo) struct ClaudeIdentityReservations
{
	private bool[string] used;

	void check(string uuid, string[] members, int line, string field = "uuid") const
	{
		import std.format : format;

		if (auto priorMerge = uuid in used)
			if (*priorMerge || members.length)
				throw new ClaudeQueueHistoryError("Claude send UUID was already used: " ~ uuid, line, field);
		foreach (index, member; members)
			if (member in used)
				throw new ClaudeQueueHistoryError("Claude merge member was already used: " ~ member,
					line, format!"mergedSendUuids[%d]"(index));
	}

	void record(string uuid, string[] members)
	{
		if (uuid.length)
			used[uuid] = members.length > 0;
		foreach (member; members)
			used[member] = true;
	}
}
