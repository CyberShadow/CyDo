import { test, expect, enterSession, responseTimeout, assistantText } from "./fixtures";

test("sending from isolated draft applies the isolated entry-point prompt", async ({
  page,
  agentType,
}) => {
  await enterSession(page);

  await page.locator(".task-type-row", { hasText: "isolated" }).click();
  await expect(
    page.locator(".task-type-row.selected .task-type-name"),
  ).toHaveText("isolated");

  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill("isolated draft echo test");
  await page.locator(".btn-send:visible").first().click();

  await expect(assistantText(page, "The user's request follows")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  await expect(assistantText(page, "isolated draft echo test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
});
