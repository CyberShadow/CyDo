import {
  assistantText,
  enterSession,
  expect,
  expectTaskSettingsScroll,
  responseTimeout,
  sendMessage,
  taskDetailsToggle,
  test,
} from "./fixtures";

// Claude alone accepts focus instructions with manual compaction.
test(
  "submits compaction focus with Enter",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    await enterSession(page);
    await sendMessage(page, 'Please reply with "task-panel-focus-ready"');
    await expect(assistantText(page, "task-panel-focus-ready")).toBeVisible({
      timeout,
    });

    await taskDetailsToggle(page).click();
    const panel = page.getByRole("region", { name: "Task details" });
    const compact = panel
      .locator(".task-panel-header-row")
      .getByRole("button", { name: "Compact", exact: true });
    const focus = panel.getByRole("textbox", { name: "Compaction focus" });
    await expect(focus).toBeHidden();
    await expect(compact).toBeEnabled({ timeout });
    await compact.click();
    await expect(focus).toHaveAttribute("placeholder", "Focus (optional)");
    await page.setViewportSize({ width: 1440, height: 420 });
    await expectTaskSettingsScroll(panel, [compact, focus]);
    await focus.fill("  Keep task-panel focus evidence  ");
    await focus.press("Enter");

    await expect(panel).toBeHidden();
    await expect(page.locator(".compact-boundary-message")).toBeVisible({
      timeout,
    });
    await expect(
      page.locator(".user-message:not(.synthetic-message)", {
        hasText: "<command-name>/compact</command-name>",
      }),
    ).toHaveText(
      [
        "<command-name>/compact</command-name>",
        "<command-message>compact</command-message>",
        "<command-args>Keep task-panel focus evidence</command-args>",
      ].join("\n"),
      { timeout },
    );
  },
);
