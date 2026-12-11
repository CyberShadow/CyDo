module cydo.server.notices;

import std.algorithm : sort;
import std.array : appender;
import std.format : format;

import cydo.domain.tasks.model : Notice, NoticeLevel;
import cydo.mcp.tool_descriptions : ToolDescriptionViolation, mcpToolDescriptionMaxChars;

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

package(cydo.server) Notice buildMcpToolDescriptionLimitNotice(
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
