/**
 * Reproducer for duplicate sub-task result delivery in Codex sessions.
 *
 * Bug: When a Codex sub-task completes, the result is delivered twice:
 *   1. Correctly via the MCP tool result (pending promise fulfillment)
 *   2. Spuriously via deliverBatchResults() which sends a "[SYSTEM: Sub-task
 *      results] ... A Task batch completed" user message
 *
 * Root cause: closeStdin() on Codex sessions synchronously fires exitHandler_(0),
 * which triggers onExit before onToolCallDelivered cleans up taskDeps. The onExit
 * handler sees the child still in taskDeps and takes the batch delivery path.
 *
 * This test sends a simple sub-task prompt and asserts that the spurious
 * "A Task batch completed" message does NOT appear in the parent's message list.
 */
import {
  test,
  expect,
  activeStatusBand,
  assistantText,
  enterSession,
  sendMessage,
} from "./fixtures";

// Codex only: reproduces duplicate Task delivery on the Codex turn
// lifecycle (9ad42d18).
test("codex sub-task result should not be delivered twice", { tag: "@codex-only" }, async ({
  page,
}) => {
  await enterSession(page);

  // Create a sub-task that replies with a known marker.
  await sendMessage(page, 'call task research reply with "unique-subtask-marker"');

  // Wait for the sub-task result to appear in the Task tool result container.
  // Scoping to .tool-result-container .cydo-task-spec confirms normal MCP
  // delivery rather than matching the submitted prompt.
  const messageList = page.locator('[style*="display: contents"] .message-list');
  await expect(
    messageList
      .locator(".tool-result-container .cydo-task-spec")
      .getByText("unique-subtask-marker"),
  ).toBeVisible();

  // Wait for the child task to exit and the parent to settle back to idle.
  // Because the backend publishes idle before settleIdle() pumps the mailbox,
  // send a follow-up turn to the parent: its write is ordered behind any
  // mailbox batch delivery in the session queue, so once the follow-up reply
  // arrives and the parent is idle again, any duplicate batch delivery would
  // already be rendered.
  const childIcon = page.locator(
    ".sidebar-item[data-tid]:not(.active) .task-type-icon",
  );
  await expect(childIcon).toHaveCount(1);
  await expect(childIcon).toHaveClass(/\b(completed|resumable|failed)\b/);
  const statusBand = activeStatusBand(page);
  await expect(statusBand).toHaveAttribute("data-status", "idle");

  await sendMessage(page, 'Please reply with "after-subtask-check"');
  await expect(assistantText(page, "after-subtask-check")).toBeVisible();
  await expect(statusBand).toHaveAttribute("data-status", "idle");

  const batchMessages = messageList.locator(
    ".result-divider.system-user-message",
    { hasText: "Sub-task results" },
  );
  const count = await batchMessages.count();
  expect(
    count,
    'Spurious "Sub-task results" message found — sub-task result was delivered twice',
  ).toBe(0);
});
