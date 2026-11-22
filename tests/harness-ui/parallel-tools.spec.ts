import { test, expect, enterSession, sendMessage, responseTimeout } from "./fixtures";

// Claude-only: restriction unexamined; this drives a live agent through
// parallel tool calls in one assistant message, which has not been verified on
// Codex or Copilot.
test("parallel tool calls render in a single assistant message", { tag: "@claude-only" }, async ({ page, agentType }) => {

  await enterSession(page);
  await sendMessage(page, "run parallel commands echo one and echo two");

  const timeout = responseTimeout(agentType);

  // Wait for both tool calls to appear
  await expect(page.locator(".tool-call")).toHaveCount(2, { timeout });

  // CRITICAL: both tool calls must be inside a single assistant message
  const msgsWithTools = page.locator(".message.assistant-message:has(.tool-call)");
  await expect(msgsWithTools).toHaveCount(1, { timeout });

  // Both tool names should be visible within that one message
  await expect(msgsWithTools.locator(".tool-name")).toHaveCount(2, { timeout });
});
