/**
 * Reproducer for sub-task terminal agent errors being dropped.
 *
 * Bug: when a sub-task's agent failed terminally mid-turn (e.g. Codex reports
 * usageLimitExceeded), the driver discarded the error carried by the failed
 * turn/completed notification and emitted an empty "success" turn/result. The
 * sub-task was then finalized as a successful completion with a blank summary,
 * so the parent's Task tool call returned a blank response.
 *
 * The mock API answers the child's prompt with HTTP 429
 * {"error":{"type":"usage_limit_reached"}}, which the real Codex binary
 * translates into an `error` notification plus turn/completed status=failed.
 * The parent must receive a Task result carrying the usage-limit message.
 */
import {
  defaultBackendDbPath,
  enterSession,
  expect,
  queryLiveBackendDb,
  sendMessage,
  test,
} from "./fixtures";

// Codex only: drives a terminal Codex Responses usage-limit error
// (3dad7a36).
test(
  "codex sub-task terminal error is delivered to the parent",
  { tag: "@codex-only" },
  async ({ page }) => {
    await enterSession(page);

    await sendMessage(page, "call task research fail with usage limit");

    // The parent's Task tool result must surface the child's error message
    // instead of a blank response.
    const messageList = page.locator(
      '[style*="display: contents"] .message-list',
    );
    await expect(
      messageList.getByText(/hit your usage limit/i).last(),
    ).toBeVisible();
    const [child] = queryLiveBackendDb<{
      status: string;
      result_text: string | null;
      failure_text: string;
    }>(
      defaultBackendDbPath,
      "SELECT status, result_text, failure_text FROM tasks WHERE relation_type = 'subtask'",
    );
    expect(child.status).toBe("failed");
    expect(child.failure_text).toMatch(/hit your usage limit/i);
    expect(child.result_text ?? "").toBe("");
  },
);
