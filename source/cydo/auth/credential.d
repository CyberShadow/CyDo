module cydo.auth.credential;

import ae.utils.json : JSONName;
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
	import ae.sys.paths : getDataDir;
	import std.path : buildPath;

	return buildPath(getDataDir("cydo"), "password.json");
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
	import ae.utils.json : jsonParse;
	import core.stdc.errno : ENOENT;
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
		if (e.errno == ENOENT)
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
	import ae.utils.json : toJson;
	import core.sys.posix.stdlib : mkstemp;
	import core.sys.posix.sys.stat : fchmod;
	import core.sys.posix.unistd : fsync;
	import core.stdc.stdio : fclose, fflush, fwrite;
	import core.sys.posix.stdio : fdopen;
	import std.conv : octal;
	import std.exception : errnoEnforce;
	import std.file : mkdirRecurse, remove, rename;
	import std.path : dirName;

	auto contents = toJson(credential);
	mkdirRecurse(dirName(path));
	auto temporary = (path ~ ".XXXXXX\0").dup;
	auto fd = mkstemp(temporary.ptr);
	errnoEnforce(fd >= 0, "Create temporary password file");
	auto temporaryPath = temporary[0 .. $ - 1].idup;
	scope (failure) remove(temporaryPath);

	auto stream = fdopen(fd, "wb");
	if (stream is null)
	{
		import core.stdc.errno : errno;
		import core.sys.posix.unistd : close;
		auto error = errno;
		close(fd);
		errno = error;
		errnoEnforce(false, "Open temporary password file");
	}
	scope (exit) if (stream !is null) fclose(stream);
	errnoEnforce(fchmod(fd, octal!600) == 0, "Set password file permissions");
	errnoEnforce(fwrite(contents.ptr, 1, contents.length, stream) == contents.length,
		"Write password file");
	errnoEnforce(fflush(stream) == 0, "Flush password file");
	errnoEnforce(fsync(fd) == 0, "Sync password file");
	auto closeResult = fclose(stream);
	stream = null;
	errnoEnforce(closeResult == 0, "Close password file");
	rename(temporaryPath, path);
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

unittest // A saved credential is private and round-trips unchanged.
{
	import std.conv : octal;
	import std.file : getAttributes, mkdir, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto directory = buildPath(tempDir(), "cydo-credential-" ~ randomUUID().toString());
	mkdir(directory);
	scope (exit) rmdirRecurse(directory);
	auto path = buildPath(directory, "password.json");

	auto credential = hashPassword("test password");
	saveCredential(credential, path);
	assert((getAttributes(path) & octal!7777) == octal!600);
	assert(loadCredential(path).get == credential);
}

unittest // Loading distinguishes a missing credential from an invalid file.
{
	import ae.utils.json : toJson;
	import std.exception : assertThrown;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto directory = buildPath(tempDir(), "cydo-credential-" ~ randomUUID().toString());
	mkdir(directory);
	scope (exit) rmdirRecurse(directory);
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
