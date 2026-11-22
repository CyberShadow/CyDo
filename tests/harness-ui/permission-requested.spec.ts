import { writeFileSync } from "fs";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
} from "./fixtures";

// Copilot only: asserts the Copilot SDK permission.requested event
// (f9bd5007).
test("copilot built-in tool with permission auto-approval", { tag: "@copilot-only" }, async ({
  page,
  agentType,
}) => {

  // Create a file for the view tool to read.
  writeFileSync(
    "/tmp/cydo-test-workspace/perm-test.txt",
    "permission-test-content\n",
  );

  await enterSession(page);
  await sendMessage(
    page,
    "use builtin view /tmp/cydo-test-workspace/perm-test.txt",
  );

  // The built-in view tool should execute after permission auto-approval.
  // Verify the tool appears in the UI (tool.execution_start/complete events).
  await expect(page.locator(".tool-name", { hasText: "view" })).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const viewToolCall = page
    .locator(".tool-call")
    .filter({ has: page.locator(".tool-name", { hasText: "view" }) })
    .last();
  const viewResultHeader = viewToolCall.locator(".tool-result-header");
  const viewResultContainer = viewToolCall.locator(".tool-result-container");
  const viewResult = viewToolCall.locator(".tool-result", {
    hasText: "permission-test-content",
  });

  await expect(async () => {
    if (
      (await viewResultHeader.isVisible()) &&
      !(await viewResultContainer.isVisible())
    ) {
      await viewResultHeader.click();
    }
    // Sample only: a waiting assertion would keep toPass from re-clicking
    // when the result collapses after this check saw it expanded.
    expect(await viewResult.isVisible()).toBe(true);
  }).toPass({ timeout: responseTimeout(agentType) });

  // Verify the session completes (assistant responds after tool result).
  await expect(assistantText(page, "Done.")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
});
