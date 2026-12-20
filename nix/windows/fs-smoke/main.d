module cydo.fs_smoke;

import core.stdc.errno : EACCES, errno;
import core.sys.windows.windows : CloseHandle, CreateFileW, DeviceIoControl, ERROR_ACCESS_DENIED,
	ERROR_PRIVILEGE_NOT_HELD, FILE_ATTRIBUTE_DEVICE, FILE_ATTRIBUTE_DIRECTORY,
	FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
	GENERIC_WRITE, GetCurrentProcess, GetLastError, INVALID_HANDLE_VALUE, IO_REPARSE_TAG_MOUNT_POINT,
	OPEN_EXISTING, Sleep, TerminateProcess;
import core.sys.windows.winioctl : FSCTL_SET_REPARSE_POINT;
import core.thread : Thread;
import cydo.foundation.platform.directory : DirectoryChild, DirectoryChildKind, readFileOrDirectory;
import cydo.foundation.platform.fs : BirthFileMetadata, FileKind, PathMetadata, canSearchDirectory,
	fileIdentity, inspectPathNoFollow, inspectPathWithBirthTime, isMissingPathError,
	makePrivateDirectory, realPath, symlink, userConfigDir, userStateDir, writePrivateFileAtomically;
import cydo.foundation.platform.path : directoryEntryPaths, existingPathAttributes, expandAllTildes, expandTilde;
import cydo.foundation.platform.process : resolveExecutablePath;
import cydo.foundation.platform.windows_fs : windowsFileKind;
import cydo.runtime.config : AgentDriver;
import cydo.runtime.config.paths : userDatabasePath;
import cydo.runtime.launch.environment : resolveNativeHistoryProfile;
import cydo.runtime.launch.types : NativeHistoryRule, ResolvedSandbox;
import std.algorithm : canFind, find, startsWith;
import std.exception : collectException;
import std.file : FileException, mkdir, readText, remove, rmdir, write;
import std.path : absolutePath, buildPath;
import std.process : environment;
import std.stdio : writeln;
import std.utf : toUTF16, toUTF16z;

private void realPathsAndIdentity()
{
	auto expected = buildPath(realPath(absolutePath(".")), "Mixed Case Target");
	auto target = absolutePath("Mixed Case Target");
	auto caseVariant = absolutePath("mIXED cASE tARGET");
	auto junction = absolutePath("junction");

	assert(!expected.startsWith(`\\?\`), expected);
	foreach (path; [target, caseVariant, junction])
	{
		auto resolved = realPath(path);
		assert(resolved == expected, path ~ " resolved to " ~ resolved ~ ", expected " ~ expected);
		assert(fileIdentity(path) == fileIdentity(target), path);
	}
	assert(fileIdentity(target) != fileIdentity(absolutePath(".")));
}

private void noFollow()
{
	PathMetadata metadata;
	assert(inspectPathNoFollow("Mixed Case Target", metadata) == 0 && metadata.kind == FileKind.directory);
	assert(inspectPathNoFollow("junction", metadata) == 0 && metadata.kind == FileKind.symlink);
	auto targetAttributes = existingPathAttributes("junction");
	assert((targetAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0);
	assert((targetAttributes & FILE_ATTRIBUTE_REPARSE_POINT) == 0);
}

private void nonLinkReparseTags()
{
	enum cloudTag = 0x9000001Au; // IO_REPARSE_TAG_CLOUD
	assert(windowsFileKind(FILE_ATTRIBUTE_REPARSE_POINT, cloudTag) == FileKind.file);
	assert(windowsFileKind(FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY, cloudTag)
		== FileKind.directory);
	assert(windowsFileKind(FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE, cloudTag)
		== FileKind.other);
	writeln("Passed classification of non-link reparse tags");
}

private DirectoryChild listedChild(string directory, string name)
{
	auto listing = readFileOrDirectory(directory, 4096, 16);
	assert(listing.isDirectory, directory);
	auto matches = listing.directory.entries.find!(entry => entry.name == name);
	assert(matches.length, "Missing directory entry: " ~ name);
	return matches[0];
}

private void fileSymlinks()
{
	auto directory = absolutePath("File Links");
	mkdir(directory);
	auto target = absolutePath("File Link Target.txt");
	enum content = "symlink target";
	write(target, content);

	enum name = "file symlink.txt";
	auto link = buildPath(directory, name);
	try
		symlink(target, link);
	catch (FileException e)
	{
		if (e.errno != ERROR_PRIVILEGE_NOT_HELD)
			throw e;
		writeln("Skipped file symlink cases: builder lacks symlink creation privilege (Win32 ", e.errno, ")");
		return;
	}

	PathMetadata metadata;
	assert(inspectPathNoFollow(link, metadata) == 0 && metadata.kind == FileKind.symlink);
	auto live = listedChild(directory, name);
	assert(live.kind == DirectoryChildKind.file);
	assert(!live.size.isNull && live.size.get == content.length);
	assert(live.symlinkTarget == target, live.symlinkTarget);
	writeln("Passed no-follow inspection and target size of live file symlink");

	remove(target);
	auto dangling = listedChild(directory, name);
	assert(dangling.kind == DirectoryChildKind.brokenSymlink);
	assert(dangling.size.isNull);
	assert(dangling.symlinkTarget == target, dangling.symlinkTarget);
	writeln("Passed directory listing of dangling file symlink");
}

private void relativeDirectorySymlink()
{
	mkdir("Relative Links");
	auto directory = absolutePath(buildPath("Relative Links", "Nested"));
	mkdir(directory);
	auto link = buildPath(directory, "relative directory symlink");
	try
		symlink(buildPath("..", "..", "Mixed Case Target"), link);
	catch (FileException e)
	{
		if (e.errno != ERROR_PRIVILEGE_NOT_HELD)
			throw e;
		writeln("Skipped relative directory symlink: builder lacks symlink creation privilege (Win32 ",
			e.errno, ")");
		return;
	}

	auto expected = realPath(absolutePath("Mixed Case Target"));
	auto resolved = realPath(link);
	assert(resolved == expected, link ~ " resolved to " ~ resolved ~ ", expected " ~ expected);
	assert((existingPathAttributes(link) & FILE_ATTRIBUTE_DIRECTORY) != 0);
	writeln("Passed relative directory symlink resolution from a nested directory");
}

private void createJunctionWithoutPrintName(string path, string target)
{
	// Mount-point REPARSE_DATA_BUFFER with an NT substitute path and two UTF-16 terminators.
	struct MountPointHeader
	{
		uint tag;
		ushort dataLength, reserved;
		ushort substituteOffset, substituteLength, printOffset, printLength;
	}
	auto substitute = (`\??\` ~ target).toUTF16;
	auto substituteBytes = cast(ushort) (substitute.length * wchar.sizeof);
	auto header = MountPointHeader(IO_REPARSE_TAG_MOUNT_POINT, cast(ushort) (8 + substituteBytes + 4),
		0, 0, substituteBytes, cast(ushort) (substituteBytes + wchar.sizeof), 0);
	auto buffer = (cast(ubyte*) &header)[0 .. header.sizeof] ~ (cast(const(ubyte)[]) substitute) ~ new ubyte[4];

	mkdir(path);
	auto handle = CreateFileW(path.toUTF16z, GENERIC_WRITE, 0, null,
		OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS, null);
	if (handle == INVALID_HANDLE_VALUE)
		throw new FileException(path, GetLastError());
	scope (exit) CloseHandle(handle);

	uint returned;
	if (!DeviceIoControl(handle, FSCTL_SET_REPARSE_POINT, buffer.ptr, cast(uint) buffer.length,
		null, 0, &returned, null))
		throw new FileException(path, GetLastError());
}

private void junctionWithoutPrintName()
{
	auto directory = absolutePath("Junction Links");
	auto target = buildPath(realPath(absolutePath(".")), "Junction Target");
	mkdir(directory);
	mkdir(target);

	enum name = "junction without print name";
	auto link = buildPath(directory, name);
	createJunctionWithoutPrintName(link, target);
	auto live = listedChild(directory, name);
	assert(live.kind == DirectoryChildKind.directory);
	assert(live.symlinkTarget == target, live.symlinkTarget);
	writeln("Passed junction listing with empty print name");

	rmdir(target);
	auto dangling = listedChild(directory, name);
	assert(dangling.kind == DirectoryChildKind.brokenSymlink);
	assert(dangling.size.isNull);
	assert(dangling.symlinkTarget == target, dangling.symlinkTarget);
	assert(existingPathAttributes(link) == 0);
	assert((existingPathAttributes(link, false) & FILE_ATTRIBUTE_REPARSE_POINT) != 0);
	writeln("Passed dangling junction listing and follow/no-follow attributes");
}

private void missingDirectory()
{
	auto failure = collectException!FileException(directoryEntryPaths(absolutePath("absent parent/absent child")));
	assert(failure && isMissingPathError(failure.errno), failure ? failure.msg : "Expected a FileException");
	assert(!isMissingPathError(ERROR_PRIVILEGE_NOT_HELD));
	writeln("Passed classification of a native missing-directory error");
}

private void atomicReplace()
{
	auto path = absolutePath(buildPath("Atomic Replacement", "replacement.txt"));
	write(path, "old contents, longer than the replacement");
	auto original = fileIdentity(path);
	auto content = "new\r\n\0contents";
	writePrivateFileAtomically(path, content, "filesystem smoke");
	assert(readText(path) == content, "Expected exactly the replacement contents");
	assert(fileIdentity(path) != original, "Expected a new file at the destination");
}

private void deniedFilesystemAccess()
{
	auto directory = absolutePath("Denied Executables");
	uint nativeError;
	errno = 0;
	auto searchable = canSearchDirectory(directory, nativeError);
	auto searchErrno = errno;
	assert(!searchable, "Expected directory traverse access to be denied");
	assert(nativeError == ERROR_ACCESS_DENIED, "Expected native ERROR_ACCESS_DENIED for directory traversal");
	assert(searchErrno == EACCES, "Expected CRT EACCES for directory traversal");
	writeln("Passed native and CRT error codes for denied directory traversal");

	BirthFileMetadata metadata;
	auto failure = collectException!FileException(
		inspectPathWithBirthTime(buildPath(directory, "metadata-probe.exe"), metadata));
	assert(failure && failure.errno == ERROR_ACCESS_DENIED,
		failure ? failure.msg : "Expected a FileException for denied birth-time metadata");
	writeln("Passed native error code for denied birth-time metadata");
}

private void executableMetadataErrors()
{
	enum name = "metadata-probe.exe";
	auto denied = absolutePath("Denied Executables");
	auto accessible = absolutePath("Accessible Executables");
	auto explicitPath = buildPath(denied, name);
	auto fallback = buildPath(accessible, name);
	write(fallback, "accessible PATH candidate");
	string[string] env = ["PATH": denied ~ ";" ~ accessible];

	auto metadataError = collectException!FileException(existingPathAttributes(explicitPath));
	assert(metadataError && metadataError.errno == ERROR_ACCESS_DENIED,
		metadataError ? metadataError.msg : "Expected metadata access to be denied for " ~ explicitPath);
	assert(resolveExecutablePath(name, env) == fallback,
		"Expected PATH lookup to continue after the denied candidate");

	auto explicitError = collectException!FileException(resolveExecutablePath(explicitPath, env));
	assert(explicitError && explicitError.errno == ERROR_ACCESS_DENIED,
		explicitError ? explicitError.msg : "Expected explicit executable lookup to surface access denial");
	writeln("Passed PATH fallback and explicit executable metadata access denial");
}

private void nativeHistoryProfile()
{
	auto profile = absolutePath("Native History Profile");
	auto otherHome = absolutePath("Unrelated Home");
	auto overrideRoot = absolutePath("Explicit Codex Profile");
	auto rule = NativeHistoryRule(AgentDriver.codex, "CODEX_HOME", ".codex", null);
	ResolvedSandbox sandbox;
	environment.remove("CODEX_HOME");
	environment.remove("HOME");
	environment["USERPROFILE"] = profile;
	auto expected = buildPath(profile, ".codex");

	auto resolved = resolveNativeHistoryProfile(sandbox, rule);
	assert(resolved.root == expected && !resolved.rootFromEnv, resolved.root);

	environment["HOME"] = otherHome;
	resolved = resolveNativeHistoryProfile(sandbox, rule);
	assert(resolved.root == expected && !resolved.rootFromEnv, resolved.root);

	sandbox.env["CODEX_HOME"] = overrideRoot;
	resolved = resolveNativeHistoryProfile(sandbox, rule);
	assert(resolved.root == overrideRoot && resolved.rootFromEnv, resolved.root);
	sandbox.env.remove("CODEX_HOME");

	environment.remove("USERPROFILE");
	auto failure = collectException(resolveNativeHistoryProfile(sandbox, rule));
	assert(failure && failure.msg.canFind("USERPROFILE"),
		failure ? failure.msg : "Expected native history resolution to require USERPROFILE");
	writeln("Passed native history profile resolution with missing HOME, divergent HOME, an override, and missing USERPROFILE");
}

private void userPaths()
{
	auto roaming = absolutePath("Redirected Roaming");
	auto local = absolutePath("Redirected Local");
	auto profile = absolutePath("Redirected Profile");
	environment["APPDATA"] = roaming;
	environment["LOCALAPPDATA"] = local;
	environment["USERPROFILE"] = profile;
	environment["HOME"] = absolutePath("Unrelated Home");

	assert(userConfigDir() == buildPath(roaming, "cydo"));
	assert(userStateDir() == buildPath(local, "cydo"));
	mkdir("data");
	write(buildPath("data", "cydo.db"), "legacy database in the current directory");
	assert(userDatabasePath() == buildPath(local, "cydo", "cydo.db"));
	assert(expandTilde("~") == profile);
	assert(expandTilde(`~\nested directory`) == buildPath(profile, "nested directory"));
	assert(expandTilde("relative") == "relative");

	environment.remove("APPDATA");
	auto noConfig = collectException(userConfigDir());
	assert(noConfig && noConfig.msg.canFind("APPDATA"));
	environment.remove("LOCALAPPDATA");
	auto noState = collectException(userStateDir());
	assert(noState && noState.msg.canFind("LOCALAPPDATA"));
	auto noDatabase = collectException(userDatabasePath());
	assert(noDatabase && noDatabase.msg.canFind("LOCALAPPDATA"));
	environment.remove("USERPROFILE");
	auto noProfile = collectException(expandTilde("~"));
	assert(noProfile && noProfile.msg.canFind("USERPROFILE"));
}

private void sandboxEnvTildes()
{
	auto home = absolutePath("Unrelated Home");
	environment.remove("USERPROFILE");
	assert(expandAllTildes("plain value", home) == "plain value");
	auto noProfile = collectException(expandAllTildes("prefix=~/child", home));
	assert(noProfile && noProfile.msg.canFind("USERPROFILE"));

	auto profile = absolutePath("Sandbox Profile");
	environment["USERPROFILE"] = profile;
	assert(expandAllTildes("~", home) == profile);
	assert(expandAllTildes(`one=~/one;two=~\two`, home) == "one=" ~ profile ~ "/one;two=" ~ profile ~ `\two`);
	writeln("Passed sandbox environment tilde expansion with missing and redirected USERPROFILE");
}

void main()
{
	// A host-side build cancellation does not stop the Windows process.
	auto watchdog = new Thread({
		Sleep(20_000);
		TerminateProcess(GetCurrentProcess(), 124);
	});
	watchdog.isDaemon = true;
	watchdog.start();

	realPathsAndIdentity();
	writeln("Passed junction and case-variant real paths and identity");
	noFollow();
	writeln("Passed follow and no-follow inspection of junction");
	nonLinkReparseTags();
	junctionWithoutPrintName();
	fileSymlinks();
	relativeDirectorySymlink();
	missingDirectory();
	atomicReplace();
	writeln("Passed atomic replacement");
	makePrivateDirectory(absolutePath("private-directory"));
	makePrivateDirectory(absolutePath("reused-private-directory"));
	deniedFilesystemAccess();
	executableMetadataErrors();
	nativeHistoryProfile();
	userPaths();
	writeln("Passed redirected and missing user paths, including the database");
	sandboxEnvTildes();
}
