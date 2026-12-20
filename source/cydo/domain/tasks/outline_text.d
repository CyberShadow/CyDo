module cydo.domain.tasks.outline_text;

import cydo.foundation.system.known_messages : systemMessageLabelWithTid;
import cydo.foundation.json : JSONFragment, JSONPartial, isOwnedJson, jsonParse;
import cydo.protocol.user_event : UserEventInput;
import ae.utils.array : nonNull;
import std.typecons : Nullable;

package(cydo):

// Keep the raw outline contract in sync with outline-text-vectors.json
// and the full-replay capture in outlineStreams.test.ts.
struct TextPrefix
{
	enum limit = 512;
	private string stored;
	size_t points;

	// toJson writes a null string as null. A `= ""` field initializer is not
	// enough, as default-initialized structs still get a null string.
	string text() const { return stored.nonNull; }

	void append(string value)
	{
		size_t end = value.length;
		foreach (index, dchar point; value)
		{
			if (points == limit)
			{
				end = index;
				break;
			}
			points++;
		}
		if (end)
			stored ~= end == value.length ? value : value[0 .. end].idup;
	}
}

string outlineTextPrefix(string text)
{
	TextPrefix prefix;
	prefix.append(text);
	return prefix.text;
}

bool isOutlineWhitespaceOnly(string text)
{
	foreach (dchar point; text)
		if (!(point >= 0x09 && point <= 0x0D) &&
			!(point >= 0x2000 && point <= 0x200A) &&
			point != 0x20 && point != 0xA0 && point != 0x1680 &&
			point != 0x2028 && point != 0x2029 && point != 0x202F &&
			point != 0x205F && point != 0x3000 && point != 0xFEFF)
			return false;
	return true;
}

@JSONPartial private struct OutlineUserMeta
{
	string label, bodyVar;
	int tid;
	bool bodyMarkdown;
	string[string] vars;
}

struct OutlineUserBody
{
	string text, label;
	bool hasMeta, labelIsPreview, markdown;
}

static assert(isOwnedJson!OutlineUserBody);

OutlineUserBody selectOutlineUser(ref const UserEventInput event, JSONFragment meta, bool receipt = false)
{
	@JSONPartial static struct ContentBlock
	{
		string type, text;
	}

	auto fields = jsonParse!(Nullable!(OutlineUserMeta[]))(meta.json is null ? "null" : meta.json);
	TextPrefix prefix;
	string label;
	bool hasBody, markdown;
	if (!fields.isNull)
	{
		const data = fields.get[0];
		label = systemMessageLabelWithTid(data.label, data.tid);
		if (data.bodyVar.length)
		{
			auto body = data.vars.get(data.bodyVar, null);
			prefix.append(body);
			hasBody = !isOutlineWhitespaceOnly(body);
			markdown = data.bodyMarkdown;
		}
	}
	else if (event.content.json.length && event.content.json[0] == '[')
	{
		foreach (ref block; jsonParse!(ContentBlock[])(event.content.json))
		{
			if (block.type != "text") continue;
			if (prefix.points < TextPrefix.limit)
				prefix.append(block.text);
			hasBody = hasBody || !isOutlineWhitespaceOnly(block.text);
		}
	}
	else if (receipt && event.type == "item/started" && event.item_type == "user_message" &&
		event.text.json.length && event.text.json[0] == '"')
		prefix.append(jsonParse!string(event.text.json));

	const labelIsPreview = label.length != 0 && !hasBody;
	return OutlineUserBody(labelIsPreview ? outlineTextPrefix(label) : prefix.text,
		label, !fields.isNull, labelIsPreview, markdown && !labelIsPreview);
}
