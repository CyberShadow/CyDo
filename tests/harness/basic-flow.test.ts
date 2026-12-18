import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { lastAssistantText } from "../lib/rendered-fixtures";

function assistantSaid(client: HarnessClient, tid: number, text: string) {
  return [...(client.tasks.get(tid)?.blocks.values() ?? [])].some(
    (block) => block.type === "text" && block.text.trim() === text,
  );
}

async function finishTurn(client: HarnessClient, tid: number) {
  await client.waitFor("turn/result", () =>
    client.tasks
      .get(tid)
      ?.messages.some((message) => message.type === "result"),
  );
}

harnessTest(
  "basic message and response",
  {
    claudeProtocol: {
      expect: [
        "result/success",
        "control_response/initialize",
        "control_response/rewind_conversation",
      ],
    },
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, 'Please reply with "OK"');
    const view = await taskView(client, tid);
    // master basic-flow.spec.ts:49
    await expect(view.locator(".message.user-message")).toBeVisible();
    // strengthen: S2 master basic-flow.spec.ts:49 (submitted prompt)
    await expect(
      view.locator(`${view.pane} .message.user-message`, {
        hasText: 'Please reply with "OK"',
      }),
    ).toBeVisible();
    // master basic-flow.spec.ts:51
    await expect(lastAssistantText(view, "OK")).toBeVisible();
    // master basic-flow.spec.ts:54
    await expect(view.locator(".task-bar:visible .task-bar-agent")).toHaveText(
      agentType,
    );
    await finishTurn(client, tid);
    assert.ok(
      client.tasks.get(tid)?.messages.some((message) => message.type === "user"),
    );
  },
);

harnessTest("tool call flow", {}, async ({ client, agentType }) => {
  const tid = await client.createTask(
    agentType,
    "Please run command echo hello-from-test | base64",
  );
  await client.waitFor("assistant Done.", () =>
    assistantSaid(client, tid, "Done."),
  );
  await finishTurn(client, tid);
  const name = {
    claude: "Bash",
    codex: "commandExecution",
    copilot: "Bash",
    pi: "bash",
    agy: "run_command",
    opencode: "shell",
  }[agentType];
  const tool = [...client.tasks.get(tid)!.blocks.values()].find(
    (block) => block.type === "tool_use" && block.name === name,
  );
  assert.ok(tool, `Missing ${name} tool use`);
  assert.match(JSON.stringify(tool.input), /echo hello-from-test/);
  assert.match(
    JSON.stringify([tool.output, tool.result]),
    /aGVsbG8tZnJvbS10ZXN0/,
  );
});
