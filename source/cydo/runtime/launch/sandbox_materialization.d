module cydo.runtime.launch.sandbox_materialization;

version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;

import std.exception : enforce;
import std.file : SpanMode, dirEntries, exists, isDir, isFile, readText,
	remove, rmdirRecurse, tempDir, write;
import std.logger : warningf;
import std.path : buildPath, dirName, isAbsolute;
import std.process : environment;

version (linux) import cydo.foundation.platform.fs : currentGroupId, currentUserId;

import cydo.runtime.launch.environment : effectiveChildEnvValue;
import cydo.runtime.launch.types : ResolvedSandbox, RuntimeDirBase;

/// Remove temp files created during sandbox setup.
void cleanup(ref ResolvedSandbox sandbox)
{
	foreach (path; sandbox.tempFiles)
	{
		try
			remove(path);
		catch (Exception e)
			warningf("sandbox: failed to remove temp file %s: %s", path, e.msg);
	}
	sandbox.tempFiles = null;
}

package(cydo) final class RuntimeDirectoryError : Exception
{
	this(string message)
	{
		super(message);
	}
}

version (linux)
/// Select the runtime parent and name without accessing the filesystem.
RuntimeDirBase selectRuntimeDirBase(string xdg, uint uid = currentUserId()) pure
{
	return xdg.length > 0 ? RuntimeDirBase(xdg, "cydo")
		: RuntimeDirBase("/tmp", tmpRuntimeDirName(uid));
}

version (linux) unittest
{
	assert(selectRuntimeDirBase("", 1234) == RuntimeDirBase("/tmp", "cydo-1234"));
	assert(selectRuntimeDirBase("/run/user/1234", 1234) == RuntimeDirBase("/run/user/1234", "cydo"));
	assert(selectRuntimeDirBase("/tmp", 1234) == RuntimeDirBase("/tmp", "cydo"));
}

version (Windows)
RuntimeDirBase selectRuntimeDirBase(string)
{
	import cydo.foundation.platform.fs : userStateDir;

	return RuntimeDirBase(userStateDir(), "runtime");
}

/// Materialize the CyDo runtime directory under the selected base.
string runtimeDir(RuntimeDirBase runtimeBase)
{
	auto base = runtimeBase.parent;
	version (Windows)
	{
		import cydo.foundation.platform.windows_fs : createPrivateDirectory;

		if (!exists(base))
			createPrivateDirectory(base);
		auto path = buildPath(base, runtimeBase.name);
		if (!exists(path))
			createPrivateDirectory(path);
		return path;
	}
	else
	{
		if (runtimeBase.name == "cydo" && !exists(base))
		{
			auto parent = dirName(base);
			if (!exists(parent) || !isDir(parent))
				throw new RuntimeDirectoryError("XDG_RUNTIME_DIR requires an existing parent directory: "
					~ parent ~ " (for " ~ base ~ ")");
			makePrivateDirectory(base);
		}
		auto path = buildPath(base, runtimeBase.name);
		if (!exists(path))
			makePrivateDirectory(path);
		return path;
	}
}

public import cydo.foundation.platform.fs : makePrivateDirectory;

string taskTemporaryParent()
{
	version (Windows)
	{
		import cydo.foundation.platform.fs : userStateDir;

		auto parent = userStateDir();
		makePrivateDirectory(parent);
		return parent;
	}
	else
		return tempDir();
}

version (linux)
string sharedTmpBasePath(string directory, uint uid = currentUserId()) pure
{
	import std.conv : to;

	return buildPath(directory, "cydo-shared-tmp-" ~ uid.to!string);
}

else version (Windows)
string sharedTmpBasePath(string directory)
{
	return buildPath(directory, "cydo-shared-tmp");
}

version (linux)
/// Return the base directory for sandboxed tasks' shared /tmp trees.
/// Deliberately not under $XDG_RUNTIME_DIR: /run/user/<uid> is a small tmpfs
/// unsuited to bulk /tmp data.
string sharedTmpBaseDir(string directory)
{
	import core.stdc.errno : EEXIST, errno;
	import core.sys.posix.fcntl : O_CLOEXEC, O_DIRECTORY, O_NOFOLLOW, O_PATH, open;
	import core.sys.posix.sys.stat : S_ISDIR, chmod, fstat, mkdir, stat_t;
	import core.sys.posix.sys.types : mode_t;
	import core.sys.posix.unistd : close;
	import std.conv : octal, to;
	import std.exception : enforce, errnoEnforce;
	import std.string : toStringz;

	auto base = sharedTmpBasePath(directory);
	auto basez = base.toStringz;
	auto operatorGuidance = "; remove or fix it: " ~ base;
	if (mkdir(basez, cast(mode_t) octal!700) != 0 && errno != EEXIST)
		errnoEnforce(false, "Cannot create shared task /tmp base" ~ operatorGuidance);

	// O_PATH can pin a base made unreadable by a restrictive umask.
	auto fd = open(basez, O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
	errnoEnforce(fd >= 0, "Cannot securely open shared task /tmp base" ~ operatorGuidance);
	scope(exit) close(fd);

	stat_t fdMetadata = void;
	errnoEnforce(fstat(fd, &fdMetadata) == 0,
		"Cannot inspect opened shared task /tmp base" ~ operatorGuidance);
	enforce(S_ISDIR(fdMetadata.st_mode),
		"Shared task /tmp base is not a real directory" ~ operatorGuidance);
	enforce(fdMetadata.st_uid == currentUserId(),
		"Shared task /tmp base has unexpected owner" ~ operatorGuidance);

	// O_PATH descriptors cannot use fchmod. This procfs descriptor reference
	// resolves to the pinned inode, never the mutable base pathname.
	auto fdPath = buildPath("/proc/self/fd", fd.to!string);
	errnoEnforce(chmod(fdPath.toStringz, cast(mode_t) octal!700) == 0,
		"Cannot set shared task /tmp base permissions" ~ operatorGuidance);
	errnoEnforce(fstat(fd, &fdMetadata) == 0,
		"Cannot inspect opened shared task /tmp base" ~ operatorGuidance);
	enforce(fdMetadata.st_uid == currentUserId(),
		"Shared task /tmp base has unexpected owner" ~ operatorGuidance);
	enforce((fdMetadata.st_mode & octal!7777) == octal!700,
		"Shared task /tmp base has insecure permissions" ~ operatorGuidance);
	return base;
}

else version (Windows)
string sharedTmpBaseDir(string directory)
{
	auto base = sharedTmpBasePath(directory);
	makePrivateDirectory(base);
	return base;
}

version (linux)
string tmpRuntimeDirName(uint uid = currentUserId()) pure
{
	import std.conv : to;
	return "cydo-" ~ uid.to!string;
}

private enum taskTmpDirPrefix = "cydo-task-";

private string taskTmpDirName(int tid)
{
	import std.conv : to;

	return taskTmpDirPrefix ~ tid.to!string;
}

bool isTaskTmpDirName(string name)
{
	import std.algorithm : startsWith;
	import std.conv : ConvException, to;

	if (!name.startsWith(taskTmpDirPrefix))
		return false;

	int tid;
	try
		tid = name[taskTmpDirPrefix.length .. $].to!int;
	catch (ConvException)
		return false;
	return tid >= 0 && name == taskTmpDirName(tid);
}

/// Return the task-owned child of a tree's shared temporary directory.
string taskTmpHostPath(string sharedTmpPath, int tid)
{
	return buildPath(sharedTmpPath, taskTmpDirName(tid));
}

/// Return the path used by the launched process for its task-owned directory.
string taskTmpAgentPath(string sharedTmpPath, int tid, bool isolateFilesystem)
{
	return taskTmpHostPath(isolateFilesystem ? "/tmp" : sharedTmpPath, tid);
}

/// Return path to a guaranteed-empty file for ro-bind mounts.
version (linux)
package(cydo.runtime.launch) string emptyFilePath(RuntimeDirBase runtimeBase)
{
	auto path = buildPath(runtimeDir(runtimeBase), "empty-file");

	// If it exists as a directory, remove it
	if (exists(path) && isDir(path))
		rmdirRecurse(path);

	if (!exists(path) || !isFile(path))
		write(path, "");

	return path;
}

/// Create a temp file containing the current user's /etc/passwd entry.
version (linux)
string createPasswdTempFile(string accountDir, lazy string tempPath = tempDir())
{
	import std.string : lineSplitter;

	auto path = buildPath(accountDir, "passwd");
	if (!exists(path))
		return "";

	auto user = environment.get("USER", "");
	if (user.length == 0)
		return "";

	auto content = readText(path);
	auto prefix = user ~ ":";

	foreach (line; content.lineSplitter())
	{
		if (line.length > prefix.length && line[0 .. prefix.length] == prefix)
			return writeTempFile(tempPath, "cydo-passwd-", line ~ "\n");
	}

	return "";
}

/// Create a temp file containing the current user's relevant /etc/group entries.
/// Includes the user's primary group (matched by GID) and any supplementary
/// groups where the username appears in the member list.
version (linux)
string createGroupTempFile(string accountDir, lazy string tempPath = tempDir())
{
	import std.conv : to;
	import std.string : lineSplitter, split;

	auto path = buildPath(accountDir, "group");
	if (!exists(path))
		return "";

	auto user = environment.get("USER", "");
	if (user.length == 0)
		return "";

	auto primaryGid = to!string(currentGroupId());
	auto content = readText(path);

	string result;
	foreach (line; content.lineSplitter())
	{
		auto fields = line.split(":");
		if (fields.length < 3)
			continue;
		// Primary group match by GID (field index 2)
		if (fields[2] == primaryGid)
		{
			result ~= line ~ "\n";
			continue;
		}
		// Supplementary group: user appears in member list (field index 3)
		if (fields.length >= 4)
		{
			foreach (member; fields[3].split(","))
				if (member == user)
				{
					result ~= line ~ "\n";
					break;
				}
		}
	}

	if (result.length == 0)
		return "";

	return writeTempFile(tempPath, "cydo-group-", result);
}

/// Select the global config files Git would read in the child environment.
version (linux)
string[] globalGitConfigSources(const ref ResolvedSandbox sandbox)
{
	auto global = effectiveChildEnvValue(sandbox, "GIT_CONFIG_GLOBAL");
	if (global.present)
	{
		validateGitConfigSource("GIT_CONFIG_GLOBAL", global.value);
		return [global.value];
	}

	auto home = effectiveChildEnvValue(sandbox, "HOME");
	if (home.present)
		validateGitConfigSource("HOME", home.value);

	auto xdg = effectiveChildEnvValue(sandbox, "XDG_CONFIG_HOME");
	string[] sources;
	if (xdg.value.length > 0)
	{
		validateGitConfigSource("XDG_CONFIG_HOME", xdg.value);
		sources ~= buildPath(xdg.value, "git", "config");
	}
	else if (home.present)
		sources ~= buildPath(home.value, ".config", "git", "config");
	if (home.present)
		sources ~= buildPath(home.value, ".gitconfig");
	return sources;
}

version (linux)
private void validateGitConfigSource(string variable, string value)
{
	import std.algorithm : canFind, splitter;

	enforce(isAbsolute(value), "Effective " ~ variable ~ " must be an absolute path");
	enforce(!value.canFind("//") && !value.splitter('/').canFind(".."),
		"Effective " ~ variable ~ " path '" ~ value ~ "' must not contain '..' components or '//'");
}

version (linux)
pure string gitConfigOverlayContent(const string[] includes, string name, string email)
{
	string content;
	if (includes.length > 0)
	{
		content = "[include]\n";
		foreach (path; includes)
			content ~= "\tpath = " ~ gitConfigQuote(path) ~ "\n";
	}

	content ~= "[user]\n";
	if (name.length > 0)
		content ~= "\tname = " ~ gitConfigQuote(name) ~ "\n";
	if (email.length > 0)
		content ~= "\temail = " ~ gitConfigQuote(email) ~ "\n";
	return content ~ "\tsigningkey =\n[commit]\n\tgpgsign = false\n";
}

version (linux)
string createGitConfigOverlay(RuntimeDirBase runtimeBase, const string[] includes,
	string name, string email)
{
	import cydo.foundation.platform.fs : realPath;

	auto physicalRuntime = realPath(runtimeDir(runtimeBase));
	return writeTempFile(physicalRuntime, "cydo-gitconfig-",
		gitConfigOverlayContent(includes, name, email));
}

version (linux)
private pure string gitConfigQuote(string value)
{
	import std.array : replace;

	return "\"" ~ value.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", "\\n") ~ "\"";
}

private:

/// Write content to a temp file and return its path.
version (linux)
string writeTempFile(string dir, string prefix, string content)
{
	import core.sys.posix.stdlib : mkstemp;
	import core.sys.posix.unistd : close, writeFd = write;
	import std.exception : errnoEnforce;

	auto templateName = (buildPath(dir, prefix ~ "XXXXXX") ~ '\0').dup;
	auto fd = mkstemp(templateName.ptr);
	errnoEnforce(fd >= 0, "Create sandbox temporary file in " ~ dir);

	auto path = templateName[0 .. $ - 1].idup;
	scope (failure) remove(path);
	{
		scope (failure) close(fd);
		while (content.length > 0)
		{
			auto written = writeFd(fd, content.ptr, content.length);
			errnoEnforce(written > 0, "Write sandbox temporary file " ~ path);
			content = content[written .. $];
		}
	}
	errnoEnforce(close(fd) == 0, "Close sandbox temporary file " ~ path);
	return path;
}

version (linux):

unittest // Materialize both runtime directory names below the selected base.
{
	import std.conv : octal, to;
	import std.file : getAttributes;

	auto fixture = TestDir("rt");
	auto xdg = buildPath(fixture.path, "xdg");
	auto fallback = fixture.sub("fallback");
	auto fallbackName = "cydo-" ~ currentUserId().to!string;

	assert(tmpRuntimeDirName() == fallbackName);
	foreach (base, name; [xdg: "cydo", fallback: fallbackName])
	{
		auto expected = buildPath(base, name);
		assert(!exists(expected));
		assert(runtimeDir(RuntimeDirBase(base, name)) == expected);
		assert(isDir(expected));
		assert((getAttributes(expected) & octal!7777) == octal!700);
	}
	assert((getAttributes(xdg) & octal!7777) == octal!700);
}

// A restrictive process umask must not prevent a newly created shared base
// from receiving its required private permissions.
unittest
{
	import core.sys.posix.sys.stat : umask;
	import std.conv : octal, to;
	import std.file : getAttributes;

	auto fixture = TestDir("st");
	auto base = buildPath(fixture.path, "cydo-shared-tmp-" ~ currentUserId().to!string);

	auto originalUmask = umask(octal!777);
	scope (exit) umask(originalUmask);

	assert(sharedTmpBaseDir(fixture.path) == base);
	assert(isDir(base));
	assert((getAttributes(base) & octal!7777) == octal!700);
	assert(umask(octal!777) == octal!777);
}

// A permissive base owned by the current user is normalized to the required
// private permissions.
unittest
{
	import std.conv : octal, to;
	import std.file : getAttributes, setAttributes;

	auto fixture = TestDir("st");
	auto base = fixture.sub("cydo-shared-tmp-" ~ currentUserId().to!string);
	setAttributes(base, octal!777);
	assert((getAttributes(base) & octal!7777) == octal!777);

	assert(sharedTmpBaseDir(fixture.path) == base);
	assert((getAttributes(base) & octal!7777) == octal!700);
}

// A symlink at the shared base must be rejected without touching its target.
unittest
{
	import std.conv : octal, to;
	import std.exception : assertThrown;
	import std.file : getAttributes, isSymlink, setAttributes, symlink;

	auto fixture = TestDir("st");
	auto base = buildPath(fixture.path, "cydo-shared-tmp-" ~ currentUserId().to!string);
	auto target = fixture.sub("target");
	setAttributes(target, octal!755);
	symlink(target, base);

	assertThrown!Exception(sharedTmpBaseDir(fixture.path));
	assert(isSymlink(base));
	assert((getAttributes(target) & octal!7777) == octal!755);
}

unittest // Select Git config sources from the effective child environment.
{
	auto env = ScopedEnv(["HOME": "/h", "XDG_CONFIG_HOME": null, "GIT_CONFIG_GLOBAL": null]);
	ResolvedSandbox sandbox;
	enum defaults = ["/h/.config/git/config", "/h/.gitconfig"];
	assert(globalGitConfigSources(sandbox) == defaults);

	{
		auto xdg = ScopedEnv(["XDG_CONFIG_HOME": "/x"]);
		assert(globalGitConfigSources(sandbox) == ["/x/git/config", "/h/.gitconfig"]);
		sandbox.isolate_environment = true;
		assert(globalGitConfigSources(sandbox) == defaults);
		sandbox.env["XDG_CONFIG_HOME"] = "/s";
		assert(globalGitConfigSources(sandbox) == ["/s/git/config", "/h/.gitconfig"]);
		sandbox.env["XDG_CONFIG_HOME"] = "";
		assert(globalGitConfigSources(sandbox) == defaults);
		sandbox.env["GIT_CONFIG_GLOBAL"] = "/g";
		assert(globalGitConfigSources(sandbox) == ["/g"]);
	}

	sandbox.env.remove("GIT_CONFIG_GLOBAL");
	sandbox.isolate_environment = false;
	auto global = ScopedEnv(["GIT_CONFIG_GLOBAL": "/inherited"]);
	assert(globalGitConfigSources(sandbox) == ["/inherited"]);
}

unittest // Reject source paths that cannot retain their meaning in an include.
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	ResolvedSandbox sandbox;
	sandbox.isolate_environment = true;
	sandbox.env["HOME"] = "/h";
	foreach (path; ["relative", ""])
	{
		sandbox.env["GIT_CONFIG_GLOBAL"] = path;
		auto error = collectException(globalGitConfigSources(sandbox));
		assert(error !is null && error.msg.canFind("GIT_CONFIG_GLOBAL"));
	}
	sandbox.env.remove("GIT_CONFIG_GLOBAL");
	foreach (path; ["relative", ""])
	{
		sandbox.env["HOME"] = path;
		auto error = collectException(globalGitConfigSources(sandbox));
		assert(error !is null && error.msg.canFind("HOME"));
	}
	sandbox.env["HOME"] = "/h";
	sandbox.env["XDG_CONFIG_HOME"] = "relative";
	auto error = collectException(globalGitConfigSources(sandbox));
	assert(error !is null && error.msg.canFind("XDG_CONFIG_HOME"));
}

unittest // Identify the effective variable and value when rejecting noncanonical paths.
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	foreach (variable; ["HOME", "XDG_CONFIG_HOME", "GIT_CONFIG_GLOBAL"])
		foreach (path; ["/config/../git", "/config//git"])
		{
			ResolvedSandbox sandbox;
			sandbox.isolate_environment = true;
			sandbox.env["HOME"] = "/home/test";
			sandbox.env[variable] = path;

			auto error = collectException(globalGitConfigSources(sandbox));
			assert(error !is null, "Accepted " ~ variable ~ "=" ~ path);
			assert(error.msg.canFind(variable) && error.msg.canFind(path), error.msg);
		}
}

unittest // Preserve include order and quote paths and configured identities.
{
	auto content = gitConfigOverlayContent(["/first", "/a b\"c\nd"],
		`a "b" \c #d ;e`, "test@example.invalid");
	assert(content == "[include]\n\tpath = \"/first\"\n"
		~ "\tpath = " ~ `"/a b\"c\nd"` ~ "\n"
		~ "[user]\n\tname = " ~ `"a \"b\" \\c #d ;e"` ~ "\n"
		~ "\temail = \"test@example.invalid\"\n\tsigningkey =\n[commit]\n\tgpgsign = false\n");
}

unittest // Generate only the identity fields supplied by the caller.
{
	enum signing = "\tsigningkey =\n[commit]\n\tgpgsign = false\n";
	assert(gitConfigOverlayContent(null, "", "") == "[user]\n" ~ signing);
	assert(gitConfigOverlayContent(null, "Name", "") == "[user]\n\tname = \"Name\"\n" ~ signing);
	assert(gitConfigOverlayContent(null, "", "mail@example.invalid")
		== "[user]\n\temail = \"mail@example.invalid\"\n" ~ signing);
}

unittest // Overlay generation does not inspect the host config's type, mode, or bytes.
{
	import std.file : mkdir, rmdir, setAttributes;

	auto scratch = TestDir("sm");
	auto home = scratch.sub("home");
	auto hostConfig = buildPath(home, ".gitconfig");
	auto env = ScopedEnv(["HOME": home, "XDG_CONFIG_HOME": null, "GIT_CONFIG_GLOBAL": null]);
	ResolvedSandbox sandbox;
	auto runtime = RuntimeDirBase(scratch.path, "cydo");
	auto render = () {
		auto path = createGitConfigOverlay(runtime, globalGitConfigSources(sandbox), "", "");
		scope (exit) remove(path);
		return readText(path);
	};

	auto baseline = render();
	mkdir(hostConfig);
	assert(render() == baseline);
	rmdir(hostConfig);
	write(hostConfig, "[user]\n\tname = Host\n");
	setAttributes(hostConfig, 0);
	assert(render() == baseline);
	remove(hostConfig);
	write(hostConfig, "\xEF\xBB\xBF# caf\xE9\n");
	assert(render() == baseline);
}
