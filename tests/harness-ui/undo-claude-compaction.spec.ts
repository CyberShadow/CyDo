import {
  test,
  expect,
  enterSession,
  sendMessage,
  taskDetailsToggle,
  assistantText,
  openUndoMenu,
  chooseUndo,
  killSession,
  responseTimeout,
} from "./fixtures";

// Claude only: exercises the native /compact command and its undo transcript.
test(
  "Claude undo restores submitted prompts and /compact across native compaction",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    const target = 'Please reply with "before-compact-undo"';
    const after = 'Please reply with "after-compact-undo"';
    await enterSession(page);
    for (const [prompt, reply] of [
      ['Please reply with "retained-compact-undo"', "retained-compact-undo"],
      [target, "before-compact-undo"],
    ]) {
      await sendMessage(page, prompt);
      await expect(assistantText(page, reply)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
    }
    await taskDetailsToggle(page).click();
    const panel = page.getByRole("region", { name: "Task details" });
    await panel.getByRole("button", { name: "Compact", exact: true }).click({
      timeout,
    });
    await panel
      .getByRole("textbox", { name: "Compaction focus" })
      .press("Enter");
    await expect(page.locator(".compact-boundary-message")).toContainText(
      "[manual]",
      { timeout },
    );
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    await sendMessage(page, after);
    await expect(
      page.locator(".user-message:not(.pending)", { hasText: after }),
    ).toBeVisible({ timeout });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    await killSession(page, agentType);
    const input = page.locator(".input-textarea:visible");
    await expect(input).toHaveValue("");
    const row = page.locator(".message-wrapper", {
      has: page.locator(".user-message", { hasText: target }),
    });
    await openUndoMenu(row);
    await chooseUndo(page, "Undo conversation");
    await expect(input).toHaveValue(/\S/, { timeout });
    expect(await input.inputValue()).toBe(
      [target, "/compact", after].join("\n\n"),
    );
    await expect(assistantText(page, "retained-compact-undo")).toBeVisible({
      timeout,
    });
  },
);

// Claude only: exercises undo with text resembling Claude's native command output.
test(
  "Claude undo restores a submitted prompt that quotes a local-command tag",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    const submitted =
      '<local-command-stdout>Example text</local-command-stdout> Please reply with "literal-stdout-prompt"';
    await enterSession(page);
    for (const [prompt, reply] of [
      [
        'Please reply with "retained-literal-control"',
        "retained-literal-control",
      ],
      [submitted, "literal-stdout-prompt"],
    ]) {
      await sendMessage(page, prompt);
      await expect(assistantText(page, reply)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
    }
    await killSession(page, agentType);
    const input = page.locator(".input-textarea:visible");
    await expect(input).toHaveValue("");
    const row = page.locator(".message-wrapper", {
      has: page.locator(".user-message", { hasText: submitted }),
    });
    await openUndoMenu(row);
    await chooseUndo(page, "Undo conversation");
    await expect(assistantText(page, "literal-stdout-prompt")).toHaveCount(0);
    await expect(input).toHaveValue(submitted);
  },
);
