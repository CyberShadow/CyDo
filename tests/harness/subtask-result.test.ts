import { toolResult } from "../../web/src/headless/renderedTools";
import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import type { HarnessClient } from "../../web/src/headless/client";
import { toolIs } from "../../web/src/toolIdentity";
import {
  extractResultText,
  getCydoTaskResultItems,
} from "../../web/src/toolResultFields";
import { waitsForCydoCalls } from "../lib/agent";
import { waitForOutcome } from "../lib/cydo-outcome";
import { harnessTest } from "../lib/harness";

function taskResult(client: HarnessClient, tid: number) {
  return client.waitFor("single parent cydo:Task tool result", () => {
    const parentTools = [
      ...(client.tasks.get(tid)?.blocks.values() ?? []),
    ].filter(
      (block) =>
        block.type === "tool_use" &&
        block.name !== undefined &&
        toolIs(block.name, block.driver, block.toolServer, "cydo:Task"),
    );
    return parentTools.length === 1 ? parentTools[0]?.result : undefined;
  });
}

harnessTest(
  "sub-task result text delivered to parent",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'call task research reply with "subtask-result-marker"',
    );
    if (!waitsForCydoCalls(agentType)) {
      await waitForOutcome(client, agentType, tid, "cydo:Task", {
        status: "success",
        summary: "subtask-result-marker",
      });
      // The results message is a collapsed divider.
      await expect(
        (await taskView(client, tid)).locator(".system-user-label", {
          hasText: /^Sub-task results$/,
        }),
      ).toBeVisible();
      await client.waitFor("turn/result", () =>
        client.tasks
          .get(tid)
          ?.messages.some((message) => message.type === "result"),
      );
      return;
    }
    const result = await taskResult(client, tid);
    assert.match(
      extractResultText(result.content) ?? "",
      /subtask-result-marker/,
    );
    const view = await taskView(client, tid);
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

// Codex translates the mock Responses usage limit into a failed turn.
harnessTest(
  "failed Codex child delivers an empty summary and a separate error",
  { only: ["codex"], because: "Uses the Codex Responses usage-limit failure" },
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call task research fail with usage limit",
    );
    const items = getCydoTaskResultItems(await taskResult(client, tid));
    assert.equal(items?.length, 1);
    const child = items[0] as {
      status: string;
      summary: string;
      error: string;
    };
    assert.equal(child.status, "error");
    assert.equal(child.summary, "");
    assert.match(child.error, /hit your usage limit/i);
  },
);
