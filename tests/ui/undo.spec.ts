import {
  test,
  expect,
  enterSession,
  openUndoMenu,
  chooseUndo,
  sendMessage,
  killSession,
  assistantText,
} from "./fixtures";

// Codex excluded: checks the non-Codex JSONL undo path rather than Codex
// native rollback (15d7792c).
test(
  "offline assistant undo retains its prompt",
  async ({ page, agentType }) => {
    const prompt = "ASSISTANT_UNDO_PROMPT";
    const selected = "ASSISTANT_UNDO_SELECTED";
    const later = "ASSISTANT_UNDO_LATER";

    await enterSession(page);
    await sendMessage(page, `Reply exactly with ${selected}. ${prompt}`);
    await expect(assistantText(page, selected)).toBeVisible();
    await sendMessage(page, `Reply exactly with ${later}`);
    await expect(assistantText(page, later)).toBeVisible();

    let assistant = page
      .locator(".message-wrapper", {
        has: page.locator(".assistant-message", { hasText: selected }),
      })
      .last();
    const liveMenu = await openUndoMenu(assistant);
    // Assistant boundaries never carry a file checkpoint, even during live
    // JSONL reconciliation.
    await expect(
      liveMenu.getByRole("menuitem", { name: "Undo files only", exact: true }),
    ).toHaveCount(0);
    await page.keyboard.press("Escape");

    await killSession(page, agentType);
    await page.reload();
    await expect(assistantText(page, selected)).toBeVisible();
    assistant = page
      .locator(".message-wrapper", {
        has: page.locator(".assistant-message", { hasText: selected }),
      })
      .last();
    const endedMenu = await openUndoMenu(assistant);
    await expect(
      endedMenu.getByRole("menuitem", { name: "Undo files only", exact: true }),
    ).toHaveCount(0);
    await expect(endedMenu).toContainText(
      "Remove this response and later history?",
    );
    await expect(endedMenu).toContainText(
      "The preceding prompt will remain.",
    );
    await chooseUndo(page, "Undo conversation");

    await expect(assistantText(page, selected)).toHaveCount(0);
    await expect(assistantText(page, later)).toHaveCount(0);
    await expect(
      page.locator(".message.user-message:not(.pending)", { hasText: prompt }),
    ).toBeVisible();
  },
);
