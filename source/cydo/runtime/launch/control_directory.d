module cydo.runtime.launch.control_directory;

version (Posix)
{
	import core.stdc.errno : ENOENT, errno;
	import cydo.foundation.platform.fs : currentUserId, inspectPathNoFollow, FileKind, PathMetadata;
}
import cydo.runtime.launch.sandbox_materialization : makePrivateDirectory, runtimeDir;
import cydo.runtime.launch.types : RuntimeDirBase;
import std.conv : octal;
import std.exception : enforce, errnoEnforce;
import std.path : buildPath, dirName;

package(cydo):

string controlDirectory(RuntimeDirBase runtimeBase)
{
	version (Windows)
		return buildPath(runtimeBase.parent, runtimeBase.name, "control");
	else
		return buildPath(runtimeDir(runtimeBase), "control");
}

string prepareControlDirectory(RuntimeDirBase runtimeBase)
{
	version (Windows)
		runtimeDir(runtimeBase);
	auto directory = controlDirectory(runtimeBase);
	checkDirectories(directory, true);
	return directory;
}

version (Posix)
bool checkDirectories(string directory, bool create)
{
	auto runtime = dirName(directory);
	PathMetadata metadata;
	errnoEnforce(inspectPathNoFollow(runtime, metadata) == 0, "Cannot inspect " ~ runtime);
	enforce!ControlError(metadata.kind == FileKind.directory && metadata.owner == currentUserId()
		&& !(metadata.mode & octal!22),
		"CyDo runtime directory must be owned by the current user and not writable by group or others: " ~ runtime);

	if (create)
		makePrivateDirectory(directory);
	if (inspectPathNoFollow(directory, metadata) != 0)
	{
		errnoEnforce(!create && errno == ENOENT, "Cannot inspect " ~ directory);
		return false;
	}
	enforce!ControlError(metadata.kind == FileKind.directory && metadata.owner == currentUserId()
		&& (metadata.mode & octal!7777) == octal!700,
		"CyDo control directory must be owned by the current user and have mode 0700: " ~ directory);
	return true;
}

else version (Windows)
bool checkDirectories(string directory, bool create)
{
	import cydo.foundation.platform.windows_fs : createPrivateDirectory, inspectPrivateDirectory, PrivateDirectory;

	auto runtime = dirName(directory);
	auto runtimeStatus = inspectPrivateDirectory(runtime);
	if (!create && runtimeStatus == PrivateDirectory.missing)
		return false;
	enforce!ControlError(runtimeStatus == PrivateDirectory.valid,
		"CyDo runtime directory must be owned by the current user and have a private DACL: " ~ runtime);

	auto status = inspectPrivateDirectory(directory);
	if (status == PrivateDirectory.missing)
	{
		if (!create)
			return false;
		createPrivateDirectory(directory);
		status = inspectPrivateDirectory(directory);
	}
	enforce!ControlError(status == PrivateDirectory.valid,
		"CyDo control directory must be owned by the current user and have a private DACL: " ~ directory);
	return true;
}

final class ControlError : Exception
{
	this(string message, string file = __FILE__, size_t line = __LINE__)
	{
		super(message, file, line);
	}
}

version (Posix) unittest // Both peers reject unsafe directories.
{
	import core.sys.posix.sys.stat : chmod, umask;
	import cydo.foundation.testing : TestDir;
	import std.exception : assertThrown;
	import std.file : rmdirRecurse, tempDir;
	import std.string : toStringz;
	import std.uuid : randomUUID;

	auto scratch = TestDir("w");
	auto root = scratch.path;
	auto directory = buildPath(root, "control");

	foreach (mode; [octal!720, octal!702])
	{
		assert(chmod(root.toStringz, mode) == 0);
		assertThrown(checkDirectories(directory, true));
		assertThrown(checkDirectories(directory, false));
	}
	assert(chmod(root.toStringz, octal!700) == 0);
	{
		auto previousUmask = umask(octal!777);
		scope (exit) umask(previousUmask);
		assert(checkDirectories(directory, true));
	}
	assert(checkDirectories(directory, false));
	assert(chmod(directory.toStringz, octal!750) == 0);
	assertThrown(checkDirectories(directory, true));
	assertThrown(checkDirectories(directory, false));
}
