module cydo.protocol.user_event;

import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse;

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
	static string stringText(const JSONFragment value)
	{
		return value.json.length && value.json[0] == '"' ? jsonParse!string(value.json) : null;
	}
	static string blockText(const JSONFragment value)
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

	if (event.content.json.length && event.content.json[0] == '['
		&& (text = blockText(event.content)).length)
		return text;
	if (wrappedContent.json.length && wrappedContent.json[0] == '[')
		return blockText(wrappedContent);
	return "";
}

@("Message text decodes fields in priority order and preserves legacy fallbacks")
unittest
{
	import std.exception : assertThrown;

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
		(`{"content":[{"type":"text","text":"first "},{"type":"image","source":{"type":"base64"}},`
			~ `{"type":"text"},{"type":"text","text":null},{"type":"thinking","text":"ignore"},`
			~ `{"type":"text","text":"second","metadata":{"key":"value"}}]}`): "first second",
		`{}`: "",
		`{"pending":true,"text":"ignore","content":[{"type":"text","text":"blocks"}]}`: "blocks",
		`{"content":"thought","delta_type":"thinking_delta"}`: "",
	])
	{
		auto probe = jsonParse!Probe(event);
		assert(messageText(probe) == expected, event);
	}
	foreach (event; [
		`{"content":[[],{"type":"text","text":"ignore"}],"message":{"content":[{"type":"text","text":"fallback"}]}}`,
		`{"message":{"content":[{"type":"text","text":{}}]}}`,
	])
	{
		auto probe = jsonParse!Probe(event);
		assertThrown(messageText(probe), event);
	}
}

@JSONPartial package(cydo) struct UserEventInput
{
	string type, item_type;
	@JSONOptional JSONFragment meta, native_origin;
	mixin MessageTextFields;
	@JSONOptional bool isCompactSummary, is_replay, is_steering;
}

package(cydo) JSONFragment replayedMeta(ref const UserEventInput event, string appendedMetaJson)
{
	return appendedMetaJson is null ? event.meta : JSONFragment(appendedMetaJson);
}
