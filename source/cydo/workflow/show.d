module cydo.workflow.show;

import core.sys.posix.fcntl : open, O_CLOEXEC, O_NOCTTY, O_NONBLOCK, O_RDONLY;
import core.sys.posix.sys.stat : fstat, S_ISDIR, S_ISREG, stat_t;
import core.sys.posix.unistd : close, read;
import std.algorithm : min;
import std.exception : assumeUnique, enforce, errnoEnforce;
import std.format : format;
import std.path : extension, isAbsolute;
import std.string : toStringz;
import std.typecons : Nullable;
import std.uni : toLower;
import std.utf : validate, UTFException;

import ae.utils.json : jsonParse, toJson;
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
	enforce(isAbsolute(path), path ~ ": expected an absolute path");
	auto fd = open(path.toStringz, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC);
	errnoEnforce(fd >= 0, path);
	scope (exit) close(fd);

	stat_t info;
	errnoEnforce(fstat(fd, &info) == 0, path);
	if (S_ISDIR(info.st_mode))
		return ShownEntry(ShownEntryKind.directory, cast(immutable(ubyte)[]) toJson(listDirectory(fd)));
	return ShownEntry(ShownEntryKind.file, readShowableFile(fd, path, info));
}

private extern (C) nothrow @nogc
{
	import core.sys.posix.dirent : DIR;
	import core.sys.posix.sys.types : ssize_t;

	DIR* fdopendir(int fd);
	int fstatat(int fd, const(char)* path, stat_t* info, int flags);
	ssize_t readlinkat(int fd, const(char)* path, char* buffer, size_t size);
}

private DirectoryListing listDirectory(int fd)
{
	import core.stdc.errno : errno, EACCES, ELOOP, ENAMETOOLONG, ENOENT, ENOTDIR;
	import core.sys.posix.dirent : closedir, readdir, DT_DIR, DT_LNK, DT_REG, DT_UNKNOWN;
	import core.sys.posix.fcntl : AT_SYMLINK_NOFOLLOW;
	import core.sys.posix.sys.stat : S_ISLNK;
	import core.sys.posix.unistd : dup;
	import std.algorithm : among, sort;
	import std.encoding : sanitize;
	import std.exception : ErrnoException;
	import std.string : fromStringz;

	auto dupFd = dup(fd);
	errnoEnforce(dupFd >= 0, "dup");
	auto dir = fdopendir(dupFd);
	if (dir is null)
	{
		auto failure = new ErrnoException("fdopendir");
		close(dupFd);
		throw failure;
	}
	scope (exit) closedir(dir);

	alias Kind = DirectoryEntryKind;
	Kind modeKind(stat_t info)
	{
		if (S_ISDIR(info.st_mode))
			return Kind.directory;
		if (S_ISREG(info.st_mode))
			return Kind.file;
		return Kind.other;
	}

	struct Candidate
	{
		string name;
		Kind kind;
		bool symlink;
		Nullable!ulong size;
	}

	Candidate[] candidates;
	while (true)
	{
		errno = 0;
		auto entry = readdir(dir);
		if (entry is null)
		{
			errnoEnforce(errno == 0, "readdir");
			break;
		}

		auto rawName = entry.d_name.ptr;
		auto name = rawName.fromStringz;
		if (name.among(".", ".."))
			continue;

		Kind kind = Kind.other;
		bool symlink = entry.d_type == DT_LNK;
		stat_t info;
		switch (entry.d_type)
		{
		case DT_DIR: kind = Kind.directory; break;
		case DT_REG: kind = Kind.file; break;
		case DT_UNKNOWN:
			errnoEnforce(fstatat(fd, rawName, &info, AT_SYMLINK_NOFOLLOW) == 0, "fstatat");
			kind = modeKind(info);
			symlink = S_ISLNK(info.st_mode);
			break;
		default: break;
		}
		if (symlink)
		{
			if (fstatat(fd, rawName, &info, 0) == 0)
				kind = modeKind(info);
			else
			{
				errnoEnforce(errno.among(EACCES, ELOOP, ENAMETOOLONG, ENOENT, ENOTDIR), "fstatat");
				kind = Kind.broken_symlink;
			}
		}
		Nullable!ulong size;
		if (kind == Kind.file && (symlink || entry.d_type == DT_UNKNOWN))
			size = cast(ulong) info.st_size;
		candidates ~= Candidate(name.idup, kind, symlink, size);
	}

	candidates.sort!((a, b) {
		bool aDir = a.kind == Kind.directory;
		bool bDir = b.kind == Kind.directory;
		return aDir == bDir ? a.name < b.name : aDir;
	});
	enum maxEntries = 500;
	DirectoryListing listing;
	listing.total = candidates.length;
	listing.entries = new DirectoryEntry[min(maxEntries, candidates.length)];
	char[] targetBuffer = new char[256];
	foreach (i, candidate; candidates[0 .. listing.entries.length])
	{
		auto name = sanitize(candidate.name);
		string target;
		if (candidate.symlink)
		{
			auto rawName = candidate.name.toStringz;
			while (true)
			{
				auto count = readlinkat(fd, rawName, targetBuffer.ptr, targetBuffer.length);
				errnoEnforce(count >= 0, "readlinkat");
				if (count < targetBuffer.length)
				{
					target = sanitize(targetBuffer[0 .. count].idup);
					break;
				}
				targetBuffer.length *= 2;
			}
		}
		if (candidate.kind == Kind.file && candidate.size.isNull)
		{
			// A readable directory can list names even without search permission.
			stat_t info;
			if (fstatat(fd, candidate.name.toStringz, &info, AT_SYMLINK_NOFOLLOW) == 0)
			{
				if (S_ISREG(info.st_mode))
					candidate.size = cast(ulong) info.st_size;
			}
			else
				errnoEnforce(errno.among(EACCES, ENOENT), "fstatat");
		}
		listing.entries[i] = DirectoryEntry(name, candidate.kind, target, name != candidate.name, candidate.size);
	}
	return listing;
}

version (linux)
{
	private extern(C) long syscall(long number, ...);

	immutable(ubyte)[] readContentFile(string root, string relative)
	{
		import core.sys.posix.fcntl : O_DIRECTORY, O_PATH;
		import std.algorithm : all, splitter;

		validateContentReadPaths(root, relative);
		enforce(relative.length && relative.splitter('/').all!(part => part.length && part != "." && part != ".."),
			relative ~ ": expected a normalized relative path");

		auto rootFd = open(root.toStringz, O_PATH | O_DIRECTORY | O_CLOEXEC);
		errnoEnforce(rootFd >= 0, root);
		scope (exit) close(rootFd);

		struct OpenHow
		{
			ulong flags, mode, resolve;
		}

		enum sysOpenat2 = 437;
		enum resolveNoMagicLinks = 0x02;
		enum resolveBeneath = 0x08;
		auto how = OpenHow(O_RDONLY | O_NOCTTY | O_NONBLOCK | O_CLOEXEC,
			0, resolveBeneath | resolveNoMagicLinks);
		auto fd = cast(int) syscall(sysOpenat2, rootFd, relative.toStringz, &how, how.sizeof);
		errnoEnforce(fd >= 0, "Cannot open " ~ relative ~ " beneath " ~ root);
		scope (exit) close(fd);
		stat_t info;
		errnoEnforce(fstat(fd, &info) == 0, relative);
		return readShowableFile(fd, relative, info);
	}
}

private immutable(ubyte)[] readShowableFile(int fd, string path, ref const stat_t info)
{
	enforce(S_ISREG(info.st_mode), path ~ " is not a regular file");
	enforce(info.st_size <= showMaxBytes,
		format("%s is %s bytes; at most %s bytes can be shown", path, info.st_size, showMaxBytes));

	ubyte[] bytes;
	ubyte[64 * 1024] buffer;
	while (bytes.length <= showMaxBytes)
	{
		auto count = read(fd, buffer.ptr, min(buffer.length, showMaxBytes + 1 - bytes.length));
		errnoEnforce(count >= 0, path);
		if (count == 0)
			break;
		bytes ~= buffer[0 .. count];
	}
	enforce(bytes.length <= showMaxBytes,
		format("%s exceeds %s bytes; at most %s bytes can be shown", path, showMaxBytes, showMaxBytes));
	return assumeUnique(bytes);
}

struct ShownFile
{
	string mediaType;
	immutable(ubyte)[] bytes;
}

Promise!ShownFile readShownFile(Promise!SandboxedCommandResult delegate(int, string[]) run,
	int tid, string path)
{
	import std.algorithm : canFind, countUntil;
	import std.conv : to;
	import std.string : strip;

	enforce(isAbsolute(path), "The file path must be absolute");
	enforce(!path.canFind('\0'), "The file path contains a NUL character");
	return run(tid, [cydoBinaryPath, "read-shown-file", "--", path])
		.then((SandboxedCommandResult result) {
			enforce(result.status == 0, result.stderr.strip);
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

private void validateContentReadPaths(string root, string relative)
{
	import std.algorithm : canFind;

	enforce(isAbsolute(root), "The content root must be absolute");
	enforce(!isAbsolute(relative), "The content file path must be relative");
	enforce(!root.canFind('\0') && !relative.canFind('\0'), "The content path contains a NUL character");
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

ShownFile classifyShownFile(string path, immutable(ubyte)[] bytes)
{
	string mediaType;
	switch (path.extension.toLower)
	{
	case ".png": mediaType = "image/png"; break;
	case ".jpg", ".jpeg": mediaType = "image/jpeg"; break;
	case ".gif": mediaType = "image/gif"; break;
	case ".webp": mediaType = "image/webp"; break;
	default:
		try validate(cast(string) bytes);
		catch (UTFException)
			throw new Exception(path ~ " is neither a PNG/JPEG/GIF/WebP image nor UTF-8 text");
		mediaType = "text/plain; charset=utf-8";
		break;
	}
	return ShownFile(mediaType, bytes);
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

	auto temp = buildPath(tempDir(), "cydo-show-" ~ randomUUID().toString());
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

	auto temp = buildPath(tempDir(), "cydo-list-" ~ randomUUID().toString());
	mkdir(temp);
	scope (exit) rmdirRecurse(temp);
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

	auto temp = buildPath(tempDir(), "cydo-list-long-target-" ~ randomUUID().toString());
	mkdir(temp);
	scope (exit) rmdirRecurse(temp);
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

	auto temp = buildPath(tempDir(), "cydo-list-locked-target-" ~ randomUUID().toString());
	mkdir(temp);
	scope (exit) rmdirRecurse(temp);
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

	auto temp = buildPath(tempDir(), "cydo-list-limit-" ~ randomUUID().toString());
	mkdir(temp);
	scope (exit) rmdirRecurse(temp);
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

	auto temp = buildPath(tempDir(), "cydo-list-lossy-" ~ randomUUID().toString());
	mkdir(temp);
	scope (exit) rmdirRecurse(temp);
	write(buildPath(temp, "bad-\xFF.txt"), "");

	auto listing = jsonParse!DirectoryListing(cast(string) readShowableEntry(temp).payload);
	assert(listing.total == 1);
	assert(listing.entries == [
		DirectoryEntry("bad-\uFFFD.txt", DirectoryEntryKind.file, null, true, Nullable!ulong(0)),
	]);
}

unittest
{
	import std.exception : assertThrown;

	foreach (suffix, mediaType; [
		"PNG": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
		"gif": "image/gif", "webp": "image/webp",
	])
		assert(classifyShownFile("image." ~ suffix, [0xFF]).mediaType == mediaType, suffix);

	assert(classifyShownFile("data.json", cast(immutable(ubyte)[]) "{}").mediaType
		== "text/plain; charset=utf-8");
	assert(classifyShownFile("text.md", cast(immutable(ubyte)[]) "# Héading")
		.mediaType == "text/plain; charset=utf-8");
	assertThrown(classifyShownFile("text.txt", [0xFF]));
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

	auto temp = buildPath(tempDir(), "cydo-content-" ~ randomUUID().toString());
	mkdir(temp);
	scope (exit) rmdirRecurse(temp);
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
