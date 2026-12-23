/// Write the generated TypeScript protocol and sample messages serialized by
/// the backend, for tsc to check against each other.
import std.array : join;
import std.conv : to;
import std.file : write;
import std.json : JSONOptions, parseJSON;
import std.path : buildPath;
import std.traits : EnumMembers, FieldNameTuple, Fields, Unqual;
import std.typecons : Nullable;

import cydo.foundation.json : JSONExtras, JSONFragment, JSONName, JSONOptional, toJson;
import cydo.protocol;
import cydo.protocol.typescript : EmittedEnums, EmittedStructs, fieldTypeName, hasUDA, protocolTypeScriptModule;

/// JSON values for a fragment, by its TypeScript type. A new @TSType text needs an entry here.
string[] fragmentSamples(string type)()
{
	static if (type == "unknown" || type == "Record<string, unknown>")
		return [`{"sample":1}`];
	else static if (type == "RetryCommandInput & Record<string, unknown>")
		return [`{"command":"pwd","timeout":1}`, `{"sample":1}`];
	else static if (type == "null")
		return ["null"];
	else static if (type == "number")
		return ["1"];
	else static if (type == "number | null")
		return ["1", "null"];
	else static if (type == "string | number | boolean | string[]")
		return [`"sample"`, "1", "true", `["sample"]`];
	else static if (type == "Record<string, string | number | boolean | string[]>")
		return [`{"sample":"sample","number":1,"boolean":true,"list":["sample"]}`, "{}"];
	else static if (type == "Record<string, string | boolean | string[] | null>")
		return [`{"sample":"sample","boolean":true,"list":["sample"],"cleared":null}`, "{}"];
	else static if (type == "HookInfo[] | string")
		return [toJson([sample!HookInfo(true), sample!HookInfo(false)]), `"sample"`];
	else static if (type == "SessionStatusEvent | null")
		return [toJson(sample!SessionStatusEvent(true)), "null"];
	else static if (type == "AgnosticEvent")
		return [toJson(sample!SessionInitEvent(true)), toJson(sample!StopHookSummary(true))];
	else static if (type == "AskData")
		return [toJson(sample!AskData(true)), toJson(sample!AskData(false))];
	else static if (type == "QuestionEventRef")
		return [toJson(sample!QuestionEventRef(true))];
	else static if (type == "DraftSaveTrigger")
		return [wireValue(DraftSaveTrigger.init)];
	else static if (type == "DraftOperation")
		return [wireValue(DraftOperation.returned)];
	else
		static assert(false, "Add samples for the TypeScript type " ~ type);
}

/// An empty sample has null strings and Nullables and omits optional fields.
/// A full one sets every field.
T sample(T)(bool full)
{
	static if (is(T == string))
		return full ? "sample" : null;
	else static if (is(T == bool))
		return full;
	else static if (is(T == enum))
		return T.init;
	else static if (__traits(isFloating, T))
		return 0.5;
	else static if (__traits(isIntegral, T))
		return 1;
	else static if (is(T == Nullable!U, U))
		return full ? T(sample!U(true)) : T.init;
	else static if (is(T == V[string], V))
		return full ? ["full": sample!V(true), "empty": sample!V(false)] : ["empty": sample!V(false)];
	else static if (is(T == E[], E))
	{
		auto empty = sample!(Unqual!E)(false);
		return cast(T) (full ? [sample!(Unqual!E)(true), empty] : [empty]);
	}
	else static if (is(T == JSONFragment))
		return JSONFragment(fragmentSamples!"unknown"[0]);
	else static if (is(T == JSONExtras))
		return full ? T(["sample": JSONFragment("1")]) : T.init;
	else static if (is(T == AskExtraFields))
		return T.from(["sample": 1]);
	else static if (is(T == TaskPromptPreview))
		return TaskPromptPreview.rendered(sample!string(full));
	else
	{
		T value;
		static foreach (i, F; Fields!T)
		{{
			enum optional = hasUDA!(T.tupleof[i], JSONOptional);
			// The generator emits a defaulted `type` as a literal type.
			static if (!(FieldNameTuple!T[i] == "type" && is(F == string) && T.init.tupleof[i].length))
				if (full || !optional)
				{
					static if (is(F == JSONFragment))
						value.tupleof[i] = JSONFragment(fragmentSamples!(fieldTypeName!(F, T.tupleof[i]))[0]);
					else static if (is(F == enum) && optional)
						// The default is omitted, and excluded from the generated type.
						value.tupleof[i] = EnumMembers!F[EnumMembers!F[0] == T.init.tupleof[i] ? 1 : 0];
					else
						value.tupleof[i] = sample!F(full);
				}
		}}
		return value;
	}
}

/// TaskPromptRendered with a text that can be null, which its D type cannot.
struct NullableTextPromptRendered
{
	@JSONName("outcome") string type = "rendered";
	Nullable!string text;
}

string wireValue(E)(E member)
{
	// The backend writes DraftOperation as its backing string.
	static if (is(E == DraftOperation))
		return toJson(cast(string) member);
	else
		return toJson(member);
}

string declaration(string name, string type, string json)
{
	// One property per line keeps tsc's code frames readable.
	return "export const " ~ name ~ ": " ~ type ~ " = "
		~ parseJSON(json).toPrettyString(JSONOptions.doNotEscapeSlashes) ~ ";\n";
}

string structSamples(S)()
{
	enum type = "Wire." ~ S.stringof;
	auto full = sample!S(true);
	// Required also catches a field missing from the full sample.
	auto result = declaration(S.stringof ~ "_empty", type, toJson(sample!S(false)))
		~ declaration(S.stringof ~ "_full", "Required<" ~ type ~ ">", toJson(full));
	static foreach (i, F; Fields!S)
		static if (is(F == JSONFragment))
			foreach (n, json; fragmentSamples!(fieldTypeName!(F, S.tupleof[i]))[1 .. $])
			{
				auto variant = full;
				variant.tupleof[i] = JSONFragment(json);
				result ~= declaration(S.stringof ~ "_" ~ FieldNameTuple!S[i] ~ "_alternative" ~ n.to!string, type, toJson(variant));
			}
	return result;
}

string samples()
{
	string result = "import type * as Wire from \"./protocol\";\n";

	// An object keyed by the wire values must have exactly the members of the union.
	static foreach (E; EmittedEnums)
	{{
		string[] members;
		foreach (member; [EnumMembers!E])
			members ~= wireValue(member) ~ ": true";
		result ~= declaration(E.stringof ~ "_members", "Record<Wire." ~ E.stringof ~ ", true>",
			"{" ~ members.join(",") ~ "}");
	}}

	static foreach (S; EmittedStructs)
		result ~= structSamples!S();

	result ~= declaration("TaskPromptPreview_variants", "Wire.TaskPromptPreview[]", toJson([
		TaskPromptPreview.init,
		TaskPromptPreview.rendered(null),
		TaskPromptPreview.rendered("sample"),
		TaskPromptPreview.refused(),
		TaskPromptPreview.diagnostic(null),
		TaskPromptPreview.diagnostic("sample"),
	]));

	// Negative control: tsc must reject a null where the type says string. The
	// same struct with a text must pass, so the null is the only reason. The
	// directive covers only the next line.
	result ~= declaration("nullable_text_string", "Wire.TaskPromptRendered",
		toJson(NullableTextPromptRendered(text: Nullable!string("sample"))));
	return result ~ "// @ts-expect-error\nexport const nullable_text_null: Wire.TaskPromptRendered = "
		~ toJson(NullableTextPromptRendered.init) ~ ";\n";
}

void main(string[] args)
{
	assert(args.length == 2, "usage: protocol-conformance OUTPUT_DIRECTORY");
	write(buildPath(args[1], "protocol.ts"), protocolTypeScriptModule);
	write(buildPath(args[1], "samples.ts"), samples());
}
