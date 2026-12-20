module cydo.foundation.platform.directory;

import std.exception : enforce;
import std.path : isAbsolute;
import std.typecons : Nullable;

enum DirectoryChildKind { other, file, directory, brokenSymlink }

struct DirectoryChild
{
	string name;
	DirectoryChildKind kind;
	string symlinkTarget;
	Nullable!ulong size;
}

struct DirectorySnapshot
{
	size_t total;
	DirectoryChild[] entries;
}

struct FileOrDirectory
{
	bool isDirectory;
	immutable(ubyte)[] bytes;
	DirectorySnapshot directory;
}

void validateContentReadPaths(string root, string relative)
{
	import std.algorithm : canFind;

	enforce(isAbsolute(root), "The content root must be absolute");
	enforce(!isAbsolute(relative), "The content file path must be relative");
	enforce(!root.canFind('\0') && !relative.canFind('\0'), "The content path contains a NUL character");
}

version (Windows)
{
	FileOrDirectory readFileOrDirectory(string path, size_t maxBytes, size_t maxEntries)
	{
		import cydo.foundation.platform.fs : pathIsDirectory;
		import std.file : read;
		import std.format : format;

		enforce(isAbsolute(path), path ~ ": expected an absolute path");
		if (pathIsDirectory(path))
			return FileOrDirectory(isDirectory: true, directory: listDirectory(path, maxEntries));
		auto bytes = cast(immutable(ubyte)[]) read(path, maxBytes + 1);
		enforce(bytes.length <= maxBytes,
			format("%s exceeds %s bytes; at most %s bytes can be shown", path, maxBytes, maxBytes));
		return FileOrDirectory(bytes: bytes);
	}

	private DirectorySnapshot listDirectory(string path, size_t maxEntries)
	{
		import cydo.foundation.platform.fs : FileKind, fileKindNoFollow, isMissingPathError, pathSize, readLink;
		import cydo.foundation.platform.windows_fs : targetMetadata;
		import std.algorithm : min, sort;
		import std.file : FileException;
		import std.path : baseName;

		alias Kind = DirectoryChildKind;
		DirectoryChild[] entries;
		foreach (child; listChildPaths(path))
		{
			DirectoryChild entry;
			entry.name = child.baseName;
			final switch (fileKindNoFollow(child))
			{
			case FileKind.other: break;
			case FileKind.file:
				entry.kind = Kind.file;
				entry.size = pathSize(child);
				break;
			case FileKind.directory: entry.kind = Kind.directory; break;
			case FileKind.symlink:
				entry.symlinkTarget = readLink(child);
				try
				{
					auto target = targetMetadata(child);
					if (target.kind == FileKind.directory)
						entry.kind = Kind.directory;
					else if (target.kind == FileKind.file)
					{
						entry.kind = Kind.file;
						entry.size = cast(ulong) target.size;
					}
				}
				catch (FileException e)
				{
					if (!isMissingPathError(e.errno))
						throw e;
					entry.kind = Kind.brokenSymlink;
				}
				break;
			}
			entries ~= entry;
		}
		entries.sort!((a, b) {
			bool aDir = a.kind == Kind.directory;
			bool bDir = b.kind == Kind.directory;
			return aDir == bDir ? a.name < b.name : aDir;
		});
		return DirectorySnapshot(entries.length, entries[0 .. min(maxEntries, entries.length)]);
	}

	immutable(ubyte)[] readFileBeneath(string root, string relative, size_t maxBytes)
	{
		throw new Exception("Reading a file beneath a content root is not yet supported on Windows");
	}

	string[] listChildPaths(string path)
	{
		import cydo.foundation.platform.path : directoryEntryPaths;

		return directoryEntryPaths(path);
	}
}

version (Posix):

import core.sys.posix.fcntl : open, O_CLOEXEC, O_NOCTTY, O_NONBLOCK, O_RDONLY;
import core.sys.posix.sys.stat : fstat, S_ISDIR, S_ISREG, stat_t;
import core.sys.posix.unistd : close, read;
import std.algorithm : min;
import std.exception : assumeUnique, errnoEnforce;
import std.format : format;
import std.string : toStringz;

FileOrDirectory readFileOrDirectory(string path, size_t maxBytes, size_t maxEntries)
{
	enforce(isAbsolute(path), path ~ ": expected an absolute path");
	auto fd = open(path.toStringz, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC);
	errnoEnforce(fd >= 0, path);
	scope (exit) close(fd);

	stat_t info;
	errnoEnforce(fstat(fd, &info) == 0, path);
	if (S_ISDIR(info.st_mode))
		return FileOrDirectory(isDirectory: true, directory: listDirectory(fd, maxEntries));
	return FileOrDirectory(bytes: readRegularFile(fd, path, info, maxBytes));
}

private extern (C) nothrow @nogc
{
	import core.sys.posix.dirent : DIR;
	import core.sys.posix.sys.types : ssize_t;

	DIR* fdopendir(int fd);
	int fstatat(int fd, const(char)* path, stat_t* info, int flags);
	ssize_t readlinkat(int fd, const(char)* path, char* buffer, size_t size);
}

private DirectorySnapshot listDirectory(int fd, size_t maxEntries)
{
	import core.stdc.errno : errno, EACCES, ELOOP, ENAMETOOLONG, ENOENT, ENOTDIR;
	import core.sys.posix.dirent : closedir, readdir, DT_DIR, DT_LNK, DT_REG, DT_UNKNOWN;
	import core.sys.posix.fcntl : AT_SYMLINK_NOFOLLOW;
	import core.sys.posix.sys.stat : S_ISLNK;
	import core.sys.posix.unistd : dup;
	import std.algorithm : among, sort;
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

	alias Kind = DirectoryChildKind;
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
				kind = Kind.brokenSymlink;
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
	DirectorySnapshot listing;
	listing.total = candidates.length;
	listing.entries = new DirectoryChild[min(maxEntries, candidates.length)];
	char[] targetBuffer = new char[256];
	foreach (i, candidate; candidates[0 .. listing.entries.length])
	{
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
					target = targetBuffer[0 .. count].idup;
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
		listing.entries[i] = DirectoryChild(candidate.name, candidate.kind, target, candidate.size);
	}
	return listing;
}

version (linux)
{
	private extern(C) long syscall(long number, ...);

	immutable(ubyte)[] readFileBeneath(string root, string relative, size_t maxBytes)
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
		return readRegularFile(fd, relative, info, maxBytes);
	}
}

private immutable(ubyte)[] readRegularFile(int fd, string path, ref const stat_t info, size_t maxBytes)
{
	enforce(S_ISREG(info.st_mode), path ~ " is not a regular file");
	enforce(info.st_size <= maxBytes,
		format("%s is %s bytes; at most %s bytes can be shown", path, info.st_size, maxBytes));

	ubyte[] bytes;
	ubyte[64 * 1024] buffer;
	while (bytes.length <= maxBytes)
	{
		auto count = read(fd, buffer.ptr, min(buffer.length, maxBytes + 1 - bytes.length));
		errnoEnforce(count >= 0, path);
		if (count == 0)
			break;
		bytes ~= buffer[0 .. count];
	}
	enforce(bytes.length <= maxBytes,
		format("%s exceeds %s bytes; at most %s bytes can be shown", path, maxBytes, maxBytes));
	return assumeUnique(bytes);
}

string[] listChildPaths(string path)
{
	import core.stdc.errno : errno;
	import core.sys.posix.dirent : closedir, opendir, readdir;
	import std.file : FileException;
	import std.path : buildPath;
	import std.string : fromStringz;

	auto dir = opendir(path.toStringz);
	if (dir is null)
		throw new FileException(path, errno);
	scope (exit) closedir(dir);

	string[] children;
	while (true)
	{
		errno = 0;
		auto child = readdir(dir);
		if (child is null)
		{
			if (errno != 0)
				throw new FileException(path, errno);
			return children;
		}
		auto name = (&child.d_name[0]).fromStringz;
		if (name != "." && name != "..")
			children ~= buildPath(path, name.idup);
	}
}
