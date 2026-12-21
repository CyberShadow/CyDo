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

	string legacyMigrationCommand(LegacyState state)
	{
		import std.algorithm : map;
		import std.array : array;
		import std.path : dirName;
		import std.process : escapeShellFileName;

		auto legacyRoot = escapeShellFileName(state.legacyRoot);
		auto newRoots = state.newRoots.map!escapeShellFileName.array;
		auto newRoot = newRoots[0];
		auto tasksRoot = escapeShellFileName(dirName(state.newRoots[0]));
		string command;
		foreach (destination; newRoots)
			command ~= "[ ! -e " ~ destination ~ " ] && [ ! -L " ~ destination ~ " ] && ";
		auto move = state.symlinkTarget.length == 0;
		if (move)
			command ~= "( r=" ~ legacyRoot ~ "; n=" ~ newRoot
				~ `; failed=0; set --; for wt in "$r"/*/worktree; do if [ -e "$wt/.git" ]; then if common=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir); then set -- "$@" "$common" "$n/${wt#"$r"/}"; else failed=1; fi; fi; done; `;
		command ~= "mkdir -p " ~ tasksRoot ~ " && ";
		if (move)
			command ~= `mv "$r" "$n" && ln -s "$n" "$r"`;
		else
			command ~= "ln -s " ~ escapeShellFileName(state.symlinkTarget) ~ " " ~ newRoot;
		foreach (aliasRoot; newRoots[1 .. $])
			command ~= " && ln -s " ~ newRoot ~ " " ~ aliasRoot;
		if (move)
			command ~= ` && { while [ "$#" -gt 0 ]; do git --git-dir="$1" worktree repair "$2" || failed=1; shift 2; done; exit "$failed"; }; )`;
		return command;
	}
}
