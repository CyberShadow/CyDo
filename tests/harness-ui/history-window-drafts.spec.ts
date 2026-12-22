import { readFileSync, rmSync, writeFileSync } from "node:fs";
import {
  test,
  expect,
  enterSession,
  currentTaskTid,
  sendMessage,
  steerMessage,
  killSession,
  responseTimeout,
  assistantText,
  openUndoMenu,
  chooseUndo,
} from "./fixtures";
import { withTestAgentEnvironment } from "../lib/config";
import { claudeHasEnqueued } from "../lib/history";

test.use({
  cydoConfig: async ({}, use) => {
    const original = readFileSync(
      "/tmp/playwright-home/.config/cydo/config.yaml",
      "utf8",
    );
    const prefix = withTestAgentEnvironment("").trimEnd() + "\n";
    expect(original.startsWith(prefix)).toBe(true);
    await use(`${original.slice(prefix.length).trimEnd()}
ui:
  history:
    initial_events: 1
`);
  },
});

// Claude-only: checks draft recovery for sends accepted by Claude's native queue.
test(
  "a bounded Claude reload keeps completed queued sends out of the draft",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    const release = "/tmp/cydo-test-workspace/joined-undo-reply.release";
    const replies = [
      "queued-draft-one",
      "queued-draft-two",
      "queued-draft-three",
    ];
    const prompts = replies.map((reply) => `reply with "${reply}"`);
    const userRows = page.locator(".message.user-message", {
      hasText: /reply with "queued-draft-(one|two|three)"/,
    });
    const composer = page.locator(".input-textarea:visible").first();
    await enterSession(page);
    await sendMessage(page, 'reply with "queue-bootstrap"');
    await expect(assistantText(page, "queue-bootstrap")).toBeVisible({
      timeout,
    });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    try {
      await sendMessage(page, "Claude joined Undo fixture");
      await expect(page.locator(".btn-stop:visible")).toBeVisible({ timeout });
      const tid = currentTaskTid(page);
      for (const prompt of prompts) await steerMessage(page, prompt);
      await expect
        .poll(() => claudeHasEnqueued(tid, ...prompts), { timeout })
        .toBe(true);
      writeFileSync(release, "");
      for (const reply of replies)
        await expect(assistantText(page, reply)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
      await expect(userRows).toHaveText(prompts, { timeout });

      const liveBubble = await userRows.first().elementHandle();
      await killSession(page, agentType);
      await expect
        .poll(() => liveBubble.evaluate((node) => node.isConnected), {
          timeout,
        })
        .toBe(false);
      const all = page.getByTestId("history-load-all");
      await expect(all).toBeEnabled({ timeout });
      await expect(composer).toHaveValue("");
      await all.click();
      await expect(userRows).toHaveText(prompts, { timeout });
      await expect(composer).toHaveValue("");
    } finally {
      rmSync(release, { force: true });
    }
  },
);

// Pi and agy do not support conversation undo.
test(
  "bounded undo recovers only the removed prompt",
  { tag: ["@no-pi", "@no-agy"] },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    const kept = "run command echo kept-before-undo";
    const removed = 'Please reply with "removed-by-undo"';
    await enterSession(page);
    await sendMessage(page, kept);
    await expect(
      page.locator(".tool-call", { hasText: "kept-before-undo" }),
    ).toBeVisible({ timeout });
    await expect(assistantText(page, "Done.")).toBeVisible({ timeout });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    await sendMessage(page, removed);
    await expect(assistantText(page, "removed-by-undo")).toBeVisible({
      timeout,
    });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });

    const message = page.locator(".message-wrapper", {
      has: page.locator(".user-message", { hasText: removed }),
    });
    await openUndoMenu(message);
    await chooseUndo(page, "Undo conversation");
    await expect(page.locator(".input-textarea:visible").first()).toHaveValue(
      removed,
      { timeout },
    );
    await expect(page.getByTestId("history-load-all")).toBeEnabled({ timeout });
  },
);
