module cydo.foundation.platform.fs;

/// Classify errors from Phobos FileException or native filesystem APIs.
bool isMissingPathError(uint error)
{
	version (Windows)
	{
		import core.sys.windows.windows : ERROR_DIRECTORY, ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND;

		return error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND || error == ERROR_DIRECTORY;
	}
	else
	{
		import core.stdc.errno : ENOENT, ENOTDIR;

		return error == ENOENT || error == ENOTDIR;
	}
}

enum FileKind { other, file, directory, symlink }

struct PathMetadata
{
	FileKind kind;
	uint mode;
	uint owner;
	long size;
	ulong device, inode;
	version (Windows) ulong inodeHigh;
}

struct BirthFileMetadata
{
	FileKind kind;
	ulong size;
	ulong device, inode;
	long birthSeconds;
	uint birthNanoseconds;
	version (Windows) ulong inodeHigh;
}

struct BoundedFileRead
{
	enum Kind { absent, text, problem }
	Kind kind;
	string text;
	string problem;
}

version (Posix)
{
	import std.typecons : Nullable;

	public import ae.sys.file : realPath;
	public import core.sys.posix.unistd : currentGroupId = getgid, currentUserId = getuid;
	public import std.file : pathExists = exists, pathIsDirectory = isDir, pathIsFile = isFile,
		pathSize = getSize, readLink, symlink;

	string userStateDir()
	{
		import ae.sys.paths : getDataDir;

		return getDataDir("cydo");
	}

	bool attributesAreDirectory(uint attributes)
	{
		import core.sys.posix.sys.stat : S_ISDIR;

		return S_ISDIR(attributes) != 0;
	}

	bool attributesAreDevice(uint attributes)
	{
		import core.sys.posix.sys.stat : S_ISBLK, S_ISCHR;

		return S_ISCHR(attributes) || S_ISBLK(attributes);
	}

	/// Preserve the Phobos FileException and its errno for config watch diagnostics.
	FileKind fileKindNoFollow(string path)
	{
		import std.file : getLinkAttributes;

		return kindFromMode(getLinkAttributes(path));
	}

	/// Return the native result and leave errno available on failure.
	int inspectPathNoFollow(string path, out PathMetadata metadata)
	{
		import core.sys.posix.sys.stat : lstat, stat_t;
		import std.string : toStringz;

		stat_t info;
		auto result = lstat(path.toStringz, &info);
		if (result == 0)
		{
			metadata = PathMetadata(kindFromMode(info.st_mode), info.st_mode, info.st_uid, info.st_size,
				info.st_dev, info.st_ino);
		}
		return result;
	}

	private FileKind kindFromMode(uint mode)
	{
		import core.sys.posix.sys.stat : S_ISDIR, S_ISLNK, S_ISREG;

		if (S_ISDIR(mode)) return FileKind.directory;
		if (S_ISREG(mode)) return FileKind.file;
		if (S_ISLNK(mode)) return FileKind.symlink;
		return FileKind.other;
	}

	/// Return the native error for diagnostics while preserving errno for classification.
	bool canSearchDirectory(string path, out uint nativeError)
	{
		import core.stdc.errno : errno;
		import core.sys.posix.unistd : X_OK, access;
		import std.string : toStringz;

		if (access(path.toStringz, X_OK) == 0)
			return true;
		nativeError = errno;
		return false;
	}

	string userConfigDir()
	{
		import std.exception : enforce;
		import std.path : buildPath, isAbsolute;
		import std.process : environment;

		auto home = environment.get("HOME");
		enforce(home.length > 0, "CyDo configuration requires a nonempty HOME");
		enforce(isAbsolute(home), "CyDo configuration requires an absolute HOME: " ~ home);
		return buildPath(home, ".config", "cydo");
	}

	bool readRegularFile(string path, out string text, scope Exception delegate(string) unreadable)
	{
		import core.stdc.errno : errno, EINTR, ENOENT, ENOTDIR;
		import core.sys.posix.fcntl : O_CLOEXEC, O_NONBLOCK, O_RDONLY, open;
		import core.sys.posix.sys.stat : S_ISREG, fstat, lstat, stat_t;
		import core.sys.posix.unistd : close, read;
		import std.array : appender;
		import std.file : FileException;
		import std.string : toStringz;

		auto filename = path.toStringz;
		stat_t info;
		if (lstat(filename, &info) != 0)
		{
			auto error = errno;
			if (error == ENOENT || error == ENOTDIR)
				return false;
			throw unreadable((new FileException(path, error)).msg);
		}

		auto fd = open(filename, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
		if (fd < 0)
			throw unreadable((new FileException(path, errno)).msg);
		scope (exit) close(fd);

		if (fstat(fd, &info) != 0)
			throw unreadable((new FileException(path, errno)).msg);
		if (!S_ISREG(info.st_mode))
			throw unreadable("expected a regular file");

		auto contents = appender!string();
		char[8192] buffer;
		while (true)
		{
			auto count = read(fd, buffer.ptr, buffer.length);
			if (count == 0)
				break;
			if (count < 0)
			{
				auto error = errno;
				if (error == EINTR)
					continue;
				throw unreadable((new FileException(path, error)).msg);
			}
			contents.put(buffer[0 .. count]);
		}
		text = contents.data;
		return true;
	}

	BoundedFileRead readBoundedRegularFileNoFollow(string path, size_t limit)
	{
		import core.stdc.errno : errno, EINTR, ELOOP, ENOENT, ENOTDIR;
		import core.sys.posix.fcntl : O_CLOEXEC, O_NOFOLLOW, O_NONBLOCK, O_RDONLY, open;
		import core.sys.posix.sys.stat : S_ISREG, fstat, stat_t;
		import core.sys.posix.unistd : close, read;
		import std.algorithm : max, min;
		import std.array : appender;
		import std.file : FileException;
		import std.format : format;
		import std.string : toStringz;

		alias Kind = BoundedFileRead.Kind;
		auto fd = open(path.toStringz, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
		if (fd < 0)
		{
			auto error = errno;
			if (error == ENOENT || error == ENOTDIR)
				return BoundedFileRead.init;
			if (error == ELOOP)
				return BoundedFileRead(Kind.problem, null, "is a symbolic link");
			return BoundedFileRead(Kind.problem, null, (new FileException(path, error)).msg);
		}
		scope (exit) close(fd);

		stat_t info;
		if (fstat(fd, &info) != 0)
			return BoundedFileRead(Kind.problem, null, (new FileException(path, errno)).msg);
		if (!S_ISREG(info.st_mode))
			return BoundedFileRead(Kind.problem, null, "is not a regular file");

		assert(limit < size_t.max);
		auto contents = appender!string();
		char[8192] buffer;
		while (contents.data.length <= limit)
		{
			auto count = read(fd, buffer.ptr, min(buffer.length, limit + 1 - contents.data.length));
			if (count == 0)
				return BoundedFileRead(Kind.text, contents.data is null ? "" : contents.data);
			if (count < 0)
			{
				auto error = errno;
				if (error == EINTR)
					continue;
				return BoundedFileRead(Kind.problem, null, (new FileException(path, error)).msg);
			}
			contents.put(buffer[0 .. count]);
		}
		// Refresh the size if the file grew while it was being read.
		if (info.st_size <= limit && fstat(fd, &info) != 0)
			return BoundedFileRead(Kind.problem, null, (new FileException(path, errno)).msg);
		auto size = max(cast(ulong) info.st_size, contents.data.length);
		enum kib = 1024;
		return BoundedFileRead(Kind.problem, null, format!"is %s KiB, over the %s KiB limit"(
			size / kib + (size % kib != 0), limit / kib));
	}

	void writePrivateFileAtomically(string path, string contents, string description)
	{
		import std.conv : octal;
		import std.file : mkdirRecurse;
		import std.path : dirName;

		mkdirRecurse(dirName(path));
		writeFileAtomically(path, contents, description, Nullable!uint(octal!600));
	}

	void writeFileThroughLinksAtomically(string path, string contents, string description)
	{
		import core.stdc.errno : ENOENT, errno;
		import std.conv : octal;
		import std.exception : ErrnoException, enforce;
		import std.file : FileException, getAttributes;
		import std.path : baseName, buildPath, dirName;

		PathMetadata metadata;
		if (inspectPathNoFollow(path, metadata) == 0)
		{
			string target;
			try
				target = realPath(path);
			catch (ErrnoException e)
				throw new FileException(path, e.errno);
			auto attributes = getAttributes(target);
			enforce(kindFromMode(attributes) == FileKind.file, "Expected a regular file: " ~ target);
			writeFileAtomically(target, contents, description, Nullable!uint(attributes & octal!7777));
		}
		else
		{
			auto error = errno;
			if (error != ENOENT)
				throw new FileException(path, error);
			auto target = buildPath(realPath(dirName(path)), baseName(path));
			writeFileAtomically(target, contents, description, Nullable!uint.init);
		}
	}

	private void writeFileAtomically(string path, string contents, string description, Nullable!uint mode)
	{
		import core.stdc.errno : EEXIST, errno;
		import core.sys.posix.fcntl : O_CLOEXEC, O_CREAT, O_DIRECTORY, O_EXCL, O_RDONLY, O_WRONLY, open;
		import core.sys.posix.sys.stat : fchmod;
		import core.sys.posix.unistd : close, fsync;
		import core.stdc.stdio : fclose, fflush, fwrite;
		import core.sys.posix.stdio : fdopen;
		import std.conv : octal;
		import std.exception : errnoEnforce;
		import std.file : FileException, remove, rename;
		import std.path : buildPath, dirName;
		import std.string : toStringz;
		import std.uuid : randomUUID;

		auto parent = dirName(path);
		auto directoryFd = open(parent.toStringz, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
		if (directoryFd < 0)
			throw new FileException(path, errno);
		scope (exit) close(directoryFd);
		int fd;
		string temporaryPath;
		while (true)
		{
			temporaryPath = buildPath(parent, ".cydo-write-" ~ randomUUID().toString());
			fd = open(temporaryPath.toStringz, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
				mode.isNull ? octal!666 : octal!600);
			if (fd >= 0)
				break;
			auto error = errno;
			if (error != EEXIST)
				throw new FileException(path, error);
		}
		scope (failure) if (temporaryPath !is null) remove(temporaryPath);

		auto stream = fdopen(fd, "wb");
		if (stream is null)
		{
			auto error = errno;
			close(fd);
			throw new FileException(path, error);
		}
		scope (exit) if (stream !is null) fclose(stream);
		auto label = description ~ " file " ~ path;
		errnoEnforce(fwrite(contents.ptr, 1, contents.length, stream) == contents.length,
			"Write " ~ label);
		errnoEnforce(fflush(stream) == 0, "Flush " ~ label);
		if (!mode.isNull)
			errnoEnforce(fchmod(fd, mode.get) == 0, "Set permissions for " ~ label);
		errnoEnforce(fsync(fd) == 0, "Sync " ~ label);
		auto closeResult = fclose(stream);
		stream = null;
		errnoEnforce(closeResult == 0, "Close " ~ label);
		rename(temporaryPath, path);
		temporaryPath = null;
		errnoEnforce(fsync(directoryFd) == 0, "Sync directory for " ~ label);
	}

	void writeNewPrivateFile(string path, string content, string description)
	{
		import core.sys.posix.fcntl : O_CLOEXEC, O_CREAT, O_EXCL, O_WRONLY, open;
		import core.sys.posix.sys.stat : S_IRUSR, S_IWUSR;
		import core.sys.posix.unistd : close, writeFd = write;
		import std.exception : errnoEnforce;
		import std.file : remove;
		import std.string : toStringz;

		auto fd = open(path.toStringz, O_CLOEXEC | O_CREAT | O_EXCL | O_WRONLY, S_IRUSR | S_IWUSR);
		errnoEnforce(fd >= 0, "Create " ~ description ~ " " ~ path);
		scope (failure) remove(path);
		{
			scope (failure) close(fd);
			while (content.length > 0)
			{
				auto written = writeFd(fd, content.ptr, content.length);
				errnoEnforce(written > 0, "Write " ~ description ~ " " ~ path);
				content = content[written .. $];
			}
		}
		errnoEnforce(close(fd) == 0, "Close " ~ description ~ " " ~ path);
	}

	bool isReadableRegularFile(string path)
	{
		import core.stdc.errno : EACCES, ENOENT, ENOTDIR, errno;
		import core.sys.posix.sys.stat : S_ISREG, stat, stat_t;
		import core.sys.posix.unistd : R_OK, access;
		import std.exception : errnoEnforce;
		import std.string : toStringz;

		auto name = path.toStringz;
		stat_t info;
		if (stat(name, &info) == 0)
		{
			if (!S_ISREG(info.st_mode))
				return false;
			if (access(name, R_OK) == 0)
				return true;
		}
		errnoEnforce(errno == ENOENT || errno == ENOTDIR || errno == EACCES,
			"Cannot access default sandbox read path " ~ path);
		return false;
	}
}
else version (Windows)
{
	public import cydo.foundation.platform.windows_fs : realPath, userConfigDir, userStateDir,
		attributesAreDirectory, fileKindNoFollow, inspectPathNoFollow, canSearchDirectory,
		inspectPathWithBirthTime, makePrivateDirectory, readLink, symlink, fileIdentity,
		readRegularFile, writePrivateFileAtomically, writeFileThroughLinksAtomically, writeNewPrivateFile,
		pathExists, pathIsDirectory, pathIsFile, pathSize;
}

// O_PATH and /proc/self/fd pin the inode while restoring permissions on Linux.
version (linux)
/// Create a private directory without changing the permissions of an existing entry.
void makePrivateDirectory(string path)
{
	import core.stdc.errno : EEXIST, errno;
	import core.sys.posix.fcntl : O_CLOEXEC, O_DIRECTORY, O_NOFOLLOW, O_PATH, open;
	import core.sys.posix.sys.stat : chmod, fstat, mkdir, stat_t;
	import core.sys.posix.unistd : close;
	import std.conv : octal, to;
	import std.exception : enforce, errnoEnforce;
	import std.path : buildPath;
	import std.string : toStringz;

	auto name = path.toStringz;
	if (mkdir(name, octal!700) != 0)
	{
		errnoEnforce(errno == EEXIST, "Cannot create " ~ path);
		return;
	}

	// Restore owner bits masked by umask on the pinned directory inode.
	auto fd = open(name, O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
	errnoEnforce(fd >= 0, "Cannot open " ~ path);
	scope (exit) close(fd);
	stat_t metadata;
	errnoEnforce(fstat(fd, &metadata) == 0, "Cannot inspect " ~ path);
	enforce(metadata.st_uid == currentUserId(), "Unexpected owner for " ~ path);
	if ((metadata.st_mode & octal!7777) != octal!700)
		errnoEnforce(chmod(buildPath("/proc/self/fd", fd.to!string).toStringz, octal!700) == 0,
			"Cannot set permissions for " ~ path);
}

version (linux)
{
	// Linux statx ABI.
	private struct StatxTimestamp
	{
		long seconds;
		uint nanoseconds;
		int reserved;
	}

	private struct Statx
	{
		uint mask;
		uint blockSize;
		ulong attributes;
		uint links;
		uint uid;
		uint gid;
		ushort mode;
		ushort reserved;
		ulong inode;
		ulong size;
		ulong blocks;
		ulong attributesMask;
		StatxTimestamp accessTime;
		StatxTimestamp birthTime;
		StatxTimestamp changeTime;
		StatxTimestamp modificationTime;
		uint rdevMajor;
		uint rdevMinor;
		uint devMajor;
		uint devMinor;
		ulong[14] remaining;
	}

	static assert(Statx.birthTime.offsetof == 80 && Statx.devMajor.offsetof == 136
		&& Statx.sizeof == 256);
	private enum STATX_BTIME = 0x0800;
	private enum STATX_TYPE = 0x0001;
	private enum STATX_INO = 0x0100;
	private enum STATX_SIZE = 0x0200;
	private extern(C) int statx(int dirfd, const(char)* path, int flags, uint mask,
		Statx* info) nothrow @nogc;

	bool inspectPathWithBirthTime(string path, out BirthFileMetadata metadata)
	{
		import core.stdc.errno : ENOENT, errno;
		import core.sys.posix.fcntl : AT_FDCWD, AT_SYMLINK_NOFOLLOW;
		import std.exception : enforce;
		import std.file : FileException;
		import std.string : toStringz;

		Statx info;
		enum basicMask = STATX_TYPE | STATX_INO | STATX_SIZE;
		if (statx(AT_FDCWD, path.toStringz, AT_SYMLINK_NOFOLLOW, basicMask | STATX_BTIME, &info) != 0)
		{
			auto error = errno;
			if (error == ENOENT) return false;
			throw new FileException(path, error);
		}
		enforce((info.mask & basicMask) == basicMask, "Disk usage metadata unavailable for " ~ path);
		enforce((info.mask & STATX_BTIME) != 0, "Disk usage birth time unavailable for " ~ path);
		metadata = BirthFileMetadata(kindFromMode(info.mode), info.size,
			makedev(info.devMajor, info.devMinor), info.inode,
			info.birthTime.seconds, info.birthTime.nanoseconds);
		return true;
	}

	// Linux dev_t encoding shared by glibc and musl.
	private ulong makedev(uint major, uint minor) pure nothrow @nogc
	{
		return ((cast(ulong) major & 0xfffff000) << 32) | ((major & 0xfff) << 8)
			| ((cast(ulong) minor & 0xffffff00) << 12) | (minor & 0xff);
	}

	unittest
	{
		assert(makedev(8, 1) == 0x0801);
		assert(makedev(0x12345abc, 0x89abcdef) == 0x1234589abcdabcefUL);
	}
}

version (Posix)
@("Bounded file reads distinguish absence from exact regular-file text")
unittest
{
	import std.file : write;
	import std.path : buildPath;
	import cydo.foundation.testing : TestDir;

	auto scratch = TestDir("bounded-read");
	auto path = buildPath(scratch.path, "STATUS.md");
	enum limit = 64 * 1024;
	alias Kind = BoundedFileRead.Kind;
	assert(readBoundedRegularFileNoFollow(path, limit).kind == Kind.absent);

	write(path, "");
	auto empty = readBoundedRegularFileNoFollow(path, limit);
	assert(empty.kind == Kind.text && empty.text == "" && empty.text !is null);

	enum content = "# Status\n\nWork in progress.\n";
	write(path, content);
	auto result = readBoundedRegularFileNoFollow(path, limit);
	assert(result.kind == Kind.text && result.text == content);
}

version (Posix)
@("Bounded file reads refuse symlinks, directories and FIFOs")
unittest
{
	import core.sys.posix.sys.stat : mkfifo;
	import std.algorithm : canFind;
	import std.conv : octal;
	import std.file : write;
	import std.path : buildPath;
	import std.string : toStringz;
	import cydo.foundation.testing : TestDir;

	auto scratch = TestDir("bounded-read");
	auto target = buildPath(scratch.path, "target");
	auto link = buildPath(scratch.path, "link");
	auto fifo = buildPath(scratch.path, "fifo");
	enum limit = 64 * 1024;
	alias Kind = BoundedFileRead.Kind;

	write(target, "target content");
	symlink(target, link);
	auto linked = readBoundedRegularFileNoFollow(link, limit);
	assert(linked.kind == Kind.problem && linked.problem.canFind("symbolic link"));

	auto directory = readBoundedRegularFileNoFollow(scratch.path, limit);
	assert(directory.kind == Kind.problem && directory.problem.canFind("not a regular file"));

	assert(mkfifo(fifo.toStringz, octal!600) == 0);
	auto pipe = readBoundedRegularFileNoFollow(fifo, limit);
	assert(pipe.kind == Kind.problem && pipe.problem.canFind("not a regular file"));
}

version (Posix)
@("Bounded file reads accept 64 KiB and reject one byte more")
unittest
{
	import std.array : replicate;
	import std.file : write;
	import std.path : buildPath;
	import cydo.foundation.testing : TestDir;

	auto scratch = TestDir("bounded-read");
	auto path = buildPath(scratch.path, "STATUS.md");
	enum limit = 64 * 1024;
	alias Kind = BoundedFileRead.Kind;

	auto content = "x".replicate(limit);
	write(path, content);
	auto boundary = readBoundedRegularFileNoFollow(path, limit);
	assert(boundary.kind == Kind.text && boundary.text == content);

	write(path, content ~ "x");
	auto oversized = readBoundedRegularFileNoFollow(path, limit);
	assert(oversized.kind == Kind.problem && oversized.problem == "is 65 KiB, over the 64 KiB limit");
}
