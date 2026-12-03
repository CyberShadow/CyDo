import { readFileSync } from "node:fs";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  killSession,
  responseTimeout,
  assistantText,
  openUndoMenu,
  chooseUndo,
} from "./fixtures";
import { withTestAgentEnvironment } from "../lib/config";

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

// Claude-only: exercises the CLI's native queued-send merge.
test(
  "a bounded Claude reload does not restore already merged sends",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    await enterSession(page);
    await sendMessage(page, "run command sleep 15");
    await expect(
      page.locator(".tool-call", { hasText: "sleep 15" }),
    ).toBeVisible({ timeout });

    for (const prompt of [
      "reply with text 1",
      "reply with text 2",
      "reply with text 3",
    ])
      await sendMessage(page, prompt);
    const stop = page.locator(".btn-stop:visible");
    await stop.click();
    const merged = page.locator(".message.user-message", {
      hasText: /reply with text [123]/,
    });
    const combined =
      /reply with text 1\s*reply with text 2\s*reply with text 3/;
    await expect(merged).toHaveText([combined], { timeout });
    await expect(stop).toHaveCount(0, { timeout });

    const liveBubble = await merged.elementHandle();
    await killSession(page, agentType);
    await expect
      .poll(() => liveBubble.evaluate((node) => node.isConnected), { timeout })
      .toBe(false);
    const all = page.getByTestId("history-load-all");
    await expect(all).toBeEnabled({ timeout });
    const composer = page.locator(".input-textarea:visible").first();
    await expect(composer).toHaveAttribute("aria-busy", "false");
    await expect(composer).toHaveValue("");
    await all.click();
    await expect(merged).toHaveText([combined], { timeout });
    await expect(composer).toHaveValue("");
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
