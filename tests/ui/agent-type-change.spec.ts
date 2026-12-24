import type { TaskCatalogRow } from "../../web/src/protocol";
import {
  composeTask,
  test,
  expect,
  enterSession,
  responseTimeout,
  assistantText,
} from "./fixtures";
test("changing agent type after draft creation updates backend", async ({
  page,
  agentType,
}) => {
  // Capture task_updated broadcasts to verify backend agent type
  const taskUpdatedEvents: Array<Pick<TaskCatalogRow, "tid" | "agent_name">> =
    [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (
          (data.type === "task_updated" ||
            data.type === "task_catalog_updated") &&
          data.task
        ) {
          taskUpdatedEvents.push({
            tid: data.task.tid,
            agent_name: data.task.agent_name,
          });
        }
      } catch {}
    });
  });

  await enterSession(page);
  const targetAgent = await page
    .locator(
      '.agent-picker:visible option:not(:checked):not(:disabled):not([value=""])',
    )
    .first()
    .evaluate((option: HTMLOptionElement) => option.value);
  expect(targetAgent).toBeTruthy();

  // Agent picker should be visible in draft mode
  await expect(page.locator(".agent-picker")).toBeVisible();

  const agentPicker = (await page.locator(".agent-picker").boundingBox())!;
  const taskTypePicker = (await page
    .locator(".task-type-picker")
    .boundingBox())!;
  expect(agentPicker.width).toBe(taskTypePicker.width);

  // Type something to create a draft task
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  const draftTid = await composeTask(page, () =>
    input.fill('reply with "agent-type-change-test"'),
  );
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"] .draft-label`),
  ).toBeVisible();

  // Change the agent picker to a different agent
  await page.locator(".agent-picker").selectOption(targetAgent);
  await expect(page.locator(".agent-picker")).toHaveValue(targetAgent);

  // Send the message
  await page.locator(".btn-send:visible").first().click();

  // Wait for the agent response
  await expect(assistantText(page, "agent-type-change-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // Verify the backend task has the changed agent_name
  await expect
    .poll(() => taskUpdatedEvents.findLast((e) => e.tid === draftTid)?.agent_name)
    .toBe(targetAgent);
});
