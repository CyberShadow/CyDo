import { composeTask, test, expect, enterSession } from "./fixtures";
test("agent type dropdown not reset when typing first character", async ({
  page,
}) => {

  await enterSession(page);
  const targetAgent = await page
    .locator('.agent-picker:visible option:not(:checked):not(:disabled):not([value=""])')
    .first()
    .evaluate((option: HTMLOptionElement) => option.value);
  expect(targetAgent).toBeTruthy();

  // Agent picker should be visible in draft mode
  await expect(page.locator(".agent-picker")).toBeVisible();

  // Select a non-default agent type before typing
  await page.locator(".agent-picker").selectOption(targetAgent);
  await expect(page.locator(".agent-picker")).toHaveValue(targetAgent);

  // Type a character — this triggers onContentStart → createDraftTask
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await composeTask(page, () => input.fill("x"));

  // The agent picker should still show the user's selection, not the backend default
  await expect(page.locator(".agent-picker")).toHaveValue(targetAgent);

  // Clean up
  await input.fill("");
});

test("agent type dropdown not reset when typing then deleting", async ({
  page,
}) => {

  await enterSession(page);
  const targetAgent = await page
    .locator('.agent-picker:visible option:not(:checked):not(:disabled):not([value=""])')
    .first()
    .evaluate((option: HTMLOptionElement) => option.value);
  expect(targetAgent).toBeTruthy();

  await expect(page.locator(".agent-picker")).toBeVisible();

  // Select a non-default agent type
  await page.locator(".agent-picker").selectOption(targetAgent);
  await expect(page.locator(".agent-picker")).toHaveValue(targetAgent);

  // Type a character — creates a draft task
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  const draftTid = await composeTask(page, () => input.fill("x"));
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"] .draft-label`),
  ).toBeVisible();

  // Delete the character — triggers deleteDraftTask
  await input.fill("");

  // Draft should be removed from sidebar
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"]`),
  ).not.toBeAttached();

  // Agent picker should still show the selected value, not reset to default
  await expect(page.locator(".agent-picker")).toHaveValue(targetAgent);
});

test("task type dropdown not reset when typing then deleting", async ({
  page,
}) => {
  await enterSession(page);

  // Task type picker should be visible in draft mode
  await expect(page.locator(".task-type-picker")).toBeVisible();

  // Select a non-default task type before typing
  await page.locator(".task-type-row", { hasText: "blank" }).click();
  await expect(
    page.locator(".task-type-row.selected .task-type-name"),
  ).toHaveText("blank");

  // Type a character — creates a draft task
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  const draftTid = await composeTask(page, () => input.fill("x"));
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"] .draft-label`),
  ).toBeVisible();

  // Delete the character — triggers deleteDraftTask
  await input.fill("");

  // Draft should be removed from sidebar
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"]`),
  ).not.toBeAttached();

  // Task type picker should still show "blank", not the default
  await expect(
    page.locator(".task-type-row.selected .task-type-name"),
  ).toHaveText("blank");
});
