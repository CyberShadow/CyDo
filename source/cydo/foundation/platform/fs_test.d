module cydo.foundation.platform.fs_test;

version (unittest):
version (Posix):

import core.stdc.errno : EACCES, ENOENT;
import core.sys.posix.sys.stat : chmod;
import core.sys.posix.unistd : geteuid;
import std.algorithm : canFind;
import std.conv : octal;
import std.exception : collectException, errnoEnforce;
import std.file : FileException, SpanMode, dirEntries, exists, getAttributes, readText, write;
import std.path : buildPath;
import std.range : walkLength;
import std.string : toStringz;

import cydo.foundation.platform.fs : FileKind, fileKindNoFollow, readLink, realPath,
	symlink, writeFileThroughLinksAtomically;
import cydo.foundation.testing : TestDir;

@("Atomic replacement preserves file mode and leaves no temporary file")
unittest
{
	auto scratch = TestDir("atomic-write");
	auto path = buildPath(scratch.path, "instructions.md");
	write(path, "old instructions");
	errnoEnforce(chmod(path.toStringz, octal!640) == 0, path);

	writeFileThroughLinksAtomically(path, "new instructions", "agent instructions");

	assert(readText(path) == "new instructions");
	assert((getAttributes(path) & octal!7777) == octal!640);
	assert(dirEntries(scratch.path, SpanMode.shallow).walkLength == 1);
}

@("Atomic replacement follows a relative symlink into another directory")
unittest
{
	auto scratch = TestDir("atomic-symlink");
	auto target = buildPath(scratch.sub("target"), "instructions.md");
	auto link = buildPath(scratch.sub("links"), "AGENTS.md");
	auto linkText = buildPath("..", "target", "instructions.md");
	write(target, "old instructions");
	symlink(linkText, link);

	writeFileThroughLinksAtomically(link, "new instructions", "agent instructions");

	assert(readText(target) == "new instructions");
	assert(fileKindNoFollow(link) == FileKind.symlink);
	assert(readLink(link) == linkText);
}

@("Atomic write creates a missing file")
unittest
{
	auto scratch = TestDir("atomic-create");
	auto path = buildPath(scratch.path, "AGENTS.md");

	writeFileThroughLinksAtomically(path, "new instructions", "agent instructions");

	assert(readText(path) == "new instructions");
}

@("Atomic write rejects a dangling symlink and leaves it intact")
unittest
{
	auto scratch = TestDir("atomic-dangling");
	auto target = buildPath(scratch.path, "missing.md");
	auto link = buildPath(scratch.path, "AGENTS.md");
	symlink(target, link);

	auto error = collectException!FileException(
		writeFileThroughLinksAtomically(link, "new instructions", "agent instructions"));

	assert(error !is null && error.errno == ENOENT);
	assert(error.msg.canFind(link), error.msg);
	assert(fileKindNoFollow(link) == FileKind.symlink);
	assert(readLink(link) == target);
	assert(!exists(target));
}

@("Atomic write reports a read-only target directory without changing the original")
unittest
{
	if (geteuid() == 0)
		return;

	auto scratch = TestDir("atomic-read-only");
	auto targetDir = realPath(scratch.sub("target"));
	auto target = buildPath(targetDir, "instructions.md");
	auto link = buildPath(scratch.path, "AGENTS.md");
	write(target, "original instructions");
	symlink(target, link);
	errnoEnforce(chmod(targetDir.toStringz, octal!555) == 0, targetDir);
	scope (exit) errnoEnforce(chmod(targetDir.toStringz, octal!700) == 0, targetDir);

	auto error = collectException!FileException(
		writeFileThroughLinksAtomically(link, "new instructions", "agent instructions"));

	assert(error !is null && error.errno == EACCES);
	assert(error.msg.canFind(target), error.msg);
	assert(readText(target) == "original instructions");
	assert(fileKindNoFollow(link) == FileKind.symlink);
	assert(readLink(link) == target);
}
