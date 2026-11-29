import { toolResult } from "../../web/src/headless/renderedTools";
import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { toolIs } from "../../web/src/toolIdentity";
import { extractResultText } from "../../web/src/toolResultFields";
import { harnessTest } from "../lib/harness";

harnessTest(
  "sub-task result text delivered to parent",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'call task research reply with "subtask-result-marker"',
    );
    const result = await client.waitFor(
      "single parent cydo:Task tool result",
      () => {
        const parentTools = [
          ...(client.tasks.get(tid)?.blocks.values() ?? []),
        ].filter(
          (block) =>
            block.type === "tool_use" &&
            block.name !== undefined &&
            toolIs(block.name, block.driver, block.toolServer, "cydo:Task"),
        );
        return parentTools.length === 1 ? parentTools[0]?.result : undefined;
      },
    );
    assert.match(
      extractResultText(result.content) ?? "",
      /subtask-result-marker/,
    );
    const view = taskView(client, tid);
    // master subtask-result.spec.ts:15
    await expect(
      view
        .locator(`${view.pane} .message-list`)
        .getByText("subtask-result-marker", { exact: true })
        .last(),
    ).toBeVisible();
    // strengthen: S1 master subtask-result.spec.ts:15
    await expect(
      toolResult(view, "Task")
        .getByText("subtask-result-marker", { exact: true })
        .last(),
    ).toBeVisible();
    await client.waitFor("turn/result", () =>
      client.tasks
        .get(tid)
        ?.messages.some((message) => message.type === "result"),
    );
  },
);
