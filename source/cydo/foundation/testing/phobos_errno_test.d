module cydo.foundation.testing.phobos_errno_test;

version (unittest):
version (Posix):

unittest
{
	import core.memory : GC;
	import core.stdc.errno : EBADF, ENOENT, errno;
	import core.sys.posix.fcntl : O_RDONLY, open;
	import cydo.foundation.testing.errno_scrambling_gc : withErrnoScramblingGC;
	import std.algorithm.searching : startsWith;
	import std.exception : ErrnoException, collectException;
	import std.exception : errnoEnforce;
	import std.file : FileException, getAttributes, getLinkAttributes, mkdir, readText, rmdir, tempDir;
	import std.path : buildPath;
	import std.string : toStringz;
	import std.uuid : randomUUID;

	auto directory = buildPath(tempDir(), "cydo-phobos-errno-" ~ randomUUID().toString());
	mkdir(directory);
	scope (exit) rmdir(directory);
	auto missing = buildPath(directory, "missing");
	auto missingz = missing.toStringz;

	withErrnoScramblingGC({
		errno = ENOENT;
		auto probe = new int;
		assert(errno == EBADF);
		assert(GC.addrOf(probe) == probe);

		auto readError = collectException!FileException(readText(missing));
		assert(readError !is null && readError.errno == ENOENT);

		auto attributesError = collectException!FileException(getAttributes(missing));
		assert(attributesError !is null && attributesError.errno == ENOENT);

		auto linkError = collectException!FileException(getLinkAttributes(missing));
		assert(linkError !is null && linkError.errno == ENOENT);

		auto openError = collectException!ErrnoException(
			errnoEnforce(open(missingz, O_RDONLY) >= 0, "open " ~ missing));
		assert(openError !is null && openError.errno == ENOENT);
		assert(openError.msg.startsWith("open " ~ missing));
	});
}

unittest
{
	import core.stdc.errno : ENOENT, errno;
	import std.socket : socketPair, socket_t;

	auto pair = socketPair();
	scope (exit) pair[1].close();
	assert(pair[0].handle != socket_t.init);
	pair[0].close();
	assert(pair[0].handle == socket_t.init);
	errno = ENOENT;
	destroy(pair[0]);
	assert(errno == ENOENT);
}
