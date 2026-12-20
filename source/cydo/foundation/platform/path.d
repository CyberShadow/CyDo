module cydo.foundation.platform.path;

import std.exception : enforce;
import std.path : absolutePath, buildNormalizedPath;

import cydo.foundation.platform.fs : isMissingPathError, pathExists, pathIsDirectory, realPath;

version (Posix)
	public import std.path : expandTilde;
else version (Windows)
{
	string expandTilde(string path)
	{
		import cydo.foundation.platform.windows_fs : requiredProfilePath;

		if (!path.length || path[0] != '~' ||
			(path.length > 1 && path[1] != '/' && path[1] != '\\'))
			return path;
		return requiredProfilePath("USERPROFILE") ~ path[1 .. $];
	}
}

/// Expand literal profile path segments in a sandbox environment value.
package(cydo) string expandAllTildes(string value, lazy string home)
{
	import std.algorithm : canFind;
	import std.array : replace;

	version (Windows)
	{
		if (value == "~")
			return expandTilde(value);
		if (value.canFind("~/") || value.canFind(`~\`))
		{
			import std.regex : ctRegex, replaceAll;

			auto profile = expandTilde("~");
			return value.replaceAll!(match => profile ~ match.hit[1])(ctRegex!(`~[/\\]`));
		}
		return value;
	}
	else
	{
		auto profile = home;
		return profile.length ? value.replace("~/", profile ~ "/") : value;
	}
}

string absoluteExpandedPath(string path)
{
	import std.algorithm : canFind;
	enforce(!path.canFind('\0'), "path contains a NUL byte");
	return buildNormalizedPath(absolutePath(expandTilde(path)));
}

string canonicalProjectPath(string path)
{
	enforce(path.length > 0, "project path must not be empty");
	auto absolute = absoluteExpandedPath(path);
	enforce(pathExists(absolute) && pathIsDirectory(absolute), "project path must be an existing directory");
	return buildNormalizedPath(realPath(absolute));
}

string bestEffortProjectPathIdentity(string path)
{
	if (path.length == 0)
		return "";
	auto absolute = absoluteExpandedPath(path);
	if (pathExists(absolute) && pathIsDirectory(absolute))
		return canonicalProjectPath(path);
	return absolute;
}

/// Snapshot names without asking the directory iterator for lazy metadata.
string[] directoryEntryPaths(string path)
{
	import std.file : dirEntries, SpanMode;

	string[] paths;
	foreach (entry; dirEntries(path, SpanMode.shallow))
		paths ~= entry.name;
	return paths;
}

/// Obtain the file type of a path that may disappear between readdir and stat.
uint existingPathAttributes(string path, bool followLinks = true)
{
	import std.file : FileException;

	try
	{
		version (Windows)
		{
			import cydo.foundation.platform.windows_fs : pathAttributesNoFollow, targetMetadata;

			return followLinks ? targetMetadata(path).mode : pathAttributesNoFollow(path);
		}
		else
		{
			import std.file : getAttributes, getLinkAttributes;

			return followLinks ? getAttributes(path) : getLinkAttributes(path);
		}
	}
	catch (FileException e)
	{
		if (!isMissingPathError(e.errno))
			throw e;
		return 0;
	}
}

version (Posix) version (unittest)
{
	import cydo.foundation.testing : TestDir;
	import std.exception : assertThrown;
	import std.file : mkdirRecurse, remove, rmdirRecurse, symlink, write;
	import std.path : buildPath;

	unittest
	{
		auto scratch = TestDir("pa");
		auto root = realPath(scratch.path);

		auto project = buildPath(root, "project");
		auto projectLink = buildPath(root, "project-link");
		auto missing = buildPath(root, "missing", "project");
		auto missingWithComponents = buildPath(root, "missing", "..", "missing", "project");
		auto regularFile = buildPath(root, "file");
		mkdirRecurse(project);
		symlink(project, projectLink);
		write(regularFile, "file");

		auto canonical = canonicalProjectPath(project);
		assert(canonical == buildNormalizedPath(realPath(project)));
		assert(canonicalProjectPath(projectLink) == canonical);
		assert(canonicalProjectPath(project ~ "/") == canonical);
		assert(canonicalProjectPath(".") == buildNormalizedPath(realPath(absolutePath("."))));
		assertThrown!Exception(canonicalProjectPath(missingWithComponents));
		assertThrown!Exception(canonicalProjectPath(regularFile));
		assert(bestEffortProjectPathIdentity(missingWithComponents) ==
			buildNormalizedPath(absolutePath(missing)));
		assert(bestEffortProjectPathIdentity(regularFile) ==
			buildNormalizedPath(absolutePath(regularFile)));
	}
}
