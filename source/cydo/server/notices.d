module cydo.server.notices;

import std.algorithm : sort;
import std.array : appender, join;
import std.format : format;
import std.logger : infof, warningf;
import std.typecons : Nullable;

import cydo.protocol : Notice, NoticeLevel, NoticePart, NoticePartKind;
import cydo.server.legacy_task_dirs : LegacyTaskDirs;
import cydo.mcp.tool_descriptions : ToolDescriptionViolation, mcpToolDescriptionMaxChars;
import cydo.web.snapshots : buildNoticesList;
import cydo.workflow.discovery.service : DiscoveryService, ImportFailure;

package(cydo):

private enum maxToolDescriptionNoticeViolations = 3;

package(cydo.server) string encodeNoticeKey(string key)
{
	auto encodedKey = appender!string();
	foreach (immutable ubyte b; cast(const(ubyte)[]) key)
		encodedKey.put(format!"%02x"(b));
	return encodedKey.data;
}

package(cydo.server) string mcpToolDescriptionLimitNoticeId(string projectPath, string taskType)
{
	return "mcp-tool-description-limit:" ~ encodeNoticeKey(projectPath) ~ ":" ~ taskType;
}

/// Code blocks get lines of their own, so they can be copied from the log.
private string noticePartsLogText(const NoticePart[] parts)
{
	string text;
	foreach (ref part; parts)
		final switch (part.kind)
		{
			case NoticePartKind.text:
			case NoticePartKind.code:
				text ~= part.text;
				break;
			case NoticePartKind.code_block:
				text ~= "\n" ~ part.text ~ "\n";
				break;
			case NoticePartKind.line_break:
				text ~= "\n";
				break;
		}
	return text;
}

private Notice buildMcpToolDescriptionLimitNotice(
	ToolDescriptionViolation[] violations)
{
	auto sortedViolations = violations.dup;
	sortedViolations.sort!((a, b) {
		if (a.actualChars != b.actualChars)
			return a.actualChars > b.actualChars;
		if (a.taskType != b.taskType)
			return a.taskType < b.taskType;
		return a.toolName < b.toolName;
	});

	string impact = "Largest violations: ";
	foreach (i, ref violation; sortedViolations[0 .. maxToolDescriptionNoticeViolations <
			sortedViolations.length ? maxToolDescriptionNoticeViolations :
			sortedViolations.length])
	{
		if (i > 0)
			impact ~= "; ";
		impact ~= format("%s/%s %s > %s", violation.taskType, violation.toolName,
			violation.actualChars, violation.maxChars);
	}

	return Notice(
		NoticeLevel.warning,
		format("Current task-type configuration renders oversized MCP tool descriptions over the %s-character limit.",
			mcpToolDescriptionMaxChars),
		impact,
		"Shorten user/project task-type guidance or move verbose guidance into system prompts.",
		"",
	);
}

struct NoticeBoardHost
{
	void delegate(string payload) broadcast;
}

final class NoticeBoard
{
	private NoticeBoardHost host;
	private Notice[string] active;

	this(NoticeBoardHost host)
	{
		this.host = host;
	}

	string listMessage()
	{
		return buildNoticesList(active);
	}

	const(Notice)* opBinaryRight(string op : "in")(string id)
	{
		return id in active;
	}

	void set(string id, Nullable!Notice n, bool logNotice = true)
	{
		if (!n.isNull)
		{
			auto newNotice = n.get();
			auto existing = id in active;
			if (existing !is null && *existing == newNotice)
				return;
			active[id] = newNotice;
			if (logNotice)
			{
				if (newNotice.level == NoticeLevel.alert || newNotice.level == NoticeLevel.warning)
				{
					auto action = newNotice.action_parts.length
						? noticePartsLogText(newNotice.action_parts)
						: newNotice.action;
					warningf("NOTICE [%s]: %s — %s — %s", id, newNotice.description, newNotice.impact, action);
				}
				else
					infof("NOTICE [%s]: %s", id, newNotice.description);
			}
			host.broadcast(listMessage());
		}
		else
		{
			if (id !in active)
				return;
			active.remove(id);
			host.broadcast(listMessage());
		}
	}

	/// Warn that every local user or process can control the server.
	void reportAuthDisabled()
	{
		set("auth_disabled", Nullable!Notice(Notice(
			level: NoticeLevel.warning,
			description: "Authentication is disabled.",
			impact: "Any local user or process that can reach the server can view and control all sessions.",
			action_parts: [
				NoticePart(NoticePartKind.text, "Unset "),
				NoticePart(NoticePartKind.code, "CYDO_AUTH"),
				NoticePart(NoticePartKind.text, " and run "),
				NoticePart(NoticePartKind.code, "cydo passwd"),
				NoticePart(NoticePartKind.text, " to enable authentication."),
			])));
	}

	void reportLegacyTaskDirs(LegacyTaskDirs[] legacyDirs)
	{
		enum id = "legacy_task_dirs";
		if (legacyDirs.length == 0)
		{
			set(id, Nullable!Notice.init);
			return;
		}

		enum lineBreak = NoticePart(NoticePartKind.line_break);
		size_t count;
		NoticePart[] action;
		version (Posix)
			action ~= NoticePart(NoticePartKind.text,
				"Stop CyDo first, and migrate before creating new tasks.");
		foreach (ref dir; legacyDirs)
		{
			count += dir.count;
			action ~= [
				lineBreak,
				NoticePart(NoticePartKind.text, "Workspace " ~ dir.workspace ~ ":"),
			];
			version (Posix)
			{
				if (dir.command.length)
					action ~= NoticePart(NoticePartKind.code_block, dir.command);
				else
					action ~= [
						NoticePart(NoticePartKind.text, " both of these directories hold tasks."),
						lineBreak,
						NoticePart(NoticePartKind.code, dir.legacyRoot),
						lineBreak,
						NoticePart(NoticePartKind.code, dir.conflictingRoot),
						lineBreak,
						NoticePart(NoticePartKind.text,
							"Merge them by hand into one directory and symlink the other path to it, or keep the old layout."),
						// A code block has a margin below it; give this entry the same gap.
						lineBreak,
					];
			}
			else
				action ~= [
					NoticePart(NoticePartKind.text, " legacy task directory "),
					NoticePart(NoticePartKind.code, dir.legacyRoot),
				];
		}
		action ~= [
			lineBreak,
			NoticePart(NoticePartKind.text, "To keep the old layout instead, set "),
			NoticePart(NoticePartKind.code, `task_dir: "{{ workspace_root }}/.cydo/tasks/{{ tid }}"`),
			NoticePart(NoticePartKind.text, " in config.yaml."),
		];
		set(id, Nullable!Notice(Notice(
			level: NoticeLevel.warning,
			description: format!"Task directories for %d tasks are still in the previous default location."(count),
			impact: "Until they are moved, those tasks cannot see their earlier notes, outputs or worktrees.",
			action_parts: action,
		)));
	}

	void reportDiscoveryFailures(string[string] errorsByWorkspace)
	{
		import std.algorithm : startsWith;

		enum prefix = "discovery:";
		foreach (id; active.keys)
			if (id.startsWith(prefix) && id[prefix.length .. $] !in errorsByWorkspace)
				set(id, Nullable!Notice.init);

		foreach (workspace, error; errorsByWorkspace)
			set(prefix ~ workspace, Nullable!Notice(Notice(NoticeLevel.warning,
				"Project discovery for workspace '" ~ workspace ~ "' is unavailable",
				"Projects in this workspace are not listed.", error)));
	}

	void reportImportFailures(ImportFailure[] failures)
	{
		import std.algorithm : startsWith;
		import std.conv : to;

		enum prefix = "import:";
		Notice[string] current;
		foreach (ref failure; failures)
		{
			auto id = prefix ~ encodeNoticeKey(DiscoveryService.groupKey(failure.driver, failure.profileRoot));
			current[id] = Notice(NoticeLevel.warning,
				"Importable " ~ to!string(failure.driver) ~ " sessions in " ~ failure.profileRoot ~ " cannot be listed",
				"Sessions from this profile may be missing from import.", failure.reason);
		}

		foreach (id; active.keys)
			if (id.startsWith(prefix) && id !in current)
				set(id, Nullable!Notice.init);

		foreach (id, ref notice; current)
			set(id, Nullable!Notice(notice));
	}

	void reportProjectTaskTypeLoad(string projectPath, string error, bool keptPrevious)
	{
		auto id = "task-types:" ~ encodeNoticeKey(projectPath);
		if (error is null)
			set(id, Nullable!Notice.init);
		else
			reportLoadFailure(id, "Task types for " ~ projectPath ~ " failed to load", error,
				keptPrevious);
	}

	void reportGlobalTaskTypeLoadFailure(string error)
	{
		warningf("Global task types rejected; keeping the previous version: %s", error);
		reportLoadFailure("task-types", "Global task types were not reloaded", error, true);
	}

	void reportLoadFailure(string id, string description, string error, bool keptPrevious)
	{
		auto impact = keptPrevious
			? "Keeping the previously loaded version."
			: "Tasks in this project cannot be started until this is fixed.";
		set(id, Nullable!Notice(Notice(NoticeLevel.alert, description, impact, error)),
			logNotice: false);
	}

	void reportMcpToolDescriptionLimit(string projectPath, string taskType,
		ToolDescriptionViolation[] violations)
	{
		auto id = mcpToolDescriptionLimitNoticeId(projectPath, taskType);
		if (violations.length == 0)
		{
			set(id, Nullable!Notice.init);
			return;
		}

		set(id, Nullable!Notice(buildMcpToolDescriptionLimitNotice(
			violations)));
	}

	void reportEntryAgentErrors(string workspace, string projectPath, string[] errors)
	{
		auto id = "task-types:entry-agents:" ~ encodeNoticeKey(workspace)
			~ ":" ~ encodeNoticeKey(projectPath);
		set(id, errors.length ? Nullable!Notice(Notice(NoticeLevel.warning,
			"Entry point agents could not be resolved",
			"These entry points lack a usable default agent.", errors.join("\n"))) : Nullable!Notice.init);
	}
}

unittest
{
	import std.algorithm : canFind;

	auto board = new NoticeBoard(NoticeBoardHost(broadcast: (string) {}));

	auto projectPath = "/tmp/project";
	auto taskType = "review";
	auto noticeId = mcpToolDescriptionLimitNoticeId(projectPath, taskType);
	auto expectedId = "mcp-tool-description-limit:2f746d702f70726f6a656374:review";
	assert(noticeId == expectedId);

	auto violations = [
		ToolDescriptionViolation("review", "Task", 2205, mcpToolDescriptionMaxChars),
		ToolDescriptionViolation("review", "SwitchMode", 2104,
			mcpToolDescriptionMaxChars),
		ToolDescriptionViolation("review", "Handoff", 2055,
			mcpToolDescriptionMaxChars),
		ToolDescriptionViolation("review", "AskUserQuestion", 2001,
			mcpToolDescriptionMaxChars),
	];

	board.reportMcpToolDescriptionLimit(projectPath, taskType, violations);
	auto stored = noticeId in board;
	assert(stored !is null);
	assert(stored.level == NoticeLevel.warning);
	assert(stored.description.canFind("oversized MCP tool descriptions"));
	assert(stored.description.canFind("2000-character limit"));
	assert(stored.impact
		== "Largest violations: review/Task 2205 > 2000; review/SwitchMode 2104 > 2000; review/Handoff 2055 > 2000");
	assert(!stored.impact.canFind("AskUserQuestion"));
	assert(stored.action
		== "Shorten user/project task-type guidance or move verbose guidance into system prompts.");
	assert(stored.action_kind == "");

	board.reportMcpToolDescriptionLimit(projectPath, taskType, []);
	assert((noticeId in board) is null);
}

unittest
{
	string[] broadcasts;
	auto board = new NoticeBoard(NoticeBoardHost(broadcast: (string payload) {
		broadcasts ~= payload;
	}));
	auto notice = Nullable!Notice(Notice(NoticeLevel.warning, "Config failed to load"));

	board.set("config", notice, logNotice: false);
	assert(broadcasts == [board.listMessage()]);

	board.set("config", notice, logNotice: false);
	assert(broadcasts.length == 1);

	board.set("absent", Nullable!Notice.init);
	assert(broadcasts.length == 1);
}

unittest
{
	string[] broadcasts;
	auto board = new NoticeBoard(NoticeBoardHost(broadcast: (string payload) {
		broadcasts ~= payload;
	}));
	auto configNotice = Notice(NoticeLevel.warning, "Config failed to load");
	board.set("config", Nullable!Notice(configNotice), logNotice: false);
	board.reportDiscoveryFailures(["recovered": "Unavailable", "offline": "Unavailable"]);
	assert("discovery:recovered" in board);
	auto broadcastCount = broadcasts.length;

	board.reportDiscoveryFailures(["offline": "Unavailable"]);

	assert("discovery:recovered" !in board);
	assert("discovery:offline" in board);
	auto config = "config" in board;
	assert(config !is null && *config == configNotice);
	assert(broadcasts[broadcastCount .. $] == [board.listMessage()]);
}
