import { existsSync } from "node:fs";
import { blockedCommand } from "../lib/blocked-command";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  steerMessage,
  killSession,
  responseTimeout,
  assistantText,
  openUndoMenu,
  chooseUndo,
} from "./fixtures";

// Pi does not support conversation undo.
test(
  "undo restores the removed prompt when an identical prompt remains",
  { tag: "@no-pi" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    const marker = "repeat-undo-probe";
    const prompt = `Please reply with "${marker}"`;
    const stop = page.locator(".btn-stop:visible");
    const replies = assistantText(page, marker);
    const prompts = page.locator(".message-wrapper", {
      has: page.locator(".user-message:not(.pending)", { hasText: prompt }),
    });
    const composer = page.locator(".input-textarea:visible").first();

    await enterSession(page);
    await sendMessage(page, 'Please reply with "repeat-undo-ready"');
    await expect(assistantText(page, "repeat-undo-ready")).toBeVisible({
      timeout,
    });
    await expect(stop).toHaveCount(0, { timeout });

    for (const count of [1, 2]) {
      await sendMessage(page, prompt);
      await expect(replies).toHaveCount(count, { timeout });
      await expect(stop).toHaveCount(0, { timeout });
    }

    await page.reload();
    await expect(prompts).toHaveCount(2, { timeout });
    await expect(composer).toHaveValue("");
    await openUndoMenu(prompts.last());
    await chooseUndo(page, "Undo conversation");

    await expect(prompts).toHaveCount(1, { timeout });
    await expect(replies).toHaveCount(1, { timeout });
    await expect(composer).toHaveValue(prompt);
  },
);

// Claude-only: Claude queues submitted prompts while a tool is running.
test(
  "Claude exit recovers a queued repeat of an earlier confirmed prompt",
  { tag: "@claude-only" },
  async ({ page, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "repeat-exit", "sleep 15");
    const timeout = responseTimeout(agentType);
    const prompt = 'Please reply with "repeat-exit-probe"';
    const confirmed = page.locator(".user-message:not(.pending)", {
      hasText: prompt,
    });
    const composer = page.locator(".input-textarea:visible").first();
    await enterSession(page);
    await sendMessage(page, 'Please reply with "repeat-exit-ready"');
    await expect(assistantText(page, "repeat-exit-ready")).toBeVisible({
      timeout,
    });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    await sendMessage(page, prompt);
    await expect(assistantText(page, "repeat-exit-probe")).toBeVisible({
      timeout,
    });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    await expect(confirmed).toHaveCount(1);

    try {
      await sendMessage(page, gate.prompt);
      await expect(
        page.locator(".tool-call", { hasText: "sleep 15" }),
      ).toBeVisible({ timeout });
      await expect.poll(() => existsSync(gate.started)).toBe(true);
      await steerMessage(page, prompt);
      await expect(
        page.locator(".user-message.ack-2", { hasText: prompt }),
      ).toBeVisible({ timeout });
      await killSession(page, agentType);

      await expect(composer).toHaveValue(prompt, { timeout });
      await expect(confirmed).toHaveCount(1);
    } finally {
      gate.release();
    }
  },
);
