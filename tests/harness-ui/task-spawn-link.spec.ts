import { test, expect, enterSession, sendMessage } from "./fixtures";

test("parent tool-call card shows a task link to spawned subtask", async ({
  page,
}) => {
  await enterSession(page);
  await sendMessage(page, 'call task research reply with "ping"');

  // Wait for the spawned task's input spec header to become a link.
  const link = page
    .locator('[style*="display: contents"] .message-list')
    .locator(
      '.tool-call > .tool-input-formatted > .cydo-task-spec > a[data-testid="cydo-task-spec-open"]',
    )
    .first();
  await expect(link).toBeVisible();

  // Verify href targets a numeric task id.
  const href = await link.getAttribute("href");
  expect(href).toMatch(/\/task\/\d+$/);

  const destination = new URL(href!, page.url()).href;
  expect(destination).not.toBe(page.url());
  await link.click();
  await expect(page).toHaveURL(destination);
});
