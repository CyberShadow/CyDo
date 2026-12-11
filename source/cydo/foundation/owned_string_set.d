module cydo.foundation.owned_string_set;

/// Copy a string without changing the distinction between empty and null.
string ownedString(string value)
{
	return value.length ? value.idup : value is null ? null : "";
}

/// A set that owns the backing allocation of every key.
struct OwnedStringSet
{
	// Word-sized values avoid stale pointers in scanned AA entry padding.
	// See the Claude prompt UUID verdict fix (359314020).
	private size_t[string] keys;

	bool opBinaryRight(string op : "in")(string key) const
	{
		return (key in keys) !is null;
	}

	void insert(string key)
	{
		if (key !in keys)
			keys[ownedString(key)] = 0;
	}

	string insertNew(string key)
	{
		assert(key !in keys);
		auto owned = ownedString(key);
		keys[owned] = 0;
		return owned;
	}

	size_t length() const
	{
		return keys.length;
	}
}

@("OwnedStringSet stores a detached key and reuses it on repeated insertion")
unittest
{
	import core.memory : GC;
	import cydo.foundation.testing.ownership : assertDetachedSlices;

	auto buffer = "xxretained-keyzz".idup;
	auto key = buffer[2 .. $ - 2];
	OwnedStringSet set;
	set.insert(key);
	assert(key in set && set.length == 1);
	assertDetachedSlices(set, buffer);

	auto allocated = GC.allocatedInCurrentThread();
	set.insert(key);
	assert(GC.allocatedInCurrentThread() == allocated);
	assert(key in set && set.length == 1);
}

@("OwnedStringSet returns the detached key from insertNew")
unittest
{
	auto buffer = "xxretained-keyzz".idup;
	auto key = buffer[2 .. $ - 2];
	OwnedStringSet set;
	auto owned = set.insertNew(key);
	assert(owned == key && owned.ptr !is key.ptr);
	assert(set.keys.keys[0].ptr is owned.ptr);

	OwnedStringSet emptyKeys;
	auto empty = emptyKeys.insertNew(buffer[2 .. 2]);
	assert(empty.length == 0 && empty !is null);
	assert(ownedString(null) is null);
}

@("OwnedStringSet rejects insertNew for an existing key")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	OwnedStringSet set;
	set.insert("retained-key");
	assertThrown!AssertError(set.insertNew("retained-key"));
}
