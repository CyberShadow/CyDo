module cydo.runtime.storage.nix_roots;

import core.sys.posix.poll : POLLIN, poll, pollfd;
import core.sys.posix.signal : SIGKILL;
import core.sys.posix.stdlib : realpath;
import core.sys.posix.unistd : read;
import core.stdc.errno : errno, EACCES, EINTR, ELOOP, ENOENT, ENOTDIR;
import core.stdc.stdlib : free;
import core.time : MonoTime, msecs;
import std.algorithm : startsWith;
import std.exception : errnoEnforce;
import std.json : JSONType, parseJSON;
import std.path : buildPath, dirName, isAbsolute;
import std.process : pipe, tryWait, wait, kill;
import cydo.foundation.process : spawnDetached;
import std.stdio : File;
import std.string : fromStringz, indexOf, toStringz;
import std.typecons : Nullable;

import cydo.runtime.launch.sandbox_renderer : resolveExecutablePath;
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

private struct CommandResult
{
	int status;
	string output;
	bool timedOut;
}

private CommandResult runNix(string executable, string target, int timeoutMs)
{
	auto stdoutPipe = pipe();
	auto stderrPipe = pipe();
	auto pid = spawnDetached([executable, "--extra-experimental-features", "nix-command",
		"path-info", "-S", "--json", "--json-format", "1", target],
		File("/dev/null"), stdoutPipe.writeEnd, stderrPipe.writeEnd);
	stdoutPipe.writeEnd.close();
	stderrPipe.writeEnd.close();
	auto deadline = MonoTime.currTime + timeoutMs.msecs;
	CommandResult result;
	bool finished;
	bool stdoutEOF;
	bool stderrEOF;
	while (!finished || !stdoutEOF || !stderrEOF)
	{
		if (MonoTime.currTime >= deadline)
		{
			if (!finished)
			{
				kill(pid, SIGKILL);
				wait(pid);
			}
			result.timedOut = true;
			break;
		}
		pollfd[2] descriptors = [
			pollfd(stdoutEOF ? -1 : stdoutPipe.readEnd.fileno, POLLIN, 0),
			pollfd(stderrEOF ? -1 : stderrPipe.readEnd.fileno, POLLIN, 0),
		];
		if (poll(descriptors.ptr, descriptors.length, 20) > 0)
		{
			foreach (index, descriptor; descriptors)
			{
				if (descriptor.revents == 0) continue;
				char[4096] buffer;
				auto count = read(descriptor.fd, buffer.ptr, buffer.length);
				if (count > 0)
				{
					if (index == 0) result.output ~= buffer[0 .. count];
				}
				else if (count == 0)
				{
					if (index == 0) stdoutEOF = true;
					else stderrEOF = true;
				}
				else if (errno == EINTR) continue;
				else errnoEnforce(false, "read from nix pipe");
			}
		}
		if (!finished)
		{
			auto state = tryWait(pid);
			if (state.terminated)
			{
				finished = true;
				result.status = state.status;
			}
		}
	}
	stdoutPipe.readEnd.close();
	stderrPipe.readEnd.close();
	return result;
}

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
		auto command = runNix(executable, target, timeoutMs);
		if (command.timedOut || command.status != 0) continue;
		auto size = parseClosureSize(command.output, target);
		if (size.isNull) continue;
		report.entries ~= NixClosureEntry(targets[target], target, size.get);
	}
	return report;
}
