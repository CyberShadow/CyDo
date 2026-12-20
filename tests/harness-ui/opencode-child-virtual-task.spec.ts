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

    await test.step("opens the original child from copied fork history", async () => {
      await page.locator(`.sidebar-item[data-tid="${owner}"]`).click();
      await expect(page).toHaveURL(new RegExp(`/task/${owner}$`));
      const ownerPane = taskPane(page, owner);
      const reply = "OpenCode owner after child spawn";
      await sendMessage(ownerPane, `reply with "${reply}"`);
      const boundary = ownerPane.locator(".message-wrapper").filter({
        has: page
          .locator(".assistant-message")
          .getByText(reply, { exact: true }),
      });
      await expect(boundary).toBeVisible({ timeout });
      await boundary.hover();
      await boundary
        .getByRole("button", { name: "Fork session after this point" })
        .click();

      await expect
        .poll(() => currentTaskTid(page), { timeout })
        .not.toBe(owner);
      const fork = currentTaskTid(page);
      expect(fork).not.toBe(child);
      const copiedChip = taskPane(page, fork).getByTestId(
        "opencode-child-open",
      );
      await expect(copiedChip).toBeVisible({ timeout });
      await copiedChip.click();
      await expect(page).toHaveURL(new RegExp(`/task/${child}$`));
    });
  },
);
