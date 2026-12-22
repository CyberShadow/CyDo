module cydo.server.legacy_task_dirs_test;

version (unittest):

import std.algorithm : any, canFind, endsWith, filter, map, startsWith;
import std.array : array;
import std.file : SpanMode, dirEntries, exists, mkdirRecurse, readText, write;
import std.path : buildPath, dirName;

import cydo.foundation.json : jsonParse;
import cydo.foundation.testing : TestDir;
import cydo.protocol : NoticeLevel, NoticePartKind, NoticesListMessage;
import cydo.runtime.config : WorkspaceConfig;
import cydo.server.legacy_task_dirs : LegacyTaskDirs, findLegacyTaskDirs;
import cydo.server.notices : NoticeBoard, NoticeBoardHost;

@("Legacy detection counts only canonical directories for known tasks")
unittest
{
	auto scratch = TestDir("legacy");
	auto workspace = WorkspaceConfig(name: "local", root: buildPath(scratch.path, "ws"));
	auto data = buildPath(scratch.path, "data");
	auto legacy = buildPath(workspace.root, ".cydo", "tasks");
	mkdirRecurse(workspace.root);
	assert(findLegacyTaskDirs([workspace], data, tid => tid == 3 || tid == 5).length == 0);

	foreach (name; ["3", "12", "0012", "notes"])
		mkdirRecurse(buildPath(legacy, name));
	write(buildPath(legacy, "5"), "");
	auto found = findLegacyTaskDirs([workspace], data, tid => tid == 3 || tid == 5);
	assert(found.length == 1);
	assert(found[0].workspace == "local");
	assert(found[0].legacyRoot == legacy);
	assert(found[0].count == 1);
	auto twelve = findLegacyTaskDirs([workspace], data, tid => tid == 12);
	assert(twelve.length == 1 && twelve[0].count == 1);
	assert(findLegacyTaskDirs([workspace], data, tid => tid == 99).length == 0);
}

version (Posix)
{
	import std.file : isSymlink, readLink, symlink;
	import std.process : execute;
	import std.string : splitLines, strip;

	import cydo.foundation.platform.fs : PathMetadata, inspectPathNoFollow, realPath;
	import cydo.foundation.testing : checkedTestGit, initTestRepo, testGitEnvironment;
	import cydo.server.legacy_task_dirs : LegacyState, legacyMigrationCommand;

	private struct LegacyFixture
	{
		WorkspaceConfig workspace;
		string data, legacy, destination, physical;

		this(string root, bool linked = false)
		{
			workspace = WorkspaceConfig(name: "local", root: buildPath(root, "ws ' $"));
			data = buildPath(root, "data ' $");
			legacy = buildPath(workspace.root, ".cydo", "tasks");
			destination = buildPath(data, "tasks", "local");
			physical = linked ? buildPath(root, "volume ' $") : legacy;
			mkdirRecurse(buildPath(physical, "3"));
			if (linked)
			{
				mkdirRecurse(dirName(legacy));
				symlink("../../volume ' $", legacy);
			}
			write(buildPath(physical, "3", "output.md"), "task output");
		}

		LegacyTaskDirs[] detect()
		{
			return findLegacyTaskDirs([workspace], data, tid => tid == 3);
		}
	}

	@("Pure migration commands distinguish moves from links")
	unittest
	{
		enum guards = "[ ! -e /data/tasks/local ] && [ ! -L /data/tasks/local ] && ";
		auto move = legacyMigrationCommand(LegacyState("/ws/.cydo/tasks", ["/data/tasks/local"]));
		assert(move.startsWith(guards ~ "( r=/ws/.cydo/tasks; n=/data/tasks/local; "));
		assert(move.canFind(`git -C "$wt" rev-parse --path-format=absolute --git-common-dir`));
		assert(move.canFind(`mkdir -p /data/tasks && mv "$r" "$n" && ln -s "$n" "$r"`));
		assert(move.endsWith(`git --git-dir="$1" worktree repair "$2" || failed=1; shift 2; done; exit "$failed"; }; )`));
		assert(legacyMigrationCommand(LegacyState("/ws/.cydo/tasks", ["/data/tasks/local"], "/volume/tasks"))
			== guards ~ "mkdir -p /data/tasks && ln -s /volume/tasks /data/tasks/local");
	}

	@("Legacy detection consolidates shared destinations and checks conflicts")
	unittest
	{
		auto scratch = TestDir("legacy");
		auto fixture = LegacyFixture(scratch.path);
		auto aliasRoot = buildPath(fixture.data, "tasks", "alias");
		auto workspaces = [fixture.workspace, WorkspaceConfig(name: "alias", root: fixture.workspace.root)];
		auto found = findLegacyTaskDirs(workspaces, fixture.data, tid => tid == 3);
		assert(found.length == 1 && found[0].workspace == "local" && found[0].count == 1);
		import std.process : escapeShellFileName;
		auto quotedAlias = escapeShellFileName(aliasRoot);
		assert(found[0].command.canFind(" && [ ! -e " ~ quotedAlias
			~ " ] && [ ! -L " ~ quotedAlias ~ " ] && ( r="));
		assert(found[0].command.canFind(" && ln -s "
			~ escapeShellFileName(fixture.destination) ~ " " ~ quotedAlias ~ " && { while "));

		mkdirRecurse(aliasRoot);
		found = findLegacyTaskDirs(workspaces, fixture.data, tid => tid == 3);
		assert(found.length == 1 && found[0].command is null && found[0].conflictingRoot == aliasRoot);
	}

	@("Conflicting legacy destinations show manual merge instructions")
	unittest
	{
		foreach (linked; [false, true])
		{
			auto scratch = TestDir("legacy");
			auto fixture = LegacyFixture(scratch.path, linked);
			mkdirRecurse(fixture.destination);
			auto found = fixture.detect();
			assert(found.length == 1 && found[0].command is null);
			assert(found[0].conflictingRoot == fixture.destination);

			auto board = new NoticeBoard(NoticeBoardHost(broadcast: (string) {}));
			board.reportLegacyTaskDirs(found);
			auto snapshot = jsonParse!NoticesListMessage(board.listMessage());
			auto notice = snapshot.notices["legacy_task_dirs"];
			assert(notice.action_parts.any!(part => part.kind == NoticePartKind.text
				&& part.text.canFind("Merge them by hand")));
			assert(notice.action_parts.any!(part => part.kind == NoticePartKind.text
				&& part.text == "Workspace local:"));
			assert(notice.action_parts.filter!(part => part.kind == NoticePartKind.code)
				.map!(part => part.text).array == [fixture.legacy, fixture.destination, pinTemplate]);
		}
	}

	@("Both migration commands check all destinations before changing any path")
	unittest
	{
		foreach (linked; [false, true])
			foreach (conflictingWorkspace; ["local", "alias"])
			{
				auto scratch = TestDir("legacy");
				auto fixture = LegacyFixture(scratch.path, linked);
				auto aliasRoot = buildPath(fixture.data, "tasks", "alias");
				auto workspaces = [fixture.workspace, WorkspaceConfig(name: "alias", root: fixture.workspace.root)];
				auto found = findLegacyTaskDirs(workspaces, fixture.data, tid => tid == 3);
				assert(found.length == 1 && found[0].command.length);
				auto conflict = conflictingWorkspace == "local" ? fixture.destination : aliasRoot;
				auto absent = conflictingWorkspace == "local" ? aliasRoot : fixture.destination;
				mkdirRecurse(conflict);
				auto sentinel = buildPath(conflict, "sentinel");
				write(sentinel, "existing");
				auto result = execute(["sh", "-c", found[0].command]);
				assert(result.status == 1 && result.output == "", result.output);
				assert(isSymlink(fixture.legacy) == linked);
				if (linked)
					assert(readLink(fixture.legacy) == "../../volume ' $");
				assert(readText(buildPath(fixture.legacy, "3", "output.md")) == "task output");
				assert(!exists(absent));
				assert(readText(sentinel) == "existing");
				assert(dirEntries(conflict, SpanMode.shallow).array.length == 1);
			}
	}

	@("Dangling destination symlinks block both forms before changing the layout")
	unittest
	{
		foreach (linked; [false, true])
			foreach (conflictingWorkspace; ["local", "alias"])
			{
				auto scratch = TestDir("legacy");
				auto fixture = LegacyFixture(scratch.path, linked);
				auto aliasRoot = buildPath(fixture.data, "tasks", "alias");
				auto workspaces = [fixture.workspace, WorkspaceConfig(name: "alias", root: fixture.workspace.root)];
				auto found = findLegacyTaskDirs(workspaces, fixture.data, tid => tid == 3);
				assert(found.length == 1 && found[0].command.length);
				auto conflict = conflictingWorkspace == "local" ? fixture.destination : aliasRoot;
				auto absent = conflictingWorkspace == "local" ? aliasRoot : fixture.destination;
				mkdirRecurse(dirName(conflict));
				enum target = "missing-volume";
				symlink(target, conflict);

				auto blocked = findLegacyTaskDirs(workspaces, fixture.data, tid => tid == 3);
				assert(blocked.length == 1 && blocked[0].command is null);
				assert(blocked[0].conflictingRoot == conflict);
				auto result = execute(["sh", "-c", found[0].command]);
				assert(result.status == 1 && result.output == "", result.output);
				assert(isSymlink(fixture.legacy) == linked);
				assert(realPath(fixture.legacy) == fixture.physical);
				assert(readText(buildPath(fixture.legacy, "3", "output.md")) == "task output");
				PathMetadata metadata;
				assert(inspectPathNoFollow(absent, metadata) != 0);
				assert(readLink(conflict) == target && !exists(buildPath(dirName(conflict), target)));
			}
	}

	@("Form A repairs relative Git worktrees and links aliases despite a missing repository")
	unittest
	{
		import std.file : rename;
		import std.path : isAbsolute;

		auto gitEnv = testGitEnvironment();
		auto scratch = TestDir("legacy");
		auto fixture = LegacyFixture(scratch.path);
		fixture.data = buildPath(fixture.data, "nested");
		fixture.destination = buildPath(fixture.data, "tasks", "local");
		auto repo = buildPath(scratch.path, "repo");
		mkdirRecurse(repo);
		initTestRepo(gitEnv, repo);
		checkedTestGit(["-C", repo, "commit", "-qm", "seed", "--allow-empty"]);
		checkedTestGit(["-C", repo, "worktree", "add", "--detach",
			buildPath(fixture.legacy, "3", "worktree")]);
		rename(repo, repo ~ "-moved");

		auto healthyRepo = buildPath(scratch.path, "relative repo ' $");
		mkdirRecurse(healthyRepo);
		initTestRepo(gitEnv, healthyRepo);
		checkedTestGit(["-C", healthyRepo, "commit", "-qm", "seed", "--allow-empty"]);
		checkedTestGit(["-C", healthyRepo, "config", "worktree.useRelativePaths", "true"]);

		// Git writes the relative link from the physical checkout, even through a symlink.
		auto linkedTask = buildPath(fixture.legacy, "2");
		mkdirRecurse(linkedTask);
		auto taskLink = buildPath(scratch.path, "task-link");
		symlink(linkedTask, taskLink);
		foreach (taskDir; [taskLink, buildPath(fixture.legacy, "4")])
		{
			auto worktree = buildPath(taskDir, "worktree");
			checkedTestGit(["-C", healthyRepo, "worktree", "add", "--detach", worktree]);
			enum prefix = "gitdir: ";
			auto gitFile = readText(buildPath(worktree, ".git")).strip;
			assert(gitFile.startsWith(prefix) && !isAbsolute(gitFile[prefix.length .. $]), gitFile);
		}


		auto workspaces = [fixture.workspace,
			WorkspaceConfig(name: "first-alias", root: fixture.workspace.root),
			WorkspaceConfig(name: "second-alias", root: fixture.workspace.root)];
		auto found = findLegacyTaskDirs(workspaces, fixture.data, tid => tid == 3);
		assert(found.length == 1 && found[0].command.length);
		auto result = execute(["sh", "-c", found[0].command]);
		assert(result.status == 1 && result.output.canFind("fatal:"), result.output);
		foreach (ref workspace; workspaces)
		{
			auto root = buildPath(fixture.data, "tasks", workspace.name);
			assert(realPath(root) == fixture.destination);
			assert(readText(buildPath(root, "3", "output.md")) == "task output");
		}
		assert(realPath(fixture.legacy) == fixture.destination);
		auto registrations = checkedTestGit(["-C", healthyRepo, "worktree", "list", "--porcelain"]);
		foreach (tid; ["2", "4"])
		{
			auto physical = realPath(buildPath(fixture.destination, tid, "worktree"));
			foreach (root; [fixture.legacy, fixture.destination])
			{
				auto worktree = buildPath(root, tid, "worktree");
				assert(checkedTestGit(["-C", worktree, "status", "--short"]).length == 0);
				auto top = checkedTestGit(["-C", worktree, "rev-parse", "--show-toplevel"]).strip;
				assert(top == physical && registrations.splitLines.canFind("worktree " ~ top), registrations);
			}
		}
		assert(checkedTestGit(["-C", healthyRepo, "worktree", "prune", "-n", "-v", "--expire=now"]).length == 0);
	}

	@("Printed migration commands preserve real Git worktrees and task data")
	unittest
	{
		auto gitEnv = testGitEnvironment();
		foreach (linked; [false, true])
		{
			auto scratch = TestDir("legacy");
			auto fixture = LegacyFixture(scratch.path, linked);
			auto repo = fixture.workspace.root;
			initTestRepo(gitEnv, repo);
			checkedTestGit(["-C", repo, "commit", "-qm", "seed", "--allow-empty"]);
			// Git records the physical worktree, as it does when CyDo uses a symlinked root.
			auto oldWorktree = buildPath(realPath(fixture.legacy), "3", "worktree");
			checkedTestGit(["-C", repo, "worktree", "add", "--detach", oldWorktree]);

			PathMetadata before;
			assert(inspectPathNoFollow(fixture.physical, before) == 0);
			auto found = fixture.detect();
			assert(found.length == 1 && found[0].command.length);
			auto result = execute(["sh", "-c", found[0].command]);
			assert(result.status == 0, result.output);

			assert(isSymlink(fixture.legacy));
			assert(realPath(fixture.legacy) == realPath(fixture.destination));
			assert(readLink(fixture.legacy) == (linked ? "../../volume ' $" : fixture.destination));
			assert(isSymlink(fixture.destination) == linked);
			if (linked)
				assert(readLink(fixture.destination) == realPath(fixture.physical));
			PathMetadata after;
			assert(inspectPathNoFollow(realPath(fixture.destination), after) == 0);
			assert(after.device == before.device && after.inode == before.inode);
			foreach (root; [fixture.legacy, fixture.destination])
				assert(readText(buildPath(root, "3", "output.md")) == "task output");

			auto destinationWorktree = buildPath(fixture.destination, "3", "worktree");
			auto top = checkedTestGit(["-C", destinationWorktree, "rev-parse", "--show-toplevel"]).strip;
			auto registrations = checkedTestGit(["-C", repo, "worktree", "list", "--porcelain"]);
			assert(top == realPath(destinationWorktree));
			assert(registrations.splitLines.canFind("worktree " ~ top), registrations);
			assert(fixture.detect().length == 0);
		}
	}

	private enum pinTemplate = `task_dir: "{{ workspace_root }}/.cydo/tasks/{{ tid }}"`;

	@("Legacy task notices publish migration commands and log them on their own lines")
	unittest
	{
		import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

		final class WarningLogger : Logger
		{
			string[] warnings;

			this() { super(LogLevel.warning); }

			override protected void writeLogMsg(ref LogEntry entry) @safe
			{
				warnings ~= entry.msg.idup;
			}
		}

		auto logger = new WarningLogger;
		auto previous = stdThreadLocalLog;
		scope (exit) stdThreadLocalLog = previous;
		stdThreadLocalLog = logger;

		auto scratch = TestDir("legacy");
		auto first = LegacyFixture(buildPath(scratch.path, "one"));
		auto second = LegacyFixture(buildPath(scratch.path, "two"), true);
		second.workspace.name = "other";
		auto entries = first.detect() ~ second.detect();
		assert(entries.length == 2 && entries[0].command.length && entries[1].command.length);

		string[] broadcasts;
		auto board = new NoticeBoard(NoticeBoardHost(broadcast: (string payload) {
			broadcasts ~= payload;
		}));
		board.reportLegacyTaskDirs(entries);
		auto snapshot = jsonParse!NoticesListMessage(board.listMessage());
		auto notice = snapshot.notices["legacy_task_dirs"];
		assert(notice.level == NoticeLevel.warning);
		assert(notice.description.canFind("2 tasks"));
		assert(notice.action_parts.filter!(part => part.kind == NoticePartKind.code_block)
			.map!(part => part.text).array == [entries[0].command, entries[1].command]);
		assert(notice.action_parts.filter!(part => part.kind == NoticePartKind.code)
			.map!(part => part.text).array == [pinTemplate]);
		assert(logger.warnings.length == 1);
		foreach (entry; entries)
			assert(logger.warnings[0].canFind("\n" ~ entry.command ~ "\n"), logger.warnings[0]);

		board.reportLegacyTaskDirs([]);
		auto cleared = jsonParse!NoticesListMessage(board.listMessage());
		assert("legacy_task_dirs" !in cleared.notices);
		assert(broadcasts.length == 2 && broadcasts[1] == board.listMessage());
	}
}
