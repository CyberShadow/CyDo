import { expect } from "../../web/src/headless/locator";
import { messageListView, taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";

type RowView = ReturnType<typeof taskView> | ReturnType<typeof messageListView>;

async function assertRows(view: RowView) {
  const rows = view.locator(".message.assistant-message");
  await expect(rows).toHaveCount(4);

  await expect(rows.nth(0)).toContainText("pre-tool-visible-text");
  await expect(rows.nth(0).locator(".tool-call")).toHaveCount(1);

  await expect(rows.nth(1)).toContainText("Done.");
  await expect(rows.nth(1).locator(".tool-call")).toHaveCount(0);

  await expect(rows.nth(2).locator(".tool-call")).toHaveCount(1);
  await expect(rows.nth(2).locator(".tool-call")).toContainText("agy-rows");
  await expect(rows.nth(2).locator(".text-content")).toHaveCount(0);

  await expect(rows.nth(3)).toContainText("Done.");
  await expect(rows.nth(3).locator(".tool-call")).toHaveCount(0);
}

// Checks Antigravity's ACP inference-pass boundaries.
harnessTest(
  "agy renders each inference pass as its own assistant row live and on replay",
  {
    only: ["agy"],
    because: "Checks Antigravity's ACP inference-pass boundaries",
  },
  async ({ client, agentType }) => {
    const countDoneBlocks = (tid: number) =>
      [...(client.tasks.get(tid)?.blocks.values() ?? [])].filter(
        (block) => block.type === "text" && block.text.trim() === "Done.",
      ).length;

    const tid = await client.createTask(agentType, "text before tool");
    await client.waitForTurnIdle(tid, () => countDoneBlocks(tid) >= 1);

    client.sendMessage(tid, "run command echo agy-rows");
    await client.waitForTurnIdle(tid, () => countDoneBlocks(tid) >= 2);

    await assertRows(taskView(client, tid));

    const beforeEnd = client.frames.length;
    await endTask(client, tid);
    await client.waitFor("End reloads agy history", () =>
      client.frames
        .slice(beforeEnd)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "task_reload" &&
            frame.tid === tid,
        ),
    );
    await client.waitForHistory();

    await assertRows(messageListView(client, tid));
  },
);
