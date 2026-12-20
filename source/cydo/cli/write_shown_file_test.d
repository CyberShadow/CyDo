module cydo.cli.write_shown_file_test;

version (unittest):

import std.algorithm : canFind;
import std.file : isSymlink, readText, write;
import std.path : buildPath;
import std.stdio : File;

import cydo.cli.program : runWriteShownFile;
import cydo.foundation.platform.fs : realPath, symlink;
import cydo.foundation.testing : TestDir;
import cydo.workflow.show : shownFileTag;

private auto writeShownFile(string path, string tag, bool absent, string text)
{
	auto input = File.tmpfile();
	auto output = File.tmpfile();
	auto diagnostics = File.tmpfile();
	input.rawWrite(text);
	input.rewind();
	auto status = runWriteShownFile(path, tag, absent, input, output, diagnostics);
	output.rewind();
	diagnostics.rewind();
	static struct Result
	{
		int status;
		string output;
		string diagnostics;
	}
	return Result(status, output.readln(), diagnostics.readln());
}

private string tagFor(string text)
{
	return shownFileTag(cast(immutable(ubyte)[]) text);
}

unittest // A matching tag replaces the bytes and returns the new tag.
{
	auto dir = TestDir("shown-write");
	auto path = buildPath(dir.path, "config.yaml");
	write(path, "old");
	auto result = writeShownFile(path, tagFor("old")[1 .. $ - 1], false, "new\n");
	assert(result.status == 0, result.diagnostics);
	assert(result.output == tagFor("new\n") ~ "\n");
	assert(readText(path) == "new\n");

	auto stale = writeShownFile(path, tagFor("old")[1 .. $ - 1], false, "stale");
	assert(stale.status == 2);
	assert(readText(path) == "new\n");
}

unittest // The absence precondition creates the file only once.
{
	auto dir = TestDir("shown-create");
	auto path = buildPath(dir.path, "task-types.yaml");
	auto result = writeShownFile(path, null, true, "task_types: {}\n");
	assert(result.status == 0, result.diagnostics);
	assert(result.output == tagFor("task_types: {}\n") ~ "\n");
	assert(writeShownFile(path, null, true, "replacement").status == 2);
	assert(readText(path) == "task_types: {}\n");
}

unittest // A write follows the link and leaves it in place.
{
	auto dir = TestDir("shown-link");
	auto target = buildPath(dir.path, "target");
	auto path = buildPath(dir.path, "config.yaml");
	write(target, "old");
	symlink("target", path);
	auto result = writeShownFile(path, tagFor("old")[1 .. $ - 1], false, "new");
	assert(result.status == 0, result.diagnostics);
	assert(isSymlink(path));
	assert(readText(target) == "new");
}

unittest // A dangling link and a directory cannot be saved as files.
{
	auto dir = TestDir("shown-invalid");
	auto link = buildPath(dir.path, "dangling");
	symlink("missing", link);
	auto dangling = writeShownFile(link, null, true, "new");
	assert(dangling.status == 1 && dangling.diagnostics.canFind(link));
	assert(isSymlink(link));
	auto directory = writeShownFile(dir.path, null, true, "new");
	assert(directory.status == 1 && directory.diagnostics.canFind("Expected a regular file"));
}

unittest // Permission errors name the resolved target.
{
	import core.sys.posix.sys.stat : chmod, S_IRUSR, S_IXUSR, S_IRGRP, S_IXGRP, S_IROTH, S_IXOTH, S_IRWXU;
	import core.sys.posix.unistd : geteuid;
	import std.exception : errnoEnforce;
	import std.string : toStringz;

	if (geteuid() == 0)
		return;
	auto dir = TestDir("shown-readonly");
	auto parent = dir.sub("read-only");
	auto target = buildPath(parent, "target");
	auto link = buildPath(dir.path, "config.yaml");
	write(target, "old");
	symlink(target, link);
	errnoEnforce(chmod(parent.toStringz, S_IRUSR | S_IXUSR | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH) == 0, parent);
	scope (exit) errnoEnforce(chmod(parent.toStringz, S_IRWXU) == 0, parent);
	auto result = writeShownFile(link, tagFor("old")[1 .. $ - 1], false, "new");
	assert(result.status == 1);
	assert(result.diagnostics.canFind(realPath(target) ~ " is read-only in this task's sandbox"),
		result.diagnostics);
	assert(readText(target) == "old");
}
