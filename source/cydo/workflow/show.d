module cydo.workflow.show;

version (unittest) import cydo.foundation.testing : TestDir;

version (unittest)
{
	import std.exception : errnoEnforce;
	import std.format : format;
	import std.string : toStringz;
}

import std.exception : enforce;
import std.path : isAbsolute;
import std.typecons : Nullable;
import std.utf : validate, UTFException;

import cydo.foundation.json : isOwnedJson, jsonParse, toJson;
import cydo.foundation.media_type : mediaTypeOf;
import cydo.foundation.platform.directory : DirectoryChildKind, readFileOrDirectory,
	validateContentReadPaths;
import ae.utils.promise : Promise;
import cydo.protocol : DirectoryEntry, DirectoryEntryKind, DirectoryListing;
import cydo.runtime.launch.sandbox : cydoBinaryPath;
import cydo.workflow.sessions.task_runner : SandboxedCommandResult;

enum size_t showMaxBytes = 16 * 1024 * 1024;

enum ShownEntryKind { file, directory }

struct ShownEntry
{
	ShownEntryKind kind;
	immutable(ubyte)[] payload;
}

ShownEntry readShowableEntry(string path)
{
	import std.encoding : sanitize;

	enum maxEntries = 500;
	auto entry = readFileOrDirectory(path, showMaxBytes, maxEntries);
	if (!entry.isDirectory)
		return ShownEntry(ShownEntryKind.file, entry.bytes);

	DirectoryListing listing;
	listing.total = entry.directory.total;
	listing.entries = new DirectoryEntry[entry.directory.entries.length];
	foreach (i, child; entry.directory.entries)
	{
		auto name = sanitize(child.name);
		DirectoryEntryKind kind;
		final switch (child.kind)
		{
		case DirectoryChildKind.other: kind = DirectoryEntryKind.other; break;
		case DirectoryChildKind.file: kind = DirectoryEntryKind.file; break;
		case DirectoryChildKind.directory: kind = DirectoryEntryKind.directory; break;
		case DirectoryChildKind.brokenSymlink: kind = DirectoryEntryKind.broken_symlink; break;
		}
		listing.entries[i] = DirectoryEntry(name, kind, sanitize(child.symlinkTarget),
			name != child.name, child.size);
	}
	return ShownEntry(ShownEntryKind.directory, cast(immutable(ubyte)[]) toJson(listing));
}

version (linux)
immutable(ubyte)[] readContentFile(string root, string relative)
{
	import cydo.foundation.platform.directory : readFileBeneath;

	return readFileBeneath(root, relative, showMaxBytes);
}

string shownFileTag(const(ubyte)[] bytes)
{
	import std.digest : LetterCase, toHexString;
	import std.digest.sha : sha256Of;

	return `"sha256-` ~ toHexString!(LetterCase.lower)(sha256Of(bytes)).idup ~ `"`;
}

class ShownFileNotFound : Exception
{
	this() { super("File does not exist"); }
}

struct ShownFile
{
	string mediaType;
	immutable(ubyte)[] bytes;
	string etag;
}

static assert(isOwnedJson!ShownFile);

private string shownFileCommandError(string command, SandboxedCommandResult result)
{
	import std.format : format;
	import std.string : strip;

	auto reason = result.stderr.strip;
	return reason.length ? reason : format("%s exited with status %s", command, result.status);
}

Promise!ShownFile readShownFile(Promise!SandboxedCommandResult delegate(int, string[]) run,
	int tid, string path)
{
	import std.algorithm : canFind, countUntil;
	import std.conv : to;

	enforce(isAbsolute(path), "The file path must be absolute");
	enforce(!path.canFind('\0'), "The file path contains a NUL character");
	return run(tid, [cydoBinaryPath, "read-shown-file", "--", path])
		.then((SandboxedCommandResult result) {
			if (result.status == 2)
				throw new ShownFileNotFound;
			enforce(result.status == 0, shownFileCommandError("read-shown-file", result));
			auto headerEnd = result.stdout.countUntil(cast(ubyte) '\n');
			enforce(headerEnd >= 0, "Missing shown entry kind header");
			auto kind = (cast(string) result.stdout[0 .. headerEnd]).to!ShownEntryKind;
			auto payload = result.stdout[headerEnd + 1 .. $];
			final switch (kind)
			{
			case ShownEntryKind.file:
				return classifyShownFile(path, payload);
			case ShownEntryKind.directory:
				auto listing = jsonParse!DirectoryListing(cast(string) payload);
				return ShownFile("application/json", cast(immutable(ubyte)[]) toJson(listing));
			}
		});
}

enum ShownFileWriteStatus { ok, error, preconditionFailed }

struct ShownFileWriteResult
{
	ShownFileWriteStatus status;
	string etag;
	string reason;
}

static assert(isOwnedJson!ShownFileWriteResult);

Promise!ShownFileWriteResult writeShownFile(
	Promise!SandboxedCommandResult delegate(int, string[], immutable(ubyte)[]) run,
	int tid, string path, string ifMatch, immutable(ubyte)[] bytes)
{
	import std.algorithm : canFind;
	import std.string : strip;

	enforce(isAbsolute(path), "The file path must be absolute");
	enforce(!path.canFind('\0'), "The file path contains a NUL character");
	auto options = ifMatch.length ? ["--if-match", ifMatch[1 .. $ - 1]] : ["--if-absent"];
	return run(tid, [cydoBinaryPath, "write-shown-file"] ~ options ~ ["--", path], bytes)
		.then((SandboxedCommandResult result) {
			switch (result.status)
			{
			case 0: return ShownFileWriteResult(ShownFileWriteStatus.ok, (cast(string) result.stdout).strip);
			case 2: return ShownFileWriteResult(ShownFileWriteStatus.preconditionFailed);
			default: return ShownFileWriteResult(ShownFileWriteStatus.error, reason: shownFileCommandError("write-shown-file", result));
			}
		});
}

Promise!(immutable(ubyte)[]) readContentFileInSandbox(
	Promise!SandboxedCommandResult delegate(int, string[]) run, int tid, string root, string relative)
{
	import std.string : strip;

	validateContentReadPaths(root, relative);
	return run(tid, [cydoBinaryPath, "read-content-file", "--", root, relative])
		.then((SandboxedCommandResult result) {
			enforce(result.status == 0, result.stderr.strip);
			return result.stdout;
		});
}

unittest
{
	import std.exception : collectException;

	auto failure = collectException(readShownFile(
		delegate Promise!SandboxedCommandResult(int, string[]) {
			assert(0, "A path containing NUL must never reach the sandbox runner");
		}, 1, "/tmp/first\0second"));
	assert(failure !is null && failure.msg == "The file path contains a NUL character");
}

unittest // A read command that exits without stderr still describes the failure.
{
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;

	auto run = delegate Promise!SandboxedCommandResult(int, string[]) {
		return resolve(SandboxedCommandResult(9));
	};
	Exception failure;
	readShownFile(run, 1, "/tmp/config.yaml")
		.then((ShownFile) { assert(false, "Expected the read to fail"); },
			(Exception error) { failure = error; }).ignoreResult();
	socketManager.loop();
	assert(failure !is null && failure.msg == "read-shown-file exited with status 9");
}

ShownFile classifyShownFile(string path, immutable(ubyte)[] bytes)
{
	string mediaType;
	auto media = mediaTypeOf(path);
	if (!media.isNull)
		mediaType = media.get.mediaType;
	else
	{
		try
		{
			validate(cast(string) bytes);
			mediaType = "text/plain; charset=utf-8";
		}
		catch (UTFException)
			mediaType = "application/octet-stream";
	}
	return ShownFile(mediaType, bytes, shownFileTag(bytes));
}

unittest
{
	import core.sys.posix.sys.stat : mkfifo;
	import core.sys.posix.unistd : truncate;
	import std.algorithm : canFind;
	import std.exception : collectException, assertThrown;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("sh");
	auto temp = buildPath(scratch.path, "cydo-show");
	mkdir(temp);
	scope (exit) rmdirRecurse(temp);
	auto path = buildPath(temp, "file");
	write(path, "contents");
	auto file = readShowableEntry(path);
	assert(file.kind == ShownEntryKind.file);
	assert(file.payload == cast(immutable(ubyte)[]) "contents");
	assertThrown(readShowableEntry("relative"));

	auto missing = buildPath(temp, "missing");
	assert(collectException(readShowableEntry(missing)).msg.canFind(missing));
	auto fifo = buildPath(temp, "fifo");
	errnoEnforce(mkfifo(fifo.toStringz, 0x180) == 0, fifo);
	assert(collectException(readShowableEntry(fifo)).msg.canFind("not a regular file"));
	assert(collectException(readShowableEntry("/dev/null")).msg.canFind("not a regular file"));

	errnoEnforce(truncate(path.toStringz, showMaxBytes + 1) == 0, path);
	assert(collectException(readShowableEntry(path)).msg.canFind("16777217 bytes"));
}

unittest // Directory listings sort directories first and preserve entry kinds.
{
	import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
	import std.file : mkdir, rmdirRecurse, symlink, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("sh");
	auto temp = scratch.path;
	mkdir(buildPath(temp, "b"));
	mkdir(buildPath(temp, "A"));
	write(buildPath(temp, ".hidden"), "");
	write(buildPath(temp, "a.txt"), "hello");
	write(buildPath(temp, "z.txt"), "goodbye");
	symlink("a.txt", buildPath(temp, "alias"));
	symlink("A", buildPath(temp, "link"));
	symlink("missing", buildPath(temp, "broken"));
	auto fifo = buildPath(temp, "fifo");
	errnoEnforce(mkfifo(fifo.toStringz, S_IRUSR | S_IWUSR) == 0, fifo);

	alias Kind = DirectoryEntryKind;
	auto entry = readShowableEntry(temp);
	assert(entry.kind == ShownEntryKind.directory);
	auto listing = jsonParse!DirectoryListing(cast(string) entry.payload);
	assert(listing.total == 9);
	assert(listing.entries == [
		DirectoryEntry("A", Kind.directory),
		DirectoryEntry("b", Kind.directory),
		DirectoryEntry("link", Kind.directory, "A"),
		DirectoryEntry(".hidden", Kind.file, null, false, Nullable!ulong(0)),
		DirectoryEntry("a.txt", Kind.file, null, false, Nullable!ulong(5)),
		DirectoryEntry("alias", Kind.file, "a.txt", false, Nullable!ulong(5)),
		DirectoryEntry("broken", Kind.broken_symlink, "missing"),
		DirectoryEntry("fifo", Kind.other),
		DirectoryEntry("z.txt", Kind.file, null, false, Nullable!ulong(7)),
	]);
}

unittest // A symlink with an overlong target component is listed as broken.
{
	import std.array : replicate;
	import std.file : mkdir, rmdirRecurse, symlink, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("sh");
	auto temp = scratch.path;
	auto target = "x".replicate(900);
	symlink(target, buildPath(temp, "link"));

	auto listing = jsonParse!DirectoryListing(cast(string) readShowableEntry(temp).payload);
	assert(listing.total == 1);
	assert(listing.entries == [DirectoryEntry("link", DirectoryEntryKind.broken_symlink, target)]);
}

unittest // A symlink into a directory without search permission is listed as broken.
{
	import core.sys.posix.sys.stat : chmod, S_IRWXU;
	import core.sys.posix.unistd : geteuid;
	import std.file : mkdir, rmdirRecurse, symlink, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	// Root bypasses the permission check that would return EACCES.
	if (geteuid() == 0)
		return;

	auto scratch = TestDir("sh");
	auto temp = scratch.path;
	auto locked = buildPath(temp, "locked");
	mkdir(locked);
	write(buildPath(locked, "child"), "");
	enum target = "locked/child";
	symlink(target, buildPath(temp, "link"));
	errnoEnforce(chmod(locked.toStringz, 0) == 0, locked);
	scope (exit) errnoEnforce(chmod(locked.toStringz, S_IRWXU) == 0, locked);

	auto listing = jsonParse!DirectoryListing(cast(string) readShowableEntry(temp).payload);
	assert(listing.total == 2);
	assert(listing.entries == [
		DirectoryEntry("locked", DirectoryEntryKind.directory),
		DirectoryEntry("link", DirectoryEntryKind.broken_symlink, target),
	]);
}

unittest // A readable directory without search permission lists files without sizes.
{
	import core.sys.posix.sys.stat : chmod, S_IRUSR, S_IRWXU;
	import core.sys.posix.unistd : geteuid;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	// Root bypasses the permission check that would return EACCES.
	if (geteuid() == 0)
		return;

	auto temp = buildPath(tempDir(), "cydo-list-no-search-" ~ randomUUID().toString());
	mkdir(temp);
	scope (exit) rmdirRecurse(temp);
	write(buildPath(temp, "child.txt"), "hello");
	errnoEnforce(chmod(temp.toStringz, S_IRUSR) == 0, temp);
	scope (exit) errnoEnforce(chmod(temp.toStringz, S_IRWXU) == 0, temp);

	auto listing = jsonParse!DirectoryListing(cast(string) readShowableEntry(temp).payload);
	assert(listing.total == 1);
	assert(listing.entries == [DirectoryEntry("child.txt", DirectoryEntryKind.file)]);
}

unittest // A truncated listing reports the number of entries before truncation.
{
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("sh");
	auto temp = scratch.path;
	foreach_reverse (i; 0 .. 501)
		write(buildPath(temp, format!"file-%03d"(i)), "");

	auto listing = jsonParse!DirectoryListing(cast(string) readShowableEntry(temp).payload);
	assert(listing.total == 501);
	assert(listing.entries.length == 500);
	assert(listing.entries[0].name == "file-000");
	assert(listing.entries[$ - 1].name == "file-499");
}

unittest // Invalid filename bytes survive the JSON round trip as a lossy display name.
{
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("sh");
	auto temp = scratch.path;
	write(buildPath(temp, "bad-\xFF.txt"), "");

	auto listing = jsonParse!DirectoryListing(cast(string) readShowableEntry(temp).payload);
	assert(listing.total == 1);
	assert(listing.entries == [
		DirectoryEntry("bad-\uFFFD.txt", DirectoryEntryKind.file, null, true, Nullable!ulong(0)),
	]);
}

unittest
{
	foreach (suffix, mediaType; [
		"PNG": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
		"gif": "image/gif", "webp": "image/webp",
	])
		assert(classifyShownFile("image." ~ suffix, [0xFF]).mediaType == mediaType, suffix);

	assert(classifyShownFile("data.json", cast(immutable(ubyte)[]) "{}").mediaType
		== "text/plain; charset=utf-8");
	assert(classifyShownFile("text.md", cast(immutable(ubyte)[]) "# Héading")
		.mediaType == "text/plain; charset=utf-8");
	assert(classifyShownFile("text.txt", [0xFF]).mediaType == "application/octet-stream");
	assert(classifyShownFile("data.bin", [0xFF]).mediaType == "application/octet-stream");
	assert(classifyShownFile("empty", null).mediaType == "text/plain; charset=utf-8");
	foreach (path, mediaType; [
		"clip.mp4": "video/mp4", "song.wav": "audio/wav", "paper.pdf": "application/pdf",
	])
	{
		assert(classifyShownFile(path, [0xFF]).mediaType == mediaType, path);
		assert(classifyShownFile(path, cast(immutable(ubyte)[]) "text").mediaType == mediaType, path);
	}
}

version (linux)
unittest
{
	import core.stdc.errno : EXDEV;
	import core.stdc.string : strerror;
	import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;
	import core.sys.posix.unistd : truncate;
	import std.algorithm : canFind;
	import std.exception : collectException;
	import std.file : mkdir, rmdirRecurse, symlink, tempDir, write;
	import std.path : buildPath;
	import std.string : fromStringz;
	import std.uuid : randomUUID;

	auto scratch = TestDir("sh");
	auto temp = scratch.path;
	auto root = buildPath(temp, "root");
	auto sub = buildPath(root, "sub");
	auto outside = buildPath(temp, "outside");
	mkdir(root);
	mkdir(sub);
	mkdir(outside);

	auto path = buildPath(sub, "a.png");
	auto contents = cast(immutable(ubyte)[]) "\x89PNG";
	write(path, contents);
	assert(readContentFile(root, "sub/a.png") == contents);
	symlink("sub/a.png", buildPath(root, "inside-link"));
	assert(readContentFile(root, "inside-link") == contents);
	auto rootLink = buildPath(temp, "root-link");
	symlink("root", rootLink);
	assert(readContentFile(rootLink, "sub/a.png") == contents);

	foreach (relative; ["../outside/s", "sub//a.png", "./sub/a.png", "sub/../sub/a.png", ""])
	{
		auto failure = collectException(readContentFile(root, relative));
		assert(failure !is null && failure.msg.canFind("expected a normalized relative path"), relative);
	}
	auto absoluteFailure = collectException(readContentFile(root, path));
	assert(absoluteFailure !is null && absoluteFailure.msg == "The content file path must be relative");

	auto outsideFile = buildPath(outside, "s");
	write(outsideFile, "outside");
	symlink("../outside/s", buildPath(root, "relative-escape"));
	symlink(outsideFile, buildPath(root, "absolute-escape"));
	foreach (relative; ["relative-escape", "absolute-escape"])
	{
		auto failure = collectException(readContentFile(root, relative));
		assert(failure !is null && failure.msg.canFind(strerror(EXDEV).fromStringz), relative);
	}

	auto fifo = buildPath(root, "fifo");
	errnoEnforce(mkfifo(fifo.toStringz, S_IRUSR | S_IWUSR) == 0, fifo);
	foreach (relative; ["fifo", "sub"])
	{
		auto failure = collectException(readContentFile(root, relative));
		assert(failure !is null && failure.msg.canFind("not a regular file"), relative);
	}

	errnoEnforce(truncate(path.toStringz, showMaxBytes) == 0, path);
	assert(readContentFile(root, "sub/a.png").length == showMaxBytes);
	errnoEnforce(truncate(path.toStringz, showMaxBytes + 1) == 0, path);
	auto sizeFailure = collectException(readContentFile(root, "sub/a.png"));
	assert(sizeFailure !is null && sizeFailure.msg.canFind("16777217 bytes"));
}

unittest
{
	import std.exception : collectException;

	auto run = delegate Promise!SandboxedCommandResult(int, string[]) {
		assert(0, "Invalid content paths must never reach the sandbox runner");
	};
	auto nulFailure = collectException(readContentFileInSandbox(run, 1, "/tmp", "first\0second"));
	assert(nulFailure !is null && nulFailure.msg == "The content path contains a NUL character");
	auto rootFailure = collectException(readContentFileInSandbox(run, 1, "relative", "file"));
	assert(rootFailure !is null && rootFailure.msg == "The content root must be absolute");
}

unittest // Only the passive allow-list is served from the main host.
{
	foreach (path; ["a.html", "a.htm", "a.svg", "a.xhtml", "a.xml"])
		assert(classifyShownFile(path, cast(immutable(ubyte)[]) "<doc/>").mediaType
			== "text/plain; charset=utf-8", path);
}
