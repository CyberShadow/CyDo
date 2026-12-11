module cydo.foundation.testing.ownership;

version (unittest):

import core.memory : GC;
import std.typecons : Nullable;
import std.traits : OriginalType, Unqual, isAssociativeArray, isDynamicArray,
	isFloatingPoint, isIntegral, isSomeChar, isStaticArray;

void assertDetachedSlices(T)(const ref T value, const(void)[][] forbidden...)
{
	visit(value, forbidden);
}

private void visit(T)(const ref T value, const(void)[][] forbidden)
{
	alias Type = Unqual!T;
	static if (is(Type == enum))
	{
		auto underlying = cast(OriginalType!Type) value;
		visit(underlying, forbidden);
	}
	else static if (isDynamicArray!Type)
	{
		if (value.length)
		{
			auto bytes = cast(const(void)[]) value;
			auto begin = cast(size_t) bytes.ptr;
			auto end = begin + bytes.length;
			foreach (buffer; forbidden)
			{
				auto other = cast(size_t) buffer.ptr;
				assert(!buffer.length || end <= other || begin >= other + buffer.length,
					"retained slice overlaps a forbidden buffer");
			}
			auto base = GC.addrOf(bytes.ptr);
			assert(base is null || base == bytes.ptr, "retained slice starts inside a GC allocation");
		}
		alias Element = Unqual!(typeof(value[0]));
		static if (!is(Element == void) && !isScalar!Element)
			foreach (ref element; value)
				visit(element, forbidden);
	}
	else static if (isStaticArray!Type)
	{
		static if (!isScalar!(Unqual!(typeof(value[0]))))
			foreach (ref element; value)
				visit(element, forbidden);
	}
	else static if (isAssociativeArray!Type)
		foreach (key, ref element; value)
		{
			visit(key, forbidden);
			visit(element, forbidden);
		}
	else static if (is(Type == Nullable!Payload, Payload))
	{
		if (!value.isNull)
			visit(value.get, forbidden);
	}
	else static if (is(Type == struct))
		static foreach (i; 0 .. value.tupleof.length)
			visit(value.tupleof[i], forbidden);
	else static assert(isScalar!Type,
		"unsupported ownership field " ~ Type.stringof);
}

private enum isScalar(T) = isIntegral!T || isFloatingPoint!T || isSomeChar!T || is(T == bool);

unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto buffer = "prefix and suffix".idup;
	auto owned = buffer[1 .. $].idup;
	assertDetachedSlices(owned, buffer);
	auto interior = buffer[1 .. $];
	assertThrown!AssertError(assertDetachedSlices(interior));
	auto prefix = buffer[0 .. 3];
	assertThrown!AssertError(assertDetachedSlices(prefix, buffer));

	bool[string] keys;
	keys[interior] = true;
	assertThrown!AssertError(assertDetachedSlices(keys));
	string[int] values;
	values[1] = interior;
	assertThrown!AssertError(assertDetachedSlices(values));

	struct Item { string text; }
	auto items = [Item(interior)];
	assertThrown!AssertError(assertDetachedSlices(items));

	Nullable!string optional;
	assertDetachedSlices(optional);
	optional = interior;
	assertThrown!AssertError(assertDetachedSlices(optional));
}

unittest
{
	class ObjectField {}
	union UnionField { int value; }
	struct Field(T) { T value; }

	Field!int supported;
	static assert(__traits(compiles, assertDetachedSlices(supported)));

	Field!(int*) pointer;
	Field!ObjectField object;
	Field!UnionField unionField;
	static assert(!__traits(compiles, assertDetachedSlices(pointer)));
	static assert(!__traits(compiles, assertDetachedSlices(object)));
	static assert(!__traits(compiles, assertDetachedSlices(unionField)));
}
