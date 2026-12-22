module cydo.server.legacy_task_dirs;

import std.conv : to;
import std.file : SpanMode, dirEntries, isSymlink;
import std.path : baseName, buildPath;

import cydo.foundation.platform.fs : attributesAreDirectory, realPath;
import cydo.foundation.platform.path : existingPathAttributes;
import cydo.foundation.system.known_messages : tryParseStrictPositiveInt;
import cydo.runtime.config : WorkspaceConfig;

package(cydo.server):

struct LegacyTaskDirs
{
	string workspace;
	string legacyRoot;
	size_t count;
	string command;
	string conflictingRoot;
}

LegacyTaskDirs[] findLegacyTaskDirs(const(WorkspaceConfig)[] workspaces, string dataDir,
	scope bool delegate(int) isKnownTask)
{
	auto tasksRoot = buildPath(dataDir, "tasks");
	string[][string] destinations;
	foreach (ref workspace; workspaces)
		destinations[workspace.root] ~= buildPath(tasksRoot, workspace.name);

	LegacyTaskDirs[] result;
	foreach (ref workspace; workspaces)
	{
		auto roots = workspace.root in destinations;
		if (roots is null)
			continue;
		auto newRoots = *roots;
		destinations.remove(workspace.root);

		auto legacyRoot = buildPath(workspace.root, ".cydo", "tasks");
		if (!attributesAreDirectory(existingPathAttributes(legacyRoot)))
			continue;

		auto symlinkTarget = isSymlink(legacyRoot) ? realPath(legacyRoot) : null;
		if (symlinkTarget.length && existingPathAttributes(newRoots[0]) != 0 && realPath(newRoots[0]) == symlinkTarget)
			continue;

		size_t count;
		foreach (entry; dirEntries(legacyRoot, SpanMode.shallow))
		{
			int tid;
			auto name = baseName(entry.name);
			if (entry.isDir && tryParseStrictPositiveInt(name, tid) && tid > 0
				&& to!string(tid) == name && isKnownTask(tid))
				count++;
		}
		if (count == 0)
			continue;

		auto found = LegacyTaskDirs(workspace.name, legacyRoot, count);
		foreach (newRoot; newRoots)
		{
			if (existingPathAttributes(newRoot, false) != 0)
			{
				found.conflictingRoot = newRoot;
				break;
			}
		}
		version (Posix)
			if (found.conflictingRoot is null)
				found.command = legacyMigrationCommand(LegacyState(legacyRoot, newRoots, symlinkTarget));
		result ~= found;
	}
	return result;
}

version (Posix)
{
	struct LegacyState
	{
		string legacyRoot;
		string[] newRoots;
		string symlinkTarget;
	}

	/// A command to paste into an interactive shell, so it must never exit it.
	string legacyMigrationCommand(LegacyState state)
	{
		import std.algorithm : map;
		import std.array : array, join;
		import std.path : dirName;
		import std.process : escapeShellFileName;

		auto legacyRoot = escapeShellFileName(state.legacyRoot);
		auto newRoots = state.newRoots.map!escapeShellFileName.array;
		auto newRoot = newRoots[0];
		auto checks = newRoots.map!(root => "[ -e " ~ root ~ " ] || [ -L " ~ root ~ " ]").join(" ||\n   ");
		auto move = state.symlinkTarget.length == 0;

		string[] steps = ["mkdir -p " ~ escapeShellFileName(dirName(state.newRoots[0]))];
		if (move)
			steps ~= [
				"mv " ~ legacyRoot ~ " " ~ newRoot,
				"ln -s " ~ newRoot ~ " " ~ legacyRoot,
			];
		else
			steps ~= "ln -s " ~ escapeShellFileName(state.symlinkTarget) ~ " " ~ newRoot;
		foreach (aliasRoot; newRoots[1 .. $])
			steps ~= "ln -s " ~ newRoot ~ " " ~ aliasRoot;
		// Last, so that a failed repair cannot keep any link from being made.
		if (move)
			steps ~= "for wt in " ~ newRoot ~ `/*/worktree; do
    if [ -e "$wt/.git" ]; then
      git -C "$wt" worktree repair || echo "Repair failed: $wt" >&2
    fi
  done`;

		return "if " ~ checks ~ "; then\n"
			~ "  echo 'Nothing changed: a destination already exists.' >&2\n"
			~ "else\n"
			~ "  " ~ steps.join(" &&\n  ") ~ "\n"
			~ "fi";
	}
}
