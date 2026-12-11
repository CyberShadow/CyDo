import type { TaskReloadMessage } from "../../web/src/protocol";
import { test, expect, enterSession, sendMessage } from "./fixtures";

// Claude-only: reproduces the Claude CLI backgrounding a Bash command that
// then holds its stdout open.
test("SwitchMode with orphaned process completes continuation", { tag: "@claude-only" }, async ({ page }) => {
  // Listen for task_reload broadcast frames to detect continuation completion.
  const reloadEvents: Array<Pick<TaskReloadMessage, "tid"> & Partial<Pick<TaskReloadMessage, "reason">>> = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (data.type === "task_reload") {
          reloadEvents.push({ tid: data.tid, reason: data.reason });
        }
      } catch { /* ignore non-JSON frames */ }
    });
  });

  await enterSession(page);

  // Create a sub-task of type blank. The sub-task's prompt triggers a two-step
  // sequence in the mock API:
  //   1. Bash tool: `tail -f /dev/null` with 2s timeout → Claude backgrounds it
  //   2. SwitchMode tool call → backend should process continuation
  //
  // With the bug (commit a60667b), the claude process hangs after SwitchMode
  // because the orphaned `tail -f /dev/null` holds stdout open and killAfterTimeout
  // is not called for continuation exits.
  await sendMessage(page, "call task blank run orphan then switchmode");

  // Wait for task_reload with reason "continuation". If the process hangs
  // (the bug), this will time out at 30s.
  await expect(async () => {
    const continuationReload = reloadEvents.find((e) => e.reason === "continuation");
    expect(continuationReload).toBeTruthy();
  }).toPass();
});
