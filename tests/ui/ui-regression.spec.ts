import {
  test,
  expect,
  enterSession,
  sendMessage,
  killSession,
  responseTimeout,
  assistantText,
} from "./fixtures";

test("sidebar status dot reflects session state", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, 'Please reply with "dot-test"');

  const sidebarItem = page.locator(".sidebar-item", {
    hasText: "dot-test",
  });
  await expect(sidebarItem).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await expect(assistantText(page, "dot-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await expect(sidebarItem.locator(".task-type-icon.alive")).toBeVisible();

  await killSession(page, agentType);

  await expect(sidebarItem.locator(".task-type-icon.failed")).toBeVisible();
});

test(
  "multi-client navigation isolation",
  async ({ page, agentType, context }) => {
    const pageA = page;
    const pageB = await context.newPage();

    await enterSession(pageA);
    await enterSession(pageB);

    await sendMessage(pageA, 'Please reply with "isolation-a"');

    await expect(
      pageA.locator(".message.user-message", { hasText: "isolation-a" }),
    ).toBeVisible();

    await expect(
      pageB.locator(".message.user-message", { hasText: "isolation-a" }),
    ).not.toBeVisible();

    await expect(
      pageB.locator(".sidebar-item .sidebar-label", { hasText: "isolation-a" }),
    ).toBeVisible();

    await pageB.close();
  },
);

test("auto-scroll stays at bottom for new messages", async ({
  page,
  agentType,
}) => {
  await enterSession(page);

  await sendMessage(page, 'Please reply with "scroll-test"');
  await expect(assistantText(page, "scroll-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const scrollTop = await page
    .locator(".message-list")
    .evaluate((el) => el.scrollTop);
  expect(scrollTop).toBeGreaterThanOrEqual(-1);
});
