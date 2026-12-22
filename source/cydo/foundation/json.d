/// Decoded strings own their bytes. JSONFragment and JSONExtras borrow from
/// the parse input, which must stay alive and unchanged while they are used.
/// Retain JSON as OwnedJSONFragment or OwnedJSONExtras when it outlives that input.
/// Reparse owned fragments with jsonParse!T(fragment.json) to keep decoded
/// strings independent of the fragment's storage.
/// Import ae JSON parsing only here, as specified by layers.txt.
module cydo.foundation.json;

public import ae.utils.json : JSONName,
	JSONOptional, JSONPartial, JSONRequired;
public import ae.utils.serialization.json : jsonCustomDeserializer;
public import ae.utils.serialization.serialization : getSerializedName, isProtocolArray, isProtocolBoolean, isProtocolField,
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
	alias OwnedFragment = JSONFragmentOf!(immutable char);
	alias OwnedExtras = JSONExtrasOf!(immutable char);
	alias Parser = AeJsonParser!(const char);
	alias View = AeJsonSlice!(const char);
	alias Reader = AeJsonSliceReader!(const char);
}

alias JSONFragment = OwnedJsonTypes.Fragment;
alias JSONExtras = OwnedJsonTypes.Extras;
alias OwnedJSONFragment = OwnedJsonTypes.OwnedFragment;
alias OwnedJSONExtras = OwnedJsonTypes.OwnedExtras;

/// Whether the type can structurally rule out retained borrowed character slices.
enum isOwnedJson(T) = ownedJsonImpl!T;

private template ownedJsonImpl(T, Seen...)
{
	import std.meta : allSatisfy, staticIndexOf;
	import std.traits : OriginalType, Unqual, isBasicType, isSomeChar;
	import std.typecons : Nullable;

	alias U = Unqual!T;
	static if (is(U == Nullable!Element, Element))
		enum ownedJsonImpl = ownedJsonImpl!(Element, Seen);
	else static if (is(U Element == Element[]) || is(U Element == Element[N], size_t N))
		enum ownedJsonImpl = isSomeChar!Element ? is(Element == immutable) : ownedJsonImpl!(Element, Seen);
	else static if (is(U Value == Value[Key], Key))
		enum ownedJsonImpl = ownedJsonImpl!(Key, Seen) && ownedJsonImpl!(Value, Seen);
	else static if (is(U == struct))
	{
		static if (staticIndexOf!(U, Seen) >= 0)
			enum ownedJsonImpl = true;
		else
		{
			enum fieldIsOwned(Field) = ownedJsonImpl!(Field, Seen, U);
			enum ownedJsonImpl = allSatisfy!(fieldIsOwned, typeof(U.tupleof));
		}
	}
	else static if (is(U == enum))
		enum ownedJsonImpl = ownedJsonImpl!(OriginalType!U, Seen);
	else
		enum ownedJsonImpl = isBasicType!U;
}
alias JsonParser = OwnedJsonTypes.Parser;

/// Copy raw JSON at a storage boundary.
OwnedJSONFragment ownJson(JSONFragment fragment)
{
	return OwnedJSONFragment(fragment.json.idup);
}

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

/// Serialize a value. A null string is written as `""`, wherever it occurs.
/// Use `Nullable!string` for a string that must be written as `null`.
string toJson(T)(auto ref T value)
{
	import ae.utils.serialization.json : encode = toJson, JsonOptions;
	import ae.utils.serialization.serialization : SerializerOptions;
	enum options = SerializerOptions(nullStringHandling: SerializerOptions.NullHandling.asEmpty);
	return encode!(JsonOptions.init, options)(value);
}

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
		assert(value.json.ptr >= input.ptr && value.json.ptr + value.json.length <= input.ptr + input.length);
	}
	assert(payload.extras.length == 1);
	assert(payload.raw.json == "[true]");
	assert(payload.raw.json.ptr >= input.ptr &&
		payload.raw.json.ptr + payload.raw.json.length <= input.ptr + input.length);

	auto tree = jsonParse!(SerializedObject!())(input);
	auto label = tree.deserializeTo!Payload.label;
	assert(label == "small" && GC.addrOf(label.ptr) !is sourceBlock);

	Payload byRef;
	jsonParse(input, byRef);
	assert(byRef.label == "small" && GC.addrOf(byRef.label.ptr) !is sourceBlock);
	assert(byRef.raw.json is payload.raw.json);
	assert(byRef.extras["extra"].json is payload.extras["extra"].json);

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

@("Explicitly owned JSON copies at const ingress and preserves raw JSON")
unittest
{
	import core.memory : GC;
	import std.typecons : Nullable;
	import ae.utils.serialization.serialization : deserializer;

	struct OwnedPayload
	{
		string label;
		OwnedJSONFragment raw;
		OwnedJSONExtras extras;
	}

	class Reference {}
	struct NestedBorrowed { Nullable!(JSONFragment[2])[] fragments; }
	struct NestedOwned { Nullable!(OwnedJSONFragment[2])[] fragments; }
	struct RecursiveOwned { RecursiveOwned[] children; string label; }
	struct RecursiveBorrowed { RecursiveBorrowed[] children; JSONFragment raw; }
	static assert(isOwnedJson!OwnedPayload && isOwnedJson!NestedOwned);
	static assert(isOwnedJson!RecursiveOwned && !isOwnedJson!RecursiveBorrowed);
	static assert(isOwnedJson!(OwnedJSONFragment[string]));
	static assert(!isOwnedJson!NestedBorrowed && !isOwnedJson!JSONExtras);
	static assert(!isOwnedJson!(string[const(char)[]]) && !isOwnedJson!(JSONFragment[string]));
	static assert(!isOwnedJson!(const(char)[2]) && !isOwnedJson!(char[]));
	static assert(!isOwnedJson!Reference && !isOwnedJson!(void delegate()));

	const(char)[] input = `{"label":"small","raw":{ "value" : "inner" },"extra":[ true, false ]}`.dup;
	auto sourceBlock = GC.addrOf(input.ptr);
	auto owned = jsonParse!OwnedPayload(input);
	assert(sourceBlock !is null);
	assert(owned.label == "small" && GC.addrOf(owned.label.ptr) is owned.label.ptr
		&& owned.label.ptr !is sourceBlock);
	assert(owned.raw.json == `{ "value" : "inner" }` && GC.addrOf(owned.raw.json.ptr) is owned.raw.json.ptr
		&& owned.raw.json.ptr !is sourceBlock);
	assert(owned.extras["extra"].json == `[ true, false ]`);
	auto extra = owned.extras["extra"].json;
	assert(GC.addrOf(extra.ptr) is extra.ptr && extra.ptr !is sourceBlock);
	auto key = owned.extras.keys[0];
	assert(GC.addrOf(key.ptr) is key.ptr && key.ptr !is sourceBlock);
	assert(toJson(owned) == input);
	assert(toJson(owned.raw) == owned.raw.json);
	auto copiedFragment = ownJson(JSONFragment(input));
	assert(copiedFragment.json == input && GC.addrOf(copiedFragment.json.ptr) is copiedFragment.json.ptr
		&& copiedFragment.json.ptr !is sourceBlock);
	assert(ownJson(JSONFragment.init).json is null);
	assert(toJson(jsonParse!OwnedJSONFragment("null")) == "null");
	assert(toJson(jsonParse!OwnedJSONFragment(`""`)) == `""`);

	struct Inner { string value; }
	auto copied = jsonParse!Inner(owned.raw.json);
	Inner borrowed;
	owned.raw.read(deserializer(&borrowed));
	assert(copied.value == "inner" && copied == borrowed);
	assert(GC.addrOf(copied.value.ptr) is copied.value.ptr && copied.value.ptr !is owned.raw.json.ptr);
	assert(GC.addrOf(borrowed.value.ptr) is GC.addrOf(owned.raw.json.ptr));

	struct Optional { @JSONOptional OwnedJSONFragment raw; }
	assert(jsonParse!Optional("{}").raw.json is null);
	assert(jsonParse!Optional(`{"raw":null}`).raw.json == "null");
	assert(jsonParse!Optional(`{"raw":""}`).raw.json == `""`);
	assert(jsonParse!string(`""`) !is null);
}

unittest
{
	import std.typecons : Nullable;

	struct Value
	{
		string text;
		@JSONOptional string optional;
		Nullable!string absent;
		Nullable!string engaged;
		JSONFragment fragment;
		SerializedObject!() tree;
		string[] list;
		string[string] map;
	}
	auto value = Value(engaged: Nullable!string(cast(string) null), fragment: JSONFragment(`{"a":null}`),
		tree: `{"b":[null]}`.jsonParse!(SerializedObject!()), list: [null], map: ["k": null]);
	assert(toJson(value) == `{"text":"","absent":null,"engaged":"","fragment":{"a":null},`
		~ `"tree":{"b":[null]},"list":[""],"map":{"k":""}}`);
	assert(toJson(cast(string) null) == `""`);
}
