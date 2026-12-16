module cydo.agent.drivers.claude_shutdown_repair_test;

version (unittest):

import std.json : JSONValue, parseJSON;
import std.string : replace;

import cydo.agent.drivers.claude : repairShutdownToolResultImpl;

// The persisted user row from the Claude 2.1.348 SIGTERM probe.
private enum shutdownRow = `{
  "parentUuid":"9753595f-f0e4-4745-abb5-c63757fa53fa",
  "isSidechain":false,
  "promptId":"ab05b2d8-af11-4d60-aa31-52612a847196",
  "type":"user",
  "message":{"role":"user","content":[{"type":"tool_result","content":"Connection closed","is_error":true,"tool_use_id":"toolu_mock_00001"}]},
  "uuid":"78ec335a-1ff2-4469-8e6e-04a92d3bdc68",
  "timestamp":"2026-12-16T08:14:51.512Z",
  "toolUseResult":"Error: Connection closed",
  "sourceToolAssistantUUID":"9753595f-f0e4-4745-abb5-c63757fa53fa",
  "permissionDecision":{"decision":"accept","source":"config","reasonType":"rule","ruleSource":"cliArg"},
  "userType":"external",
  "entrypoint":"sdk-cli",
  "cwd":"/tmp/cydo-task-67282/tmpe6s_n_ob",
  "sessionId":"75b25874-501a-425d-94df-c07eeeb59777",
  "version":"2.1.348",
  "gitBranch":"HEAD"
}`;

private enum toolId = "toolu_mock_00001";
private enum placeholder = "Request accepted. Its outcome will arrive later.";
private enum parallelId = "toolu_mock_000010";

@("Claude shutdown repair updates only the snapshotted block and row result")
unittest
{
	auto earlierCall = `{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"earlier","name":"mcp__cydo__Task","input":{}}]}}`;
	auto earlierResult = `{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"Task completed","tool_use_id":"earlier"}]},"toolUseResult":"Task completed"}`;
	auto parallelCalls = `{"type":"assistant","uuid":"9753595f-f0e4-4745-abb5-c63757fa53fa","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_mock_00001","name":"mcp__cydo__Task","input":{}},{"type":"tool_use","id":"toolu_mock_000010","name":"mcp__cydo__Task","input":{}}]}}`;
	auto attachment = `{"type":"attachment","attachment":{"type":"prompt_snapshot"},"parentUuid":"78ec335a-1ff2-4469-8e6e-04a92d3bdc68"}`;
	auto result = parseJSON(shutdownRow);
	auto firstBlock = parseJSON(`{"type":"tool_result","content":"Connection closed","is_error":true,"tool_use_id":"toolu_mock_000010"}`);
	result["message"]["content"] = JSONValue([firstBlock, result["message"]["content"][0]]);
	string[] lines = [earlierCall, earlierResult, parallelCalls, result.toString(), attachment];

	auto repaired = repairShutdownToolResultImpl(lines, toolId, placeholder);

	assert(repaired !is null);
	assert(repaired.lines.length == lines.length);
	assert(repaired.lines[0 .. 3] == lines[0 .. 3]);
	assert(repaired.lines[4] == attachment);
	assert(repaired.removedInterruptionUuid is null);
	result["message"]["content"][1]["content"] = JSONValue(placeholder);
	result["message"]["content"][1].object.remove("is_error");
	result["toolUseResult"] = JSONValue(placeholder);
	assert(parseJSON(repaired.lines[3]) == result);
}

@("Claude shutdown repair replaces a standalone Connection closed result")
unittest
{
	auto original = parseJSON(shutdownRow).toString();
	auto repaired = repairShutdownToolResultImpl([original], toolId, placeholder);
	assert(repaired !is null && repaired.lines.length == 1);
	auto expected = parseJSON(original);
	expected["message"]["content"][0]["content"] = JSONValue(placeholder);
	expected["message"]["content"][0].object.remove("is_error");
	expected["toolUseResult"] = JSONValue(placeholder);
	assert(parseJSON(repaired.lines[0]) == expected);
}

@("Claude shutdown repair skips real results and absent matching result rows")
unittest
{
	auto row = parseJSON(shutdownRow).toString();
	auto completedResult = `{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"Task completed","tool_use_id":"toolu_mock_00001"}]},"toolUseResult":"Task completed"}`;
	assert(repairShutdownToolResultImpl([completedResult], toolId, placeholder) is null);
	assert(repairShutdownToolResultImpl([row.replace("Connection closed", "Permission denied")],
		toolId, placeholder) is null);
	assert(repairShutdownToolResultImpl([row.replace("\"is_error\":true", "\"is_error\":false")],
		toolId, placeholder) is null);
	assert(repairShutdownToolResultImpl([row.replace("\"type\":\"user\"", "\"type\":\"assistant\"")],
		toolId, placeholder) is null);
	assert(repairShutdownToolResultImpl([row], parallelId, placeholder) is null);
	assert(repairShutdownToolResultImpl([
		`{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_mock_00001","name":"mcp__cydo__Task","input":{}}]}}`,
	], toolId, placeholder) is null);
}

@("Claude shutdown repair preserves duplicate tool-result rows for replay")
unittest
{
	import std.array : join;
	import cydo.agent.drivers.claude_queue : classifyClaudeQueueRecords;

	auto result = parseJSON(shutdownRow).toString();
	auto original = [result, result];
	assert(classifyClaudeQueueRecords(original.join("\n"), null).duplicateRows == [2: true]);
	auto repaired = repairShutdownToolResultImpl(original, toolId, placeholder);
	assert(repaired !is null && repaired.lines.length == 2);
	assert(repaired.lines[0] == repaired.lines[1]);
	assert(parseJSON(repaired.lines[1])["toolUseResult"].str == placeholder);
	auto replay = classifyClaudeQueueRecords(repaired.lines.join("\n"), null);
	assert(replay.duplicateRows == [2: true],
		"Shutdown repair made byte-identical result rows distinct and left the second Connection closed error eligible for replay");
}
