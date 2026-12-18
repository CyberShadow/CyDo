import {
  test,
  expect,
  enterSession,
  sendMessage,
  killResumableSession,
  killSession,
  responseTimeout,
  assistantText,
} from "./fixtures";

// Checks replay of Codex’s native fileChange item.
test(
  "codex reload replays a file change",
  { tag: "@codex-only" },
  async ({ page, agentType }) => {
    await enterSession(page);
    await sendMessage(page, "codex filechange create fixture");
    await expect(assistantText(page, "Done.")).toBeVisible({
      timeout: responseTimeout(agentType),
    });

    const activeTaskRow = page.locator(".sidebar-item.active").first();
    await expect(activeTaskRow).toBeVisible();
    const taskTid = await activeTaskRow.getAttribute("data-tid");
    expect(taskTid).toBeTruthy();

    await killSession(page, agentType);
    await page.reload();
    const reloadedTaskRow = page
      .locator(`.sidebar-item[data-tid="${taskTid!}"]`)
      .first();
    await expect(reloadedTaskRow).toBeVisible();
    await reloadedTaskRow.click();
    await expect(reloadedTaskRow).toHaveClass(/active/);

    const tool = page
      .locator(".tool-call")
      .filter({ has: page.locator(".tool-name", { hasText: /fileChange/i }) })
      .last();
    await expect(tool).toBeVisible({ timeout: responseTimeout(agentType) });

    await tool.locator(".tool-header").hover();
    const viewBtn = tool.locator(".tool-view-file");
    await expect(viewBtn).toBeVisible();
    await viewBtn.click();
    await expect(page.locator(".file-viewer")).toBeVisible();
    await expect(page.locator(".file-viewer")).toContainText(
      "codex-fileviewer-create.txt",
    );
  },
);

test("sending message to stopped session auto-resumes it", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, 'Please reply with "before-auto"');

  await expect(assistantText(page, "before-auto")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await killResumableSession(page);

  // Instead of clicking Resume, send a message directly via the input box
  await sendMessage(page, 'Please reply with "after-auto"');

  await expect(assistantText(page, "after-auto")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
});
