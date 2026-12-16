import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";
import { killTask } from "../lib/session-lifecycle";

const firstPrompt = 'Please reply with "before-type-change"';
const secondPrompt = 'Please reply with "after-type-change"';
const codexRefusal =
  "Agent 'codex' can't receive a new system prompt when its session resumes, so this task's type can't change.";

async function stoppedBlank(client: HarnessClient, agent: string) {
  const tid = await client.createTask(agent, firstPrompt, "blank");
  await expect(
    assistantText(taskView(client, tid), "before-type-change"),
  ).toBeVisible();
  await client.waitForTurnIdle(tid);
  await killTask(client, tid);
  await client.waitForHistory();
  return tid;
}

interface AnthropicRequest {
  stream: boolean;
  lastUserTextBlocks: string[];
  priorUserTextBlocks: string[];
  systemText: string[];
  tools: { name: string }[];
  messages: {
    role: string;
    content: string | { type: string; text?: string }[];
  }[];
}

function capturedRequest(
  turn: string,
  matches: (request: AnthropicRequest) => boolean,
): AnthropicRequest {
  const path = process.env.MOCK_ANTHROPIC_CAPTURE;
  assert.ok(path, "MOCK_ANTHROPIC_CAPTURE is unset");
  const requests = readFileSync(path, "utf8")
    .trim()
    .split("\n")
    .map((line) => JSON.parse(line) as AnthropicRequest);
  const request = requests.find((entry) => entry.stream && matches(entry));
  assert.ok(request, `Missing Anthropic conversation request for ${turn}`);
  return request;
}

// Claude, Pi, and OpenCode can change their advertised tool set when resuming a session.
harnessTest(
  "resumes a stopped task with the new type and its existing conversation",
  {
    only: ["claude", "pi", "opencode"],
    because:
      "Uses the Anthropic capture to verify the changed tool set on resume",
  },
  async ({ client, agentType }) => {
    const tid = await stoppedBlank(client, agentType);
    // Keep Claude from prepending its own attribution reminder for a model change.
    const overrides = { model_class: "large" };
    assert.equal(
      (await client.setTaskOverrides(tid, overrides)).error,
      undefined,
    );
    await client.waitFor(
      "model override before type change",
      () =>
        client.tasks.get(tid)?.overrides?.model_class === overrides.model_class,
    );
    const history = client.tasks.get(tid)!.messages;
    const frameStart = client.frames.length;
    assert.equal(
      (await client.setTaskType(tid, "test_system_prompt")).error,
      undefined,
    );
    await client.waitFor(
      "changed task type",
      () => client.tasks.get(tid)?.taskType === "test_system_prompt",
    );
    assert.equal(client.tasks.get(tid)!.entryPoint, "blank");
    assert.deepEqual(client.tasks.get(tid)!.overrides, overrides);
    assert.deepEqual(client.tasks.get(tid)!.messages, history);
    assert.equal(client.tasks.get(tid)!.alive, false);
    assert.deepEqual(
      client.frames
        .slice(frameStart)
        .filter((frame) => "event" in frame && frame.tid === tid),
      [],
    );

    client.sendMessage(tid, secondPrompt);
    await expect(
      assistantText(taskView(client, tid), "after-type-change"),
    ).toBeVisible();
    await client.waitForTurnIdle(tid);
    const startsSession = (block: string) =>
      block.startsWith("[SYSTEM: Session start: blank]") &&
      block.includes(firstPrompt);
    const first = capturedRequest("the first turn", (entry) =>
      entry.lastUserTextBlocks.some(startsSession),
    );
    const resumed = capturedRequest(
      "the resumed turn",
      (entry) =>
        entry.lastUserTextBlocks.includes(secondPrompt) &&
        entry.priorUserTextBlocks.some(startsSession),
    );
    assert.ok(
      resumed.priorUserTextBlocks.some((block) => block.includes(firstPrompt)),
    );
    assert.deepEqual(resumed.lastUserTextBlocks, [secondPrompt]);
    const taskTool = "mcp__cydo__Task";
    assert.ok(!first.tools.some((tool) => tool.name === taskTool));
    assert.ok(resumed.tools.some((tool) => tool.name === taskTool));
    const switchMode = "mcp__cydo__SwitchMode";
    assert.ok(first.tools.some((tool) => tool.name === switchMode));
    assert.ok(!resumed.tools.some((tool) => tool.name === switchMode));
    const roleMarker = "CYDO_TEST_SYSTEM_PROMPT_MARKER";
    assert.ok(!first.systemText.join("\n").includes(roleMarker));
    if (agentType === "opencode") {
      // OpenCode sends changed instructions on resume in a user-role
      // <system-update> block instead of putting them in the system field.
      const userText = (request: AnthropicRequest) =>
        request.messages
          .filter(({ role }) => role === "user")
          .flatMap(({ content }) =>
            typeof content === "string"
              ? [content]
              : content.flatMap(({ type, text }) =>
                  type === "text" && text !== undefined ? [text] : [],
                ),
          );
      assert.ok(!userText(first).some((text) => text.includes(roleMarker)));
      assert.ok(
        userText(resumed).some(
          (text) =>
            text.startsWith("<system-update>") &&
            text.includes("New instructions apply from:") &&
            text.includes(roleMarker),
        ),
      );
    } else {
      assert.ok(resumed.systemText.join("\n").includes(roleMarker));
    }
  },
);

// This refusal depends on the Codex driver's developer-prompt capability.
harnessTest(
  "refuses to change the type of a stopped Codex task",
  {
    only: ["codex"],
    because:
      "The refusal depends on the Codex driver's developer-prompt capability",
  },
  async ({ client, agentType }) => {
    const tid = await stoppedBlank(client, agentType);
    assert.equal(
      (await client.setTaskType(tid, "write_mode")).error,
      codexRefusal,
    );
    assert.equal(client.tasks.get(tid)!.taskType, "blank");
  },
);
