import type { TaskCreatedMessage } from "../../web/src/protocol";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  assistantText,
} from "./fixtures";

test("Task tool rejects batch with multiple non-read-only siblings on shared worktree", async ({
  page,
}) => {

  const taskCreatedEvents: Array<Pick<TaskCreatedMessage, "tid"> & Partial<Pick<TaskCreatedMessage, "parent_tid" | "relation_type">>> = [];

  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (data.type === "task_created") {
          taskCreatedEvents.push({
            tid: data.tid,
            parent_tid: data.parent_tid,
            relation_type: data.relation_type,
          });
        }
      } catch {
        /* ignore non-JSON frames */
      }
    });
  });

  // Enter an isolated session (worktree: require → gets its own worktree).
  // Send "call 2 tasks test_wt_child reply with hi" which the mock API
  // parses into a single CyDo Task call with 2 items in the array.
  // Both children use inherit edges, sharing the parent's worktree.
  // Since test_wt_child is not tree-read-only, the batch should be
  // rejected upfront by the write-conflict check before any tasks are created.
  await enterSession(page);
  await page.locator(".task-type-row", { hasText: "isolated" }).click();
  await sendMessage(page, "call 2 tasks test_wt_child reply with hi");

  // Wait for the parent task to respond (mock returns "Done." after the tool result),
  // confirming the Task call error was processed.
  await expect(assistantText(page, "Done.")).toBeVisible();

  // The entire batch must have been rejected: no children created.
  const children = taskCreatedEvents.filter(
    (e) => e.relation_type === "subtask",
  );
  expect(children).toHaveLength(0);
});
