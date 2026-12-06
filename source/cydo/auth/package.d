module cydo.auth;

enum defaultLifetimeSeconds = 7 * 24 * 60 * 60;
enum touchIntervalSeconds = 60 * 60;
enum maxLifetimeDays = 400;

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

package(cydo) string tokenHash(string token)
{
	import std.digest : LetterCase, toHexString;
	import std.digest.sha : sha256Of;

	return toHexString!(LetterCase.lower)(sha256Of(token)).idup;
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
