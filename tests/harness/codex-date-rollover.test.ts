import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { harnessTest } from "../lib/harness";

interface CapturedItem {
  type: string;
  role?: string;
  content?: { type: string; text?: string }[];
}

interface CapturedRequest {
  input: CapturedItem[];
  threadId: string | null;
  isToolOutput: boolean;
}

function environmentContext(item?: CapturedItem) {
  const part = item?.content?.[0];
  if (
    item?.type === "message" &&
    item.role === "user" &&
    item.content?.length === 1 &&
    part?.type === "input_text" &&
    part.text?.startsWith("<environment_context>")
  ) {
    return part.text;
  }
}

// Codex re-reads /etc/localtime mid-process. The other agents cache their zone at startup.
harnessTest(
  "continues a tool turn across a local date change",
  {
    only: ["codex"],
    because: "Codex re-reads /etc/localtime without restarting",
  },
  async ({ client, agentType }) => {
    const zone = process.env.CYDO_TEST_ROLLOVER_ZONE;
    assert.ok(zone, "the rollover cell must provide a replacement time zone");
    const capturePath = process.env.MOCK_OPENAI_CAPTURE;
    assert.ok(
      capturePath,
      "the harness must capture Codex's upstream requests",
    );

    // UTC−12 and UTC+14 always give different dates. Give chrono time to
    // re-read /etc/localtime before Codex sends the tool follow-up.
    const tid = await client.createTask(
      agentType,
      `run command cp '${zone}' /etc/localtime && sleep 2`,
    );
    await client.waitForTurnIdle(tid, (task) =>
      task.messages.some((message) => message.type === "result"),
    );

    const requests = readFileSync(capturePath, "utf8")
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line) as CapturedRequest);
    const datePattern = /<current_date>(\d{4}-\d{2}-\d{2})<\/current_date>/;
    const rollover = requests.find(
      ({ input }) =>
        input
          .slice(0, -1)
          .some((item) => item.type === "function_call_output") &&
        environmentContext(input.at(-1)) !== undefined,
    );
    assert.ok(
      rollover,
      "expected a tool follow-up ending in environment context",
    );
    assert.ok(rollover.threadId, "expected a thread ID in the tool follow-up");
    const initial = requests.find(
      ({ threadId }) => threadId === rollover.threadId,
    );
    assert.ok(
      initial && initial !== rollover,
      "expected a baseline before the tool follow-up",
    );
    const initialContext = initial.input.map(environmentContext).find(Boolean);
    const initialDate = initialContext?.match(datePattern)?.[1];
    assert.ok(
      initialDate,
      "expected a local date in the thread's initial request",
    );

    const rolloverDate = environmentContext(rollover.input.at(-1))?.match(
      datePattern,
    )?.[1];
    assert.ok(rolloverDate, "expected a local date in the tool follow-up");
    assert.notEqual(
      rolloverDate,
      initialDate,
      "expected the local date to change",
    );
    assert.equal(rollover.isToolOutput, true, "expected tool-output routing");

    const task = client.tasks.get(tid);
    assert.ok(task);
    const blocks = [...task.blocks.values()];
    const toolIndex = blocks.findIndex((block) => block.type === "tool_use");
    assert.ok(toolIndex >= 0, "expected a tool call in the turn");
    const reply = blocks
      .slice(toolIndex + 1)
      .filter((block) => block.type === "text")
      .at(-1);
    assert.equal(reply?.text, "Done.");
    assert.ok(
      blocks.every(
        (block) =>
          block.type !== "text" ||
          !block.text.includes("<environment_context>"),
      ),
      "assistant text echoed environment context",
    );
  },
);
