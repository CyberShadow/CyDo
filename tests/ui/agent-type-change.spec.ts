import type { TaskCatalogRow } from "../../web/src/protocol";
import {
  test,
  expect,
  enterSession,
  responseTimeout,
  assistantText,
} from "./fixtures";
import type { Page } from "./fixtures";

async function snapshotTids(page: Page): Promise<Set<string>> {
  const tids = await page
    .locator(".sidebar-item[data-tid]")
    .evaluateAll((els: Element[]) =>
      els.map((el) => el.getAttribute("data-tid")!),
    );
  return new Set(tids);
}

async function waitForNewTid(page: Page, before: Set<string>): Promise<string> {
  let newTid: string | undefined;
  await expect(async () => {
    const tids = await page
      .locator(".sidebar-item[data-tid]")
      .evaluateAll((els: Element[]) =>
        els.map((el) => el.getAttribute("data-tid")!),
      );
    newTid = tids.find((tid: string) => !before.has(tid));
    expect(newTid).toBeTruthy();
  }).toPass();
  return newTid!;
}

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

  const before = await snapshotTids(page);

  // Type something to create a draft task
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill('reply with "agent-type-change-test"');

  // Wait for draft to appear in sidebar
  const draftTid = await waitForNewTid(page, before);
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
  const tid = parseInt(draftTid);
  await expect
    .poll(() => taskUpdatedEvents.findLast((e) => e.tid === tid)?.agent_name)
    .toBe(targetAgent);
});
