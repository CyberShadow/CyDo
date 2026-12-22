import {
  assistantText,
  enterSession,
  expect,
  sendMessage,
  test,
} from "./fixtures";
import type { TaskCatalogRow } from "../../web/src/protocol";

// Copilot's attached subagent reads the owner's native journal on its first visit.
test(
  "opens a settled Copilot child while its owner is alive",
  { tag: "@copilot-only" },
  async ({ page }) => {
    const children = new Map<number, TaskCatalogRow>();
    const subscribed = new Set<number>();
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "task_updated")
          children.set(frame.task.tid, frame.task);
        if (frame.type === "task_history_start") subscribed.add(frame.tid);
      });
    });
    await enterSession(page);
    await page.locator("button.task-type-row", { hasText: "blank" }).click();
    await sendMessage(
      page,
      'copilot subagent sync explore: reply with "first-child-visit"'
    );
    await expect(assistantText(page, "spawn child done")).toBeVisible();
    const child = () =>
      [...children.values()].find(
        (task) => task.resource_kind === "copilot_subagent"
      );
    await expect.poll(() => child()?.tid).toBeDefined();
    const tid = child()!.tid;
    expect(subscribed.has(tid)).toBe(false);
    await page.goto(new URL(`/task/${tid}`, page.url()).href);
    await expect(assistantText(page, "first-child-visit")).toBeVisible();
  }
);
