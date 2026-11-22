import {
  test,
  expect,
  enterSession,
  sendMessage,
  killSession,
  responseTimeout,
  assistantText,
} from "./fixtures";

test("history survives page reload", async ({ page, agentType }) => {
  await enterSession(page);
  await sendMessage(page, 'Please reply with "persistent"');

  await expect(assistantText(page, "persistent")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await killSession(page, agentType);

  await expect(
    page.locator(".message.user-message", { hasText: "persistent" }),
  ).toBeVisible();

  await page.reload();

  await page
    .locator(".sidebar-item .sidebar-label", { hasText: "persistent" })
    .click();

  await expect(
    page.locator(".message.user-message", { hasText: "persistent" }),
  ).toBeVisible();
});

test("session stop shows resume button", async ({ page, agentType }) => {
  await enterSession(page);
  await sendMessage(page, 'Please reply with "before-stop"');

  await expect(assistantText(page, "before-stop")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await killSession(page, agentType);
  await expect(page.locator(".btn-banner-resume")).toBeVisible();
});
