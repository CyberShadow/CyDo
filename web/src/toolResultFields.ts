import type { CarrierResult } from "./generated/protocol";
import { qualifiedToolKey } from "./toolIdentity";
import type { ToolResult, ToolResultContent } from "./types";

// Map qualified tool key → set of known (ignored + consumed) toolResult field names.
const knownResultFields: Record<string, Set<string>> = {
  "claude/Bash": new Set([
    "stdout",
    "stderr",
    "interrupted",
    "returnCodeInterpretation",
    "isImage",
    "noOutputExpected",
    "backgroundTaskId",
    // This duplicates the output file in task lifecycle metadata. No describe string found.
    "backgroundOutputPath",
    "backgroundedByUser",
    "assistantAutoBackgrounded",
    "persistedOutputPath",
    "persistedOutputSize",
    // Claude 2.1.26x reports a commit a Bash call produced; CyDo derives
    // commit state from the repository itself, so this is informational.
    "gitOperation",
    "bashEditDiff",
    // Claude 2.1.3xx: the timeout after which a foreground command was moved
    // to the background (alongside backgroundTaskId).
    "timedOutAfterMs",
  ]),
  "agy/run_command": new Set(["exitCode"]),
  // The process output includes the shell ID.
  "copilot/read_bash": new Set(["shellId"]),
  "opencode/shell": new Set([
    "status",
    "exit",
    "shellID",
    "pid",
    "interrupted",
    "notice",
    "signal",
    "timeout",
    "killed",
  ]),
  "opencode/subagent": new Set([
    "sessionID", // The child task chip uses the native session ID.
    "status", // The linked task shows its current status.
  ]),
  "opencode/edit": new Set(["files"]),
  "opencode/glob": new Set(["count"]),
  "opencode/grep": new Set(["matches"]),
  "opencode/patch": new Set(["files"]),
  "opencode/webfetch": new Set(["contentType"]),
  "opencode/websearch": new Set(["provider"]),
  "opencode/execute": new Set(["toolCalls", "error", "files"]),
  "opencode/todowrite": new Set(["todos"]),
  "opencode/skill": new Set(["name", "directory"]),
  "opencode/question": new Set(["answers"]),
  "opencode/read_mcp_resource": new Set(["server", "uri"]),
  "opencode/classify": new Set(["model", "cost", "tokens"]),
  "opencode/request_secret": new Set([
    "name",
    "scope",
    "status",
    "cancelled",
    "skipped",
  ]),
  "opencode/generate_image": new Set([
    "source",
    "sessionID",
    "path",
    "model",
    "jobID",
    "state",
  ]),
  "opencode/generate_video": new Set([
    "source",
    "sessionID",
    "path",
    "model",
    "jobID",
    "state",
  ]),
  "codex/commandExecution": new Set([
    "exitCode",
    "status",
    "durationMs",
    "command",
    "cwd",
    "processId",
    "commandActions",
  ]),
  "codex/local_shell_call": new Set([]),
  "codex/exec_command": new Set([]),
  // The Codex collaboration renderer shows child states and messages.
  "codex/spawnAgent": new Set(["agentsStates"]),
  "codex/sendInput": new Set(["agentsStates"]),
  "codex/resumeAgent": new Set(["agentsStates"]),
  "codex/closeAgent": new Set(["agentsStates"]),
  "codex/wait": new Set(["agentsStates"]),
  "codex/sendMessage": new Set(["agentsStates"]),
  "codex/followupTask": new Set(["agentsStates"]),
  "codex/interruptAgent": new Set(["agentsStates"]),
  "claude/Read": new Set(["type", "file"]),
  "claude/Edit": new Set([
    "filePath",
    "oldString",
    "newString",
    "replaceAll",
    "originalFile",
    "structuredPatch",
    "userModified",
  ]),
  "claude/Write": new Set([
    "type",
    "filePath",
    "content",
    "originalFile",
    "structuredPatch",
  ]),
  "codex/fileChange": new Set([]),
  "claude/Glob": new Set(["filenames", "numFiles", "truncated", "durationMs"]),
  "claude/Grep": new Set([
    "mode",
    "filenames",
    "numFiles",
    "content",
    "numLines",
    "numMatches",
    "appliedLimit",
    "appliedOffset",
  ]),
  "claude/TodoWrite": new Set(["oldTodos", "newTodos"]),
  "claude/WebSearch": new Set(["query", "results", "durationSeconds"]),
  "codex/webSearch": new Set(["query", "queries"]),
  "claude/WebFetch": new Set([
    "url",
    "code",
    "codeText",
    "result",
    "bytes",
    "durationMs",
  ]),
  "claude/AskUserQuestion": new Set(["questions", "answers", "annotations"]),
  "cydo:WaitUntil": new Set(["status", "message"]),
  "cydo:AskUserQuestion": new Set([
    "questions",
    "answers",
    "type",
    "note",
    "comment",
    "systemGuidance",
    "content",
    "structuredContent",
  ]),
  "claude/Task": new Set([
    "status",
    "prompt",
    "agentId",
    "content",
    "totalDurationMs",
    "totalTokens",
    "totalToolUseCount",
    "usage",
    "isAsync",
    "description",
    "outputFile",
    "canReadOutputFile",
    "teammate_id",
    "agent_id",
    "agent_type",
    "agentType",
    "toolStats",
    "resolvedModel",
    "model",
    "name",
    "color",
    "team_name",
    "plan_mode_required",
    "is_splitpane",
    "tmux_pane_id",
    "tmux_session_name",
    "tmux_window_name",
    // Claude 2.1.26x subagent accounting.
    "harnessNoteCount",
    "harnessTailCount",
    "harnessSectionHash",
    // Claude 2.1.3xx: names of the tools the subagent called, and whether
    // SendMessage can resume it. Informational for CyDo.
    "toolsUsed",
    "canContinueAgent",
    // Subagent advice notes. No describe string found.
    "adviceNotes",
    // The tools-used line duplicates text in the result. No describe string found.
    "toolsUsedLine",
  ]),
  "claude/Agent": new Set([
    "status",
    "prompt",
    "agentId",
    "content",
    "totalDurationMs",
    "totalTokens",
    "totalToolUseCount",
    "usage",
    "isAsync",
    "description",
    "outputFile",
    "canReadOutputFile",
    "teammate_id",
    "agent_id",
    "agent_type",
    "agentType",
    "toolStats",
    "resolvedModel",
    "model",
    "name",
    "color",
    "team_name",
    "plan_mode_required",
    "is_splitpane",
    "tmux_pane_id",
    "tmux_session_name",
    "tmux_window_name",
    // Claude 2.1.26x subagent accounting.
    "harnessNoteCount",
    "harnessTailCount",
    "harnessSectionHash",
    // Claude 2.1.3xx: names of the tools the subagent called, and whether
    // SendMessage can resume it. Informational for CyDo.
    "toolsUsed",
    "canContinueAgent",
    // Subagent advice notes. No describe string found.
    "adviceNotes",
    // The tools-used line duplicates text in the result. No describe string found.
    "toolsUsedLine",
  ]),
  // The result text lists the jobs, their schedules, and their prompts.
  "claude/CronList": new Set(["jobs"]),
  // The result text already contains the peer listing and its annotations.
  "claude/ListAgents": new Set(["listing", "sections", "notes"]),
  // The result text serializes the same resource contents.
  "claude/ReadMcpResourceTool": new Set(["contents"]),
  "claude/TaskCreate": new Set(["task"]),
  "claude/TaskGet": new Set(["task"]),
  "claude/TaskList": new Set(["tasks"]),
  "claude/TaskOutput": new Set(["retrieval_status", "task"]),
  "claude/TaskStop": new Set(["message", "task_id", "task_type", "command"]),
  "claude/TaskUpdate": new Set([
    "success",
    "taskId",
    "updatedFields",
    "statusChange",
    "error",
  ]),
  "claude/TeamCreate": new Set([
    "team_name",
    "team_file_path",
    "lead_agent_id",
  ]),
  "claude/TeamDelete": new Set(["success", "message", "team_name"]),
  "claude/SendMessage": new Set([
    "success",
    "message",
    "request_id",
    "target",
    "routing",
  ]),
  "claude/Skill": new Set(["success", "commandName", "allowedTools"]),
  "claude/EnterPlanMode": new Set(["message"]),
  "claude/ExitPlanMode": new Set([
    "plan",
    "filePath",
    "isAgent",
    "hasTaskTool",
  ]),
  "claude/NotebookEdit": new Set([]),
  "cydo:Task": new Set([
    "incoming_event",
    "result",
    "tasks",
    "content",
    "structuredContent",
    "status",
    "tid",
    "qid",
    "summary",
    "error",
    "title",
    "message",
    "note",
    "output_file",
    "worktree",
    "commits",
  ]),
  "cydo:Ask": new Set([
    "incoming_event",
    "result",
    "tasks",
    "content",
    "structuredContent",
    "status",
    "tid",
    "qid",
    "summary",
    "error",
    "title",
    "message",
    "note",
    "output_file",
    "worktree",
    "commits",
  ]),
  "cydo:Request": new Set([
    "incoming_event",
    "result",
    "tasks",
    "content",
    "structuredContent",
    "status",
    "tid",
    "qid",
    "summary",
    "error",
    "title",
    "message",
    "note",
    "output_file",
    "worktree",
    "commits",
  ]),
  "cydo:Answer": new Set([
    "incoming_event",
    "result",
    "tasks",
    "content",
    "structuredContent",
    "status",
    "tid",
    "qid",
    "summary",
    "error",
    "title",
    "message",
    "note",
    "output_file",
    "worktree",
    "commits",
  ]),
  "cydo:SwitchMode": new Set(["message"]),
  "cydo:Handoff": new Set(["message"]),
};

const thirdPartyMcpEnvelopeFields = new Map([
  // Claude preserves the MCP envelope alongside the rendered result text.
  ["claude", new Set(["content", "structuredContent", "_meta"])],
  // Pi's MCP extension attaches tool identity and a result path.
  ["pi", new Set(["server", "tool", "fullOutputPath"])],
]);

export function thirdPartyMcpStructuredContent(
  toolServer: string | undefined,
  driver: string | undefined,
  toolResult: unknown,
): Record<string, unknown> | undefined {
  // Codex threadItemResult and Copilot finishTool forward the inner
  // structuredContent as tool_result. Its keys belong to the MCP server.
  if (
    toolServer &&
    toolServer !== "cydo" &&
    (driver === "codex" || driver === "copilot") &&
    toolResult !== null &&
    typeof toolResult === "object" &&
    !Array.isArray(toolResult)
  )
    return toolResult as Record<string, unknown>;
  return undefined;
}

export function unknownToolResultFields(
  name: string,
  toolServer: string | undefined,
  driver: string | undefined,
  toolResult: Record<string, unknown>,
): Record<string, unknown> {
  const envelope = thirdPartyMcpStructuredContent(
    toolServer,
    driver,
    toolResult,
  )
    ? {}
    : toolResult;
  const envelopeFields =
    driver && toolServer && toolServer !== "cydo"
      ? thirdPartyMcpEnvelopeFields.get(driver)
      : undefined;
  const known =
    envelopeFields ??
    knownResultFields[qualifiedToolKey(name, toolServer, driver)];
  return Object.fromEntries(
    Object.entries(envelope).filter(
      ([key]) =>
        !known?.has(key) &&
        // OpenCode's ToolOutput wrapper adds these to any tool result.
        !(
          driver === "opencode" &&
          (key === "truncated" || key === "outputPath")
        ),
    ),
  );
}

export function extraFieldEntries(extras: Record<string, unknown> | undefined) {
  return Object.entries(extras ?? {});
}

export function unknownBlockExtras(
  extras: Record<string, unknown> | undefined,
) {
  const caller = extras?.caller;
  if (
    typeof caller === "object" &&
    caller !== null &&
    "type" in caller &&
    caller.type === "direct" &&
    Object.keys(caller).length === 1
  ) {
    const { caller: _caller, ...remaining } = extras!;
    return remaining;
  }
  return extras;
}

export const renderedUserContentTypes: ReadonlySet<string> = new Set([
  "text",
  "image",
]);

/** Extract plain text from tool result content, regardless of shape. */
export function extractResultText(
  content: ToolResultContent | null | undefined,
): string | null {
  if (content == null) return null;
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return null;
  const texts = content
    .filter((b) => b.type === "text" && b.text)
    .map((b) => b.text!);
  return texts.length > 0 ? texts.join("") : null;
}

export function parseCydoTaskResultPayload(payload: unknown): unknown[] | null {
  const parsedObj =
    !Array.isArray(payload) && typeof payload === "object" && payload !== null
      ? (payload as Record<string, unknown>)
      : null;
  if (parsedObj?.structuredContent !== undefined) {
    const structuredItems = parseCydoTaskResultPayload(
      parsedObj.structuredContent,
    );
    if (structuredItems) return structuredItems;
  }
  if (
    parsedObj?.incoming_event !== undefined ||
    parsedObj?.result !== undefined
  ) {
    const wrapped = parsedObj as typeof parsedObj & CarrierResult;
    const { incoming_event, result, note } = wrapped;
    const incoming = parseCydoTaskResultPayload(incoming_event);
    return result != null && typeof result === "object"
      ? [...(incoming ?? []), { ...result, note }]
      : incoming;
  }
  const arr: unknown[] | null = Array.isArray(payload)
    ? payload
    : Array.isArray(parsedObj?.tasks)
      ? parsedObj.tasks
      : parsedObj != null &&
          [
            "status",
            "tid",
            "qid",
            "title",
            "message",
            "summary",
            "error",
            "note",
            "output_file",
            "worktree",
            "commits",
          ].some((key) => key in parsedObj)
        ? [parsedObj]
        : null;
  return arr && arr.length > 0 ? arr : null;
}

export function parseCydoTaskResult(content: string): unknown[] | null {
  try {
    return parseCydoTaskResultPayload(JSON.parse(content) as unknown);
  } catch {
    return null;
  }
}

export function getCydoTaskResultItems(
  result: ToolResult | undefined,
): unknown[] | null {
  if (!result) return null;
  const structuredItems = parseCydoTaskResultPayload(result.toolResult);
  if (structuredItems) return structuredItems;
  const resultText = extractResultText(result.content);
  return resultText != null ? parseCydoTaskResult(resultText) : null;
}
