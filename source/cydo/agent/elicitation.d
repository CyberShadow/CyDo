/// MCP elicitation: what the agent drivers share.
module cydo.agent.elicitation;

import std.algorithm : canFind, map, startsWith;
import std.array : array;
import std.exception : enforce;
import std.typecons : Nullable;

import cydo.agent.session : AgentDialogOutcome;
import cydo.foundation.json : JSONFragment, JSONName, JSONOptional, JSONPartial, JSONRequired, jsonParse, toJson;
import cydo.protocol : AgentDialogResult, AgentFormField, AgentFormFieldType, AgentFormOption;

/// An elicitation CyDo cannot show: an unsupported schema, a bad URL or an
/// unknown mode. The driver cancels it and reports it.
class ElicitationUnsupported : Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__, Throwable next = null)
	{
		super(msg, file, line, next);
	}
}

@JSONPartial private struct McpObjectSchema
{
	@JSONRequired string type;
	@JSONRequired JSONFragment[string] properties;
	@JSONOptional string[] required;
}

@JSONPartial private struct McpOption
{
	@JSONRequired @JSONName("const") string const_;
	@JSONOptional string title;
}

@JSONPartial private struct McpItems
{
	@JSONOptional string type;
	@JSONName("enum") @JSONOptional Nullable!(string[]) enum_;
	@JSONOptional Nullable!(McpOption[]) anyOf;
}

@JSONPartial private struct McpField
{
	@JSONRequired string type;
	@JSONOptional string title;
	@JSONOptional string description;
	@JSONOptional string format;
	@JSONOptional Nullable!double minLength;
	@JSONOptional Nullable!double maxLength;
	@JSONOptional Nullable!double minimum;
	@JSONOptional Nullable!double maximum;
	@JSONOptional Nullable!double minItems;
	@JSONOptional Nullable!double maxItems;
	@JSONName("default") @JSONOptional JSONFragment default_;
	@JSONName("enum") @JSONOptional Nullable!(string[]) enum_;
	@JSONOptional string[] enumNames;
	@JSONOptional Nullable!(McpOption[]) oneOf;
	@JSONOptional Nullable!McpItems items;
}

/// The fields of an MCP form's `requestedSchema`, in `order` (the keys of its
/// properties).
AgentFormField[] parseMcpForm(JSONFragment schema, const(string)[] order)
{
	try
	{
		auto object = jsonParse!McpObjectSchema(schema.json);
		enforce!ElicitationUnsupported(object.type == "object", "The form schema is not an object");
		enforce!ElicitationUnsupported(order.length == object.properties.length,
			"The form's field order does not match its properties");
		AgentFormField[] fields;
		foreach (key; order)
		{
			auto property = key in object.properties;
			enforce!ElicitationUnsupported(property !is null,
				"The form's field order names a missing property: " ~ key);
			auto field = parseField(jsonParse!McpField(property.json), key);
			field.required = object.required.canFind(key);
			fields ~= field;
		}
		return fields;
	}
	catch (ElicitationUnsupported e)
		throw e;
	catch (Exception e)
		throw new ElicitationUnsupported("Invalid form schema: " ~ e.msg, __FILE__, __LINE__, e);
}

private AgentFormField parseField(McpField schema, string key)
{
	AgentFormField field;
	field.key = key;
	field.label = schema.title.length ? schema.title : key;
	field.description = schema.description;
	switch (schema.type)
	{
		case "string":
			if (!schema.enum_.isNull)
				field.options = enumOptions(schema.enum_.get, schema.enumNames);
			else if (!schema.oneOf.isNull)
				field.options = titledOptions(schema.oneOf.get);
			else
			{
				field.type = AgentFormFieldType.text;
				enforce!ElicitationUnsupported(
					["", "email", "uri", "date", "date-time"].canFind(schema.format),
					"Unsupported string format: " ~ schema.format);
				field.format = schema.format;
				field.min_length = schema.minLength;
				field.max_length = schema.maxLength;
				break;
			}
			field.type = AgentFormFieldType.choice;
			enforce!ElicitationUnsupported(field.options.length, "A choice field has no options: " ~ key);
			break;
		case "number", "integer":
			field.type = schema.type == "number" ? AgentFormFieldType.number : AgentFormFieldType.integer;
			field.minimum = schema.minimum;
			field.maximum = schema.maximum;
			break;
		case "boolean":
			field.type = AgentFormFieldType.boolean;
			break;
		case "array":
			enforce!ElicitationUnsupported(!schema.items.isNull, "A list field has no items: " ~ key);
			auto items = schema.items.get;
			enforce!ElicitationUnsupported(items.type == "" || items.type == "string",
				"A list field's items are not strings: " ~ key);
			if (!items.enum_.isNull)
				field.options = enumOptions(items.enum_.get, null);
			else
			{
				enforce!ElicitationUnsupported(!items.anyOf.isNull, "A list field has no options: " ~ key);
				field.options = titledOptions(items.anyOf.get);
			}
			enforce!ElicitationUnsupported(field.options.length, "A list field has no options: " ~ key);
			field.type = AgentFormFieldType.choices;
			field.min_items = schema.minItems;
			field.max_items = schema.maxItems;
			break;
		default:
			throw new ElicitationUnsupported("Unsupported field type: " ~ schema.type);
	}
	if (schema.default_.json.length)
		field.default_ = parseDefault(schema.default_, field);
	return field;
}

private AgentFormOption[] enumOptions(string[] values, string[] names)
{
	AgentFormOption[] options;
	foreach (i, value; values)
		options ~= AgentFormOption(value, i < names.length && names[i].length ? names[i] : value);
	return options;
}

private AgentFormOption[] titledOptions(McpOption[] options)
{
	return options.map!(option =>
		AgentFormOption(option.const_, option.title.length ? option.title : option.const_)).array;
}

/// The default to prefill, or nothing for a choice outside the options.
package(cydo.agent) JSONFragment parseDefault(JSONFragment value, const ref AgentFormField field)
{
	const first = value.json[0];
	const isString = first == '"';
	const isNumber = first == '-' || (first >= '0' && first <= '9');
	bool offered(string choice)
	{
		return field.options.canFind!(option => option.value == choice);
	}

	final switch (field.type)
	{
		case AgentFormFieldType.text:
			enforce!ElicitationUnsupported(isString, "Mistyped default for " ~ field.key);
			return JSONFragment(toJson(jsonParse!string(value.json)));
		case AgentFormFieldType.number:
		case AgentFormFieldType.integer:
			enforce!ElicitationUnsupported(isNumber, "Mistyped default for " ~ field.key);
			const number = jsonParse!double(value.json);
			if (field.type == AgentFormFieldType.integer)
			{
				import std.math : floor;
				enforce!ElicitationUnsupported(number == floor(number), "Mistyped default for " ~ field.key);
			}
			return JSONFragment(value.json.idup);
		case AgentFormFieldType.boolean:
			enforce!ElicitationUnsupported(value.json == "true" || value.json == "false",
				"Mistyped default for " ~ field.key);
			return JSONFragment(value.json.idup);
		case AgentFormFieldType.choice:
			enforce!ElicitationUnsupported(isString, "Mistyped default for " ~ field.key);
			const choice = jsonParse!string(value.json);
			return offered(choice) ? JSONFragment(toJson(choice)) : JSONFragment.init;
		case AgentFormFieldType.choices:
			enforce!ElicitationUnsupported(first == '[', "Mistyped default for " ~ field.key);
			auto choices = jsonParse!(string[])(value.json);
			foreach (choice; choices)
				if (!offered(choice))
					return JSONFragment.init;
			return JSONFragment(toJson(choices));
	}
}

/// `url` if it is an http or https link with a host and no control characters.
/// The agents' MCP clients already refuse what a URL parser cannot read.
string checkedElicitationUrl(string url)
{
	import std.algorithm : any;
	import std.string : indexOf, indexOfAny, lastIndexOf;
	import std.uni : isControl, toLower;

	enforce!ElicitationUnsupported(!url.any!isControl, "The link contains control characters");
	const lower = url.toLower;
	const scheme = lower.startsWith("https://") ? "https://".length
		: lower.startsWith("http://") ? "http://".length : 0;
	enforce!ElicitationUnsupported(scheme != 0, "The link is not an http or https URL");
	auto authority = url[scheme .. $];
	const end = authority.indexOfAny("/?#");
	if (end >= 0)
		authority = authority[0 .. end];
	authority = authority[authority.lastIndexOf('@') + 1 .. $];
	const port = authority.startsWith("[") ? authority.indexOf(']') + 1 : authority.indexOf(':');
	const host = port >= 0 ? authority[0 .. port] : authority;
	enforce!ElicitationUnsupported(host.length != 0, "The link has no host");
	return url;
}

/// The MCP `ElicitResult` for the user's answer.
string mcpElicitResult(AgentDialogOutcome outcome)
{
	static struct Accept { string action; JSONFragment content; }
	static struct Action { string action; }
	final switch (outcome.result)
	{
		case AgentDialogResult.submitted:
			return toJson(Accept("accept", JSONFragment(outcome.content.json)));
		case AgentDialogResult.confirmed:
			return toJson(Action("accept"));
		case AgentDialogResult.declined:
			return toJson(Action("decline"));
		case AgentDialogResult.cancelled:
			return toJson(Action("cancel"));
		case AgentDialogResult.value:
			assert(false, "An elicitation has no single value");
	}
}
