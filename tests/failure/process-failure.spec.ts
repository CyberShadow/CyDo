import { test, expect, enterSession, sendMessage } from "../harness-ui/fixtures";

test("process failure shows a notice on the restored draft", async ({ page }) => {
  await enterSession(page);
  await sendMessage(page, "hello");

  const draft = page.locator(".welcome-prompt");
  await expect(draft.locator("[role='alert']")).toBeVisible();
  await expect(draft.locator(".input-textarea")).toHaveValue("hello");
  await expect(page.locator(".user-message")).toHaveCount(0);
});

test("process failure shows error text", async ({ page }) => {
  await enterSession(page);
  await sendMessage(page, "hello");

  const draft = page.locator(".welcome-prompt");
  await expect(draft.locator("[role='alert']")).toContainText(
    "simulated process failure",
  );
  await expect(draft.locator(".input-textarea")).toHaveValue("hello");
  await expect(page.locator(".user-message")).toHaveCount(0);
});
