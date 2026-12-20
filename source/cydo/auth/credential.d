module cydo.auth.credential;

version (unittest) import cydo.foundation.testing : TestDir;

import cydo.foundation.json : JSONName;
import std.typecons : Nullable;

private enum credentialVersion = 1;
private enum credentialKdf = "pbkdf2-hmac-sha256";
private enum passwordIterations = 600_000;
private enum saltLength = 16;
private enum keyLength = 32;

/// Versioned, salted password verifier and the epoch associated with it.
struct PasswordCredential
{
	@JSONName("version") uint version_;
	string kdf;
	uint iterations;
	string salt;
	string hash;
	string epoch;
}

string credentialPath()
{
	import cydo.foundation.platform.fs : userStateDir;
	import std.path : buildPath;

	return buildPath(userStateDir(), "password.json");
}

PasswordCredential hashPassword(const(char)[] password)
{
	import ae.sys.osrng : genRandom;
	import ae.utils.digest.pbkdf2 : pbkdf2;
	import std.base64 : Base64;
	import std.digest : LetterCase, toHexString;
	import std.exception : enforce;

	enforce(password.length != 0, "Password must not be empty.");
	ubyte[saltLength] salt;
	ubyte[16] epoch;
	genRandom(salt[]);
	genRandom(epoch[]);
	auto key = pbkdf2(cast(const(ubyte)[]) password, salt[], passwordIterations, keyLength);
	return PasswordCredential(credentialVersion, credentialKdf, passwordIterations,
		Base64.encode(salt[]).idup, Base64.encode(key).idup,
		toHexString!(LetterCase.lower)(epoch).idup);
}

bool verifyPassword(const(char)[] password, const ref PasswordCredential credential)
{
	import ae.utils.digest.pbkdf2 : pbkdf2;
	import cydo.auth : constantTimeEquals;
	import std.base64 : Base64;

	auto key = pbkdf2(cast(const(ubyte)[]) password, Base64.decode(credential.salt),
		credential.iterations, keyLength);
	return constantTimeEquals(key, Base64.decode(credential.hash));
}

Nullable!PasswordCredential loadCredential(string path = credentialPath())
{
	import cydo.foundation.json : jsonParse;
	version (Windows) import cydo.foundation.platform.fs : isMissingPathError;
	else import core.stdc.errno : ENOENT;
	import std.algorithm : all;
	import std.ascii : isHexDigit;
	import std.base64 : Base64;
	import std.exception : enforce;
	import std.file : FileException, readText;

	string source;
	try
		source = readText(path);
	catch (FileException e)
	{
		version (Windows) bool missing = isMissingPathError(e.errno);
		else bool missing = e.errno == ENOENT;
		if (missing)
			return typeof(return).init;
		throw e;
	}

	auto file = jsonParse!PasswordCredential(source);
	enforce(file.version_ == credentialVersion, "Unsupported password credential version.");
	enforce(file.kdf == credentialKdf, "Unsupported password credential KDF.");
	enforce(file.iterations > 0
		&& Base64.decode(file.salt).length == saltLength
		&& Base64.decode(file.hash).length == keyLength
		&& file.epoch.length == 32 && file.epoch.all!isHexDigit,
		"Invalid password credential parameters.");
	return typeof(return)(file);
}

void saveCredential(const ref PasswordCredential credential, string path = credentialPath())
{
	import cydo.foundation.json : toJson;
	import cydo.foundation.platform.fs : writePrivateFileAtomically;

	writePrivateFileAtomically(path, toJson(credential), "password");
}

unittest // A password verifier accepts only the original password.
{
	auto credential = hashPassword("correct horse battery staple");
	assert(verifyPassword("correct horse battery staple", credential));
	assert(!verifyPassword("wrong password", credential));
	assert(!verifyPassword("", credential));
}

unittest // Hashing the same password creates a fresh salt and epoch.
{
	auto first = hashPassword("test password");
	auto second = hashPassword("test password");
	assert(first.salt != second.salt);
	assert(first.epoch != second.epoch);
}

version (Posix) unittest // A saved credential is private and round-trips unchanged.
{
	import std.conv : octal;
	import std.file : getAttributes, mkdir, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("auth");
	auto directory = scratch.path;
	auto path = buildPath(directory, "password.json");

	auto credential = hashPassword("test password");
	saveCredential(credential, path);
	assert((getAttributes(path) & octal!7777) == octal!600);
	assert(loadCredential(path).get == credential);
}

unittest // Loading distinguishes a missing credential from an invalid file.
{
	import cydo.foundation.json : toJson;
	import std.exception : assertThrown;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("auth");
	auto directory = scratch.path;
	auto path = buildPath(directory, "password.json");

	assert(loadCredential(path).isNull);
	write(path, "{");
	assertThrown(loadCredential(path));

	auto credential = hashPassword("test password");
	auto unknownVersion = credential;
	unknownVersion.version_ = 2;
	write(path, toJson(unknownVersion));
	assertThrown(loadCredential(path));

	auto unknownKdf = credential;
	unknownKdf.kdf = "md5";
	write(path, toJson(unknownKdf));
	assertThrown(loadCredential(path));
}
