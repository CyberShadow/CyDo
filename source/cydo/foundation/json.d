/// Strings and fragments retained by jsonParse own their bytes.
/// Import ae JSON parsing only here, as specified by layers.txt.
module cydo.foundation.json;

public import ae.utils.json : JSONName,
	JSONOptional, JSONPartial, JSONRequired, toJson;
public import ae.utils.serialization.json : JsonOptions, jsonCustomDeserializer, encodeJson = toJson;
public import ae.utils.serialization.serialization : SerializerOptions,
	getSerializedName, isProtocolArray, isProtocolBoolean, isProtocolField,
	isProtocolMap, isProtocolNull, isProtocolNumeric, isProtocolString;
public import ae.utils.serialization.json_slice : JsonKind;
public import ae.utils.serialization.store : SerializedObject;

private struct OwnedJsonTypes
{
	import ae.utils.json : JSONExtrasOf, JSONFragmentOf;
	import ae.utils.serialization.json : AeJsonParser = JsonParser;
	import ae.utils.serialization.json_slice : AeJsonSlice = JsonSlice, AeJsonSliceReader = JsonSliceReader;

	alias Fragment = JSONFragmentOf!(const char);
	alias Extras = JSONExtrasOf!(const char);
	alias Parser = AeJsonParser!(const char);
	alias View = AeJsonSlice!(const char);
	alias Reader = AeJsonSliceReader!(const char);
}

alias JSONFragment = OwnedJsonTypes.Fragment;
alias JSONExtras = OwnedJsonTypes.Extras;
alias JsonParser = OwnedJsonTypes.Parser;

/// Single-pass reader over const input. Walked objects require a matching
/// closer. Iteration scans keys for termination, and key getters validate
/// escapes when decoding escaped keys. Unescaped key getters leave control
/// characters unchecked.
alias JsonReader = OwnedJsonTypes.Reader;
alias JsonReaderValue = JsonReader.Value;

/// Lazy, const-only view of a JSON value.
/// Obtain a root view through `jsonView` or retain a reader value with
/// `storable`. Construction checks only the value
/// start; navigation and getters validate traversed tokens lazily while
/// leaving skipped strings, skipped container inner grammar, UTF validity,
/// and trailing data unchecked (see `ae.utils.serialization.json_slice`).
struct JsonView
{
	private OwnedJsonTypes.View slice;

	private this(OwnedJsonTypes.View slice)
	{
		this.slice = slice;
	}

	@disable bool opEquals(ref const JsonView other) const { assert(false); }

	@property JsonKind type() { return slice.type; }
	@property const(char)[] raw() { return slice.raw; }
	@property auto chars() { return slice.chars; }

	T get(T)()
	if (__traits(compiles, slice.get!T()))
	{
		return slice.get!T();
	}

	JsonView opIndex(const(char)[] key) { return JsonView(slice[key]); }
	JsonView opIndex(size_t index) { return JsonView(slice[index]); }

	int opApply(scope int delegate(JsonView key, JsonView value) visit)
	{
		return slice.opApply((k, v) => visit(JsonView(k), JsonView(v)));
	}

	int opApply(scope int delegate(JsonView value) visit)
	{
		return slice.opApply((v) => visit(JsonView(v)));
	}
}

/// Construct a lazy, const-only view over a JSON value.
/// Validation is lazy on traversal and value reads; see
/// `ae.utils.serialization.json_slice` for exact checking and borrowing rules.
JsonView jsonView(const(char)[] input)
{
	return JsonView(OwnedJsonTypes.View(input));
}

/// Keep a view for later while the input remains alive and unchanged.
/// The reader value stays unconsumed.
JsonView storable(ref JsonReaderValue value)
{
	return JsonView(value.slice);
}

template jsonParse(T)
{
	T jsonParse(const(char)[] input)
	{
		import ae.utils.json : parse = jsonParse;
		input = input.idup;
		return parse!T(input);
	}
}

void jsonParse(T)(const(char)[] input, ref T result)
{
	import ae.utils.json : parse = jsonParse;
	input = input.idup;
	parse(input, result);
}

unittest
{
	import core.memory : GC;
	import ae.utils.json : JSONExtrasOf, JSONFragmentOf;
	import ae.utils.serialization.json_slice : JsonSlice;

	static assert(is(JSONFragment == JSONFragmentOf!(const char)));
	static assert(is(JSONExtras == JSONExtrasOf!(const char)));
	static assert(is(typeof(JsonView.init.slice) == JsonSlice!(const char)));
	static assert(!__traits(compiles, JsonView("{}")));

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

	auto view = jsonView(input);
	assert(view["label"].type == JsonKind.string);
	auto viewLabel = view["label"].get!string;
	assert(viewLabel == "small");
	assert(GC.addrOf(viewLabel.ptr) !is sourceBlock);
	assert(viewLabel.ptr < input.ptr || viewLabel.ptr >= input.ptr + input.length);

	enum escapedDoc = `{"a":"hello\nworld","nested":[1,{"k":"\u0061"}]}`;
	auto beforeAlloc = GC.stats().allocatedInCurrentThread;
	auto lazyView = jsonView(escapedDoc);
	assert(lazyView["a"].type == JsonKind.string);
	assert(GC.stats().allocatedInCurrentThread == beforeAlloc);
}
