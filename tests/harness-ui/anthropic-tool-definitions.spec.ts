import { readMockCapture } from "../../web/src/test-support/appendLogs";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  assistantText,
  responseTimeout,
} from "./fixtures";

type AnthropicCaptureSchema = {
  type?: string;
  description?: string;
  items?: AnthropicCaptureSchema;
  properties?: Record<string, AnthropicCaptureSchema>;
};

type AnthropicCaptureTool = {
  name: string | null;
  description: string | null;
  input_schema: AnthropicCaptureSchema | null;
};

type AnthropicCaptureRecord = {
  path: string;
  model: string;
  userText: string | null;
  isToolResult: boolean;
  tools: AnthropicCaptureTool[];
};

// Claude-only: asserts the tool definitions the Claude CLI sends to the
// Anthropic API.
test(
  "Claude forwards compact CyDo MCP descriptions to the Anthropic boundary",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const probeText = "anthropic tool definitions boundary check";
    const readCaptureRecords = (startLine = 0) =>
      readMockCapture<AnthropicCaptureRecord>("anthropic").slice(startLine);
    const initialCaptureLineCount = readCaptureRecords().length;

  await enterSession(page);
  await sendMessage(page, probeText);
  await expect(
    assistantText(page, probeText),
  ).toBeVisible({ timeout: responseTimeout(agentType) });

  await expect
    .poll(() => {
      return readCaptureRecords(initialCaptureLineCount).find((record) =>
        !record.isToolResult &&
        record.tools.some(
          (tool) =>
            typeof tool.name === "string" &&
            tool.name.startsWith("mcp__cydo__"),
        ),
      )
        ? "found"
        : "missing";
    }, { timeout: responseTimeout(agentType) })
    .toBe("found");

  const cydoRecord = readCaptureRecords(initialCaptureLineCount)
    .filter((record) =>
      !record.isToolResult &&
      record.tools.some(
        (tool) =>
          typeof tool.name === "string" && tool.name.startsWith("mcp__cydo__"),
      ),
    )
    .at(-1);

    expect(
      cydoRecord,
      "No CyDo MCP tools captured by the Anthropic mock",
    ).toBeDefined();

  const cydoTools = cydoRecord!.tools.filter(
    (tool): tool is AnthropicCaptureTool & { name: string } =>
      typeof tool.name === "string" && tool.name.startsWith("mcp__cydo__"),
  );
  expect(cydoTools.length).toBeGreaterThan(0);

  // Allow for the approved Unit 2 text while measuring Claude's outgoing payload.
  const descriptionReserve: Record<string, number> = {
    mcp__cydo__Task: 363,
    mcp__cydo__Ask: 143,
    mcp__cydo__Answer: 270,
  };
  for (const tool of cydoTools) {
    expect(tool.description, `${tool.name} description should be present`).not.toBeNull();
    expect(tool.description!.trim(), `${tool.name} description should not be empty`).not.toBe("");
    expect(tool.description!).not.toContain("[truncated]");
    expect(tool.description!).not.toContain("...[truncated]");
    const length = tool.description!.length;
    const reserve = descriptionReserve[tool.name] ?? 0;
    console.log(`CyDo description ${tool.name} length=${length} free=${2000 - length}`);
    expect(length, `${tool.name} description with ${reserve} characters reserved`)
      .toBeLessThanOrEqual(2000 - reserve);
  }

  const taskTool = cydoTools.find((tool) => tool.name === "mcp__cydo__Task");
  expect(taskTool, "Expected mcp__cydo__Task in captured CyDo tool list").toBeDefined();
  expect(taskTool!.description).toContain(
    "appears in the task tree and its `tid` opens it.",
  );
  expect(taskTool!.description).toContain(
    "After restart, in-flight children resume, unfinished batches stay grouped, and unanswered questions and recovered results return to the inbox.",
  );
  expect(taskTool!.description).toContain(
    "All children in a batch start before the call waits.",
  );
  expect(taskTool!.description).toContain(
    "one result per child in request order, with its `tid` and output path when available.",
  );
  expect(taskTool!.input_schema?.properties?.tasks?.items?.properties?.prompt?.description).toBe(
    "The child task prompt; see the session's Create Sub-Tasks guidance for context requirements",
  );

  const askTool = cydoTools.find((tool) => tool.name === "mcp__cydo__Ask");
  const answerTool = cydoTools.find((tool) => tool.name === "mcp__cydo__Answer");
  expect(askTool?.description).toContain(
    "Answer that question first and put any clarification you need in the Answer.",
  );
  expect(askTool?.description).toContain(
    "Answer 41 returns `delivered` because you still owe 42.",
  );
  expect(answerTool?.description).toContain(
    'If you still wait for a Task batch or a reply to your own question and owe no other question you have received, Answer waits like Ask. Otherwise it returns `status: "delivered"` at once.',
  );
  for (const tool of [taskTool!, askTool!, answerTool!]) {
    expect(tool.description).toContain(
      "All waiting Task, Ask, Answer and Request calls return together with inbox entries in `events`",
    );
    expect(tool.description).toContain(
      "Batches match their Task, and replies match their Ask or Request by qid. Events go to that call if it is still waiting, or to the oldest waiting call.",
    );
    expect(tool.description).toContain("`result` has status `in_progress`");
  }
});
