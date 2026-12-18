import {
  currentTaskTid,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  taskPane,
  test,
} from "./fixtures";

// OpenCode only: opens a native child through its owner's subagent tool.
test(
  "opens an OpenCode child from its owner and sends a message from the child composer",
  { tag: "@opencode-only" },
  async ({ page, agentType }) => {
    await enterSession(page);
    await page.locator("button.task-type-row", { hasText: "blank" }).click();
    const prompt = 'reply with "OpenCode child ready"';
    await sendMessage(page, `spawn task ${prompt}`);
    const owner = currentTaskTid(page);
    const timeout = responseTimeout(agentType);
    const chip = taskPane(page, owner).getByTestId("opencode-child-open");
    await expect(chip).toBeVisible({ timeout });
    await chip.click();

    const child = currentTaskTid(page);
    expect(child).not.toBe(owner);
    const childRow = page.locator(`.sidebar-item[data-tid="${child}"]`);
    await expect(childRow).not.toHaveClass(/top-level/);
    await expect(childRow.locator(".task-type-icon-subtasks")).toBeVisible();
    const pane = taskPane(page, child);
    await expect(pane.getByText("parent agent", { exact: true })).toBeVisible({
      timeout,
    });
    await expect(
      pane.getByText("OpenCode child ready", { exact: true }),
    ).toBeVisible({ timeout });
    await sendMessage(pane, 'reply with "OpenCode child composer worked"');
    await expect(
      pane.getByText("OpenCode child composer worked", { exact: true }),
    ).toBeVisible({ timeout });
  },
);
