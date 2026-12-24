import type { TaskCatalogRow } from "../../web/src/protocol";
import {
  composeTask,
  test,
  expect,
  enterSession,
  responseTimeout,
  assistantText,
} from "./fixtures";
test("changing entry point after draft creation updates backend", async ({
  page,
  agentType,
}) => {
  // Capture task_updated broadcasts to verify the derived backend task type
  const taskUpdatedEvents: Array<Pick<TaskCatalogRow, "tid" | "task_type">> = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if ((data.type === "task_updated" || data.type === "task_catalog_updated") && data.task) {
          taskUpdatedEvents.push({
            tid: data.task.tid,
            task_type: data.task.task_type,
          });
        }
      } catch {}
    });
  });

  await enterSession(page);

  // Entry-point picker should be visible in draft mode
  await expect(page.locator(".task-type-picker")).toBeVisible();

  // Type something to create a draft task (with default "agentic" entry point)
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  const draftTid = await composeTask(page, () =>
    input.fill('reply with "type-change-test"'),
  );
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"] .draft-label`),
  ).toBeVisible();

  // Click a different entry point ("blank")
  await page.locator(".task-type-row", { hasText: "blank" }).click();
  await expect(
    page.locator(".task-type-row.selected .task-type-name"),
  ).toHaveText("blank");

  // Send the message
  await page.locator(".btn-send:visible").first().click();

  // Wait for the agent response
  await expect(assistantText(page, "type-change-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // Verify the backend task has task_type "blank" (not the default conversation type)
  await expect
    .poll(() => taskUpdatedEvents.findLast((e) => e.tid === draftTid)?.task_type)
    .toBe("blank");
});
