module cydo.foundation.json_visibility_test;

version (unittest):

import wrapper = cydo.foundation.json;

unittest
{
	static assert(is(wrapper.JSONFragment));
	static assert(is(wrapper.JSONExtras));
	static assert(is(wrapper.JsonParser));
	static assert(!__traits(compiles, wrapper.JSONFragmentOf!(immutable char)));
	static assert(!__traits(compiles, wrapper.JSONExtrasOf!(immutable char)));
	static assert(!__traits(compiles, wrapper.AeJsonParser!(immutable char)));
	static assert(!__traits(compiles, wrapper.OwnedJsonTypes.JSONFragmentOf!(immutable char)));
	static assert(!__traits(compiles, wrapper.OwnedJsonTypes.JSONExtrasOf!(immutable char)));
	static assert(!__traits(compiles, wrapper.OwnedJsonTypes.AeJsonParser!(immutable char)));
	static assert(!__traits(compiles, wrapper.JsonParser!(immutable char)));
}
