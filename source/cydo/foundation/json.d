/// Strings and fragments retained by a parse own their bytes.
/// Import ae JSON parsing only here, as specified by layers.txt.
module cydo.foundation.json;

public import ae.utils.json : JSONName,
	JSONOptional, JSONPartial, JSONRequired, toJson;
public import ae.utils.serialization.json : JsonOptions, jsonCustomDeserializer, encodeJson = toJson;
public import ae.utils.serialization.serialization : SerializerOptions,
	getSerializedName, isProtocolArray, isProtocolBoolean, isProtocolField,
	isProtocolMap, isProtocolNull, isProtocolNumeric, isProtocolString;
public import ae.utils.serialization.store : SerializedObject;

private struct OwnedJsonTypes
{
	import ae.utils.json : JSONExtrasOf, JSONFragmentOf;
	import ae.utils.serialization.json : AeJsonParser = JsonParser;

	alias Fragment = JSONFragmentOf!(const char);
	alias Extras = JSONExtrasOf!(const char);
	alias Parser = AeJsonParser!(const char);
}

alias JSONFragment = OwnedJsonTypes.Fragment;
alias JSONExtras = OwnedJsonTypes.Extras;
alias JsonParser = OwnedJsonTypes.Parser;

template jsonParse(T)
{
	T jsonParse(const(char)[] input)
	{
		import ae.utils.json : parse = jsonParse;
		return parse!T(input);
	}
}

void jsonParse(T)(const(char)[] input, ref T result)
{
	import ae.utils.json : parse = jsonParse;
	parse(input, result);
}

unittest
{
	import core.memory : GC;
	import ae.utils.json : JSONExtrasOf, JSONFragmentOf;

	static assert(is(JSONFragment == JSONFragmentOf!(const char)));
	static assert(is(JSONExtras == JSONExtrasOf!(const char)));

	struct Payload
	{
		string label;
		string[string] mapping;
		JSONFragment raw;
		JSONExtras extras;
	}

	auto input = `{"label":"small","mapping":{"key":"value"},"raw":[true],"extra":42}`.idup;
	auto sourceBlock = GC.addrOf(input.ptr);
	assert(sourceBlock !is null);
	auto payload = input.jsonParse!Payload;
	assert(payload.label == "small" && GC.addrOf(payload.label.ptr) !is sourceBlock);
	foreach (key, value; payload.mapping)
	{
		assert(key == "key" && value == "value");
		assert(GC.addrOf(key.ptr) !is sourceBlock);
		assert(GC.addrOf(value.ptr) !is sourceBlock);
	}
	assert(payload.mapping.length == 1);
	foreach (key, value; payload.extras)
	{
		assert(key == "extra" && value.json == "42");
		assert(GC.addrOf(key.ptr) !is sourceBlock);
		assert(GC.addrOf(value.json.ptr) !is sourceBlock);
	}
	assert(payload.extras.length == 1);
	assert(payload.raw.json == "[true]" && GC.addrOf(payload.raw.json.ptr) !is sourceBlock);

	auto tree = jsonParse!(SerializedObject!())(input);
	auto label = tree.deserializeTo!Payload.label;
	assert(label == "small" && GC.addrOf(label.ptr) !is sourceBlock);

	Payload byRef;
	jsonParse(input, byRef);
	assert(byRef.label == "small" && GC.addrOf(byRef.label.ptr) !is sourceBlock);

	auto empty = jsonParse!string("\"\"");
	assert(empty !is null && empty.length == 0);
}
