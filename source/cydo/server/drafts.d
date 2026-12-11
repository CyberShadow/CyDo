module cydo.server.drafts;

import std.exception : enforce;

import ae.utils.json : JSONFragment, jsonParse;

// The pinned decoder supplies defaults for omitted struct fields.
package(cydo.server) T parsePromptDraft(T)(JSONFragment draft)
{
	import ae.utils.serialization.serialization : getSerializedName;
	import std.json : JSONOptions, JSONType, JSONValue, parseJSON;
	import std.traits : FieldNameTuple;

	static void enforceShape(Shape)(ref const JSONValue value)
	{
		static if (is(Shape == string))
			enforce(value.type == JSONType.string, "Expected a string in prompt draft");
		else static if (is(Shape == bool))
			enforce(value.type == JSONType.true_ || value.type == JSONType.false_,
				"Expected a boolean in prompt draft");
		else static if (is(Shape == Element[], Element))
		{
			enforce(value.type == JSONType.array, "Expected an array in prompt draft");
			foreach (ref const element; value.array)
				enforceShape!Element(element);
		}
		else static if (is(Shape == struct))
		{
			enforce(value.type == JSONType.object, "Expected an object in prompt draft");
			auto fields = value.objectNoRef;
			foreach (field; FieldNameTuple!Shape)
			{
				enum name = getSerializedName!(Shape, field);
				auto member = name in fields;
				enforce(member !is null, "Missing prompt draft member: " ~ name);
				enforceShape!(typeof(__traits(getMember, Shape.init, field)))(*member);
			}
			enforce(value.orderedObject.length == FieldNameTuple!Shape.length,
				"Unexpected or duplicate member in prompt draft");
		}
		else
			static assert(false, "Unsupported prompt draft type: " ~ Shape.stringof);
	}

	auto value = parseJSON(draft.json, JSONOptions.strictParsing | JSONOptions.preserveObjectOrder);
	enforceShape!T(value);
	return jsonParse!T(draft.json);
}

version (unittest)
{
	import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

	package(cydo.server) final class DraftTestLogger : Logger
	{
		string[] writes;
		string[] warnings;
		string[] connections;

		this()
		{
			super(LogLevel.all);
		}

		override protected void writeLogMsg(ref LogEntry entry) @safe
		{
			import std.algorithm : startsWith;

			if (entry.logLevel == LogLevel.info && entry.msg.startsWith("draft-write "))
				writes ~= entry.msg.idup;
			if (entry.logLevel == LogLevel.warning && entry.msg.startsWith("draft-writeback "))
				warnings ~= entry.msg.idup;
			if (entry.logLevel == LogLevel.info && entry.msg.startsWith("draft-connection "))
				connections ~= entry.msg.idup;
		}
	}
}
