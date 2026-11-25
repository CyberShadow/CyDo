module cydo.auth;

bool constantTimeEquals(const(ubyte)[] a, const(ubyte)[] b)
{
	if (a.length != b.length)
		return false;

	ubyte difference;
	foreach (i, value; a)
		difference |= value ^ b[i];
	return difference == 0;
}

string randomToken()
{
	import ae.sys.osrng : genRandom;
	import std.base64 : Base64URLNoPadding;

	ubyte[32] bytes;
	genRandom(bytes[]);
	return Base64URLNoPadding.encode(bytes[]).idup;
}

unittest // Byte equality requires matching contents and lengths.
{
	const ubyte[] bytes = [0x12, 0x34, 0x56];
	const ubyte[] equal = [0x12, 0x34, 0x56];
	const ubyte[] different = [0x12, 0x34, 0x57];

	assert(constantTimeEquals(bytes, equal));
	assert(!constantTimeEquals(bytes, different));
	assert(!constantTimeEquals(bytes, equal[0 .. 2]));
	assert(!constantTimeEquals(equal[0 .. 2], bytes));
}
