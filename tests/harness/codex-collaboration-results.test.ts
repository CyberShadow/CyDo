import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";

const collaborationTools = [
  "codex/spawnAgent",
  "codex/wait",
  "codex/closeAgent",
  "codex/resumeAgent",
  "codex/sendInput",
];

function collaborationStates(toolResult: unknown) {
  const result = toolResult as {
    agentsStates: Record<string, { status: string; message?: string }>;
  };
  assert.ok(result?.agentsStates, "collaboration result includes agent states");
  return result.agentsStates;
}

// The spawn, wait, close, resume and send tools are native to Codex.
harnessTest(
  "Codex collaboration results show child replies and errors",
  {
    only: ["codex"],
    because:
      "The spawn, wait, close, resume and send tools are native to Codex",
    cydoConfig: `
default_agent: codex
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  codex:
    model_aliases:
      large: codex-mini-latest
`,
  },
  async ({ client, agentType }) => {
    const ownerTid = await client.createTask(
      agentType,
      "spawn child then wait",
      "blank",
    );
    const ownerFinished = (tid: number) =>
      client.waitForTurnIdle(tid, (task) =>
        [...task.blocks.values()].some(
          (block) =>
            block.type === "text" &&
            block.text.trim() === "spawn child then wait done",
        ),
      );
    await ownerFinished(ownerTid);
    const child = await client.waitFor("owner's Codex child task", () =>
      [...client.tasks.values()].find(
        (task) =>
          task.parentTid === ownerTid && task.resourceKind === "codex_thread",
      ),
    );
    assert.ok(child.tid !== null && child.resourceId);

    const view = await taskView(client, ownerTid);
    const blocks = client.toolBlocks(ownerTid, ...collaborationTools);
    assert.deepEqual(
      blocks.map(({ name }) => name),
      ["spawnAgent", "wait", "closeAgent", "resumeAgent", "sendInput", "wait"],
    );

    // C9 plan: a pending spawn is boilerplate, while a completed wait and close
    // both carry the child's final reply.
    const expectedReply = { status: "completed", message: "SPIKE_CHILD reply" };
    assert.deepEqual(collaborationStates(blocks[0]!.result?.toolResult), {
      [child.resourceId]: { status: "pendingInit" },
    });
    for (const block of blocks.slice(1, 3)) {
      assert.deepEqual(collaborationStates(block.result?.toolResult), {
        [child.resourceId]: expectedReply,
      });
    }

    // C9 plan: check every drawer against the state Codex actually reported.
    // In particular, sendInput can snapshot the child on either side of completion.
    for (const block of blocks) {
      const row = view.locator(
        `[id=${JSON.stringify(`tool-${block.itemId}`)}]`,
      );
      await expect(row).toBeVisible();
      const drawer = row.locator(".tool-result-container");
      const states = collaborationStates(block.result?.toolResult);
      await expect(drawer).toHaveCount(
        Object.values(states).some(({ message }) => message !== undefined)
          ? 1
          : 0,
      );
    }

    // C9 plan: render the first wait's reply and link to the virtual child task.
    const firstWait = view
      .locator(`[id=${JSON.stringify(`tool-${blocks[1]!.itemId}`)}]`)
      .locator(".tool-result-container");
    await expect(firstWait).toBeVisible();
    await expect(firstWait).toContainText("Task result from");
    await expect(firstWait).toContainText(expectedReply.message);
    await expect(
      firstWait.locator('a[data-testid="codex-child-result-open"]'),
    ).toHaveAttribute("href", new RegExp(`/task/${child.tid}$`));

    const errorOwnerTid = await client.createTask(
      agentType,
      "spawn child then wait fail with usage limit",
      "blank",
    );
    await ownerFinished(errorOwnerTid);
    const errorBlocks = client.toolBlocks(errorOwnerTid, ...collaborationTools);
    assert.deepEqual(
      errorBlocks.map(({ name }) => name),
      ["spawnAgent", "wait", "closeAgent"],
    );

    // C9 plan: render the native usage-limit error in the owner's wait result.
    const wait = errorBlocks[1]!;
    const erroredWait = (await taskView(client, errorOwnerTid))
      .locator(`[id=${JSON.stringify(`tool-${wait.itemId}`)}]`)
      .locator(".tool-result-container");
    await expect(erroredWait).toBeVisible();
    await expect(erroredWait).toContainText("Error from");
    await expect(erroredWait).toContainText(/usage limit/i);
    // harnessTest checks for unknown agent data after the scenario.
  },
);
