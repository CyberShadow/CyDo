module cydo.runtime.storage.nix_roots;

import cydo.foundation.platform.features : Feature, requireFeature, unsupportedFeatureReason;

import cydo.runtime.storage.disk_usage : DiskSymlink;

immutable string nixClosureLabel = "Nix closure references (NAR bytes; may be GC roots)";

struct NixClosureEntry
{
	string[] linkPaths;
	string storePath;
	long closureSize;
}

struct NixClosureReport
{
	NixClosureEntry[] entries;
}

version (Windows)
	NixClosureReport reportNixClosures(DiskSymlink[] links, string storePrefix, string executable = null,
		int timeoutMs = 30_000)
	{
		throw new Exception(unsupportedFeatureReason(Feature.nixClosures, "nix_roots"));
	}

version (linux):

import core.sys.posix.stdlib : realpath;
import core.stdc.errno : errno, EACCES, ELOOP, ENOENT, ENOTDIR;
import core.stdc.stdlib : free;
import std.algorithm : startsWith;
import std.exception : errnoEnforce;
import std.json : JSONType, parseJSON;
import std.path : buildPath, dirName, isAbsolute;
import cydo.foundation.platform.process : executeDetachedWithTimeout;
import std.string : fromStringz, indexOf, toStringz;
import std.typecons : Nullable;

import cydo.runtime.launch.sandbox_renderer : resolveExecutablePath;

private Nullable!long parseClosureSize(string output, string target)
{
	try
	{
		auto value = parseJSON(output);
		if (value.type != JSONType.object || value.object.length != 1)
			throw new Exception("missing target key");
		auto item = target in value.object;
		if (item is null)
			throw new Exception("missing target key");
		if (item.type == JSONType.null_) return Nullable!long.init;
		if (item.type != JSONType.object || "closureSize" !in item.object)
			throw new Exception("missing closureSize");
		auto size = item.object["closureSize"];
		if (size.type != JSONType.integer || size.integer < 0)
			throw new Exception("invalid closureSize");
		return Nullable!long(size.integer);
	}
	catch (Exception e)
		throw new Exception("Invalid nix path-info response for " ~ target ~ ": " ~ e.msg);
}

NixClosureReport reportNixClosures(DiskSymlink[] links, string storePrefix, string executable = null,
	int timeoutMs = 30_000)
{
	requireFeature(Feature.nixClosures, "nix_roots");
	auto storePathPrefix = storePrefix ~ "/";
	NixClosureReport report;
	string[][string] targets;
	string[] orderedTargets;
	foreach (link; links)
	{
		auto path = isAbsolute(link.rawTarget) ? link.rawTarget
			: buildPath(dirName(link.linkPath), link.rawTarget);
		auto resolved = realpath(path.toStringz, null);
		if (resolved is null)
		{
			if (errno == ENOENT || errno == ELOOP || errno == ENOTDIR || errno == EACCES)
				continue;
			errnoEnforce(false, "realpath");
		}
		scope (exit) free(resolved);
		auto resolvedPath = resolved.fromStringz;
		if (!resolvedPath.startsWith(storePathPrefix)) continue;
		auto slash = resolvedPath[storePathPrefix.length .. $].indexOf('/');
		auto target = resolvedPath[0 .. slash < 0 ? $ : storePathPrefix.length + slash].idup;
		if (target !in targets) orderedTargets ~= target;
		targets[target] ~= link.linkPath;
	}
	if (orderedTargets.length == 0) return report;
	if (executable is null) executable = resolveExecutablePath("nix", null);
	if (executable.length == 0) return report;
	foreach (target; orderedTargets)
	{
		auto command = executeDetachedWithTimeout([executable, "--extra-experimental-features",
			"nix-command", "path-info", "-S", "--json", "--json-format", "1", target], timeoutMs);
		if (command.timedOut || command.status != 0) continue;
		auto size = parseClosureSize(command.output, target);
		if (size.isNull) continue;
		report.entries ~= NixClosureEntry(targets[target], target, size.get);
	}
	return report;
}
