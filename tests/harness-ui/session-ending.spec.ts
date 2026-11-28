import { readFileSync } from "node:fs";
import type { TaskMessage } from "../../web/src/protocol";
import {
  activeStatusBand,
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
} from "./fixtures";

function stopCopilotChildren(pid: number, stopped: number[]) {
  const children = readFileSync(`/proc/${pid}/task/${pid}/children`, "utf8")
    .trim()
    .split(/\s+/)
    .filter(Boolean)
    .map(Number);
  for (const child of children) {
    try {
      const args = readFileSync(`/proc/${child}/cmdline`, "utf8").split("\0");
      if (!args.includes("--headless") || !args.includes("--stdio")) continue;
      process.kill(child, "SIGSTOP");
      stopped.push(child);
    } catch (error) {
      const code = (error as NodeJS.ErrnoException).code;
      if (code !== "ENOENT" && code !== "ESRCH") throw error;
    }
  }
}

function resumeCopilotChildren(stopped: number[]) {
  for (const child of stopped) {
    try {
      process.kill(child, "SIGCONT");
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error;
    }
  }
}

// Codex excluded: Codex closeStdin completed synchronously, so the
// transient Ending state could not be observed (26ce19f2).
test("End button shows ending state then session exits", { tag: "@no-codex" }, async ({
  page,
  agentType,
}) => {
  // Codex's closeStdin() fires the exit callback synchronously, so the "Ending..."
  // state is only visible for < 1 ms — too brief for Playwright's polling to detect.
  // The codex synchronous-exit behaviour is a separate issue; skip here.

  await enterSession(page);

  // Run a short sleep command so the agent stays busy when End is pressed,
  // then exits naturally once the subprocess completes (~ 5 s after End click).
  // Claude does not cancel a running subprocess on stdin close; it waits for
  // completion, after which it reads EOF and exits.
  await sendMessage(page, "run command sleep 5");

  // Wait for the agent to start processing (tool call visible)
  await expect(page.locator(".tool-call")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // Click the End button
  await page.locator(".btn-banner-end").click();

  // The End button should disappear (or be hidden)
  await expect(page.locator(".btn-banner-end")).not.toBeVisible();

  const ending = activeStatusBand(page).and(
    page.locator('[data-status="ending"]'),
  );
  const stop = page.locator(".btn-banner-stop");
  const archive = page.locator(".btn-banner-archive");

  // Claude must expose the ending state before completion.
  const deadline = Date.now() + 5_000;
  let sawEnding = false;
  let sawArchive = false;
  while (Date.now() < deadline) {
    sawEnding ||= await ending.isVisible();
    sawArchive ||= await archive.isVisible();
    if (sawEnding || sawArchive) break;
    await page.waitForTimeout(25);
  }
  expect(sawEnding || (agentType !== "claude" && sawArchive)).toBe(true);

  if (agentType === "claude") {
    await expect(async () => {
      expect(await ending.isVisible()).toBe(true);
      expect(await stop.isVisible()).toBe(true);
    }).toPass();
  }

  // The textarea should still be enabled (user can keep typing drafts)
  const textarea = page.locator(".input-textarea").first();
  await expect(textarea).toBeEnabled();

  // But the Send button should be disabled
  await expect(page.locator(".btn-send").first()).toBeDisabled();

  // Eventually the session should exit and show the Archive button
  await expect(page.locator(".btn-banner-archive")).toBeVisible();

  // The status band returns to idle once the task ends.
  await expect(activeStatusBand(page)).toHaveAttribute("data-status", "idle");
});

// Copilot excluded: Copilot did not support the background-command fixture
// when introduced (26ce19f2).
test("background command output re-enters processing state", { tag: "@no-copilot" }, async ({
  page,
  agentType,
}) => {

  // Track task_updated isProcessing transitions via WebSocket frames.
  // The re-entry window may be brief (< 200ms for Claude) so we can't rely on
  // DOM visibility — instead we observe the backend broadcast directly.
  const processingTransitions: boolean[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (data.type === "task_updated" && data.task) {
          const last = processingTransitions.at(-1);
          if (last !== data.task.isProcessing) {
            processingTransitions.push(data.task.isProcessing);
          }
        }
      } catch {
        /* ignore non-JSON frames */
      }
    });
  });

  await enterSession(page);

  // Use a background command with quick yield - the turn completes fast,
  // then the command continues running in the background.
  const cmd =
    agentType === "codex"
      ? "run background command sleep 3"
      : "run command with timeout 1000 sleep 5";
  await sendMessage(page, cmd);

  const timeout = responseTimeout(agentType);

  // Wait for the turn to complete — "Done." text appears
  await expect(assistantText(page, "Done.")).toBeVisible({ timeout });

  // After the first turn ends (isProcessing goes false), the background command
  // eventually completes and triggers a new turn — isProcessing goes true again.
  // Assert that the transitions array contains a false→true re-entry after the
  // initial true→false turn-end, i.e. at least one true after a false.
  await expect(async () => {
    const falseIdx = processingTransitions.indexOf(false);
    expect(falseIdx).toBeGreaterThanOrEqual(0); // turn completed
    const reentry = processingTransitions.slice(falseIdx + 1).includes(true);
    expect(reentry).toBe(true); // re-entered processing
  }).toPass();
});

// Copilot keeps its SDK route alive while the current turn finishes.
test("Kill stays enabled while Copilot is ending", { tag: "@copilot-only" }, async ({
  page,
  agentType,
  backend,
}) => {
  await enterSession(page);
  await sendMessage(page, "run command sleep 5");
  await expect(page.locator(".tool-call")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const stopped: number[] = [];
  try {
    // Hold the real SDK process so it cannot consume EOF before the UI assertion.
    stopCopilotChildren(backend.pid, stopped);
    expect(stopped.length).toBeGreaterThan(0);
    await page.locator(".btn-banner-end").click();
    await expect(activeStatusBand(page)).toHaveAttribute("data-status", "ending");
    await expect(page.locator(".btn-banner-end")).not.toBeVisible();
    const kill = page.locator(".btn-banner-stop");
    await expect(kill).toBeVisible();
    await expect(kill).toBeEnabled();
  } finally {
    resumeCopilotChildren(stopped);
  }
  await expect(page.locator(".btn-banner-archive")).toBeVisible();
});

// Claude exposes the real agent process exit code for the interrupted task.
test("Kill ends a session that is slow to exit", { tag: "@claude-only" }, async ({
  page,
  agentType,
}) => {
  // The process exit code is available on the wire, while the task bar
  // only shows whether the process is still alive.
  const exitCodes: number[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", ({ payload }) => {
      const frame: Partial<TaskMessage> = JSON.parse(payload.toString());
      const { event } = frame;
      if (event?.type === "process/exit") {
        exitCodes.push(event.code);
      }
    });
  });

  await enterSession(page);
  const command = "run command tail -f /dev/null";
  await sendMessage(page, command);
  await expect(page.locator(".tool-call", { hasText: "tail -f /dev/null" })).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await page.getByRole("button", { name: "End", exact: true }).click();
  const band = activeStatusBand(page);
  const kill = page.getByRole("button", { name: "Kill", exact: true });
  const archive = page.getByRole("button", { name: "Archive", exact: true });
  await expect(band).toHaveAttribute("data-status", "ending");
  await expect(kill).toBeVisible();
  await expect(kill).toBeEnabled();

  // Leave End in effect long enough to catch an automatic force-kill.
  await page.waitForTimeout(3_000);
  await expect(band).toHaveAttribute("data-status", "ending");
  await expect(archive).not.toBeVisible();

  await kill.click();
  await expect(archive).toBeVisible({ timeout: 5_000 });
  expect(exitCodes).toEqual([-9]);
  await expect(
    page.locator(".sidebar-item.active .task-type-icon.failed"),
  ).toBeVisible({ timeout: 5_000 });

  await page.reload();
  await expect(
    page.locator(".message.user-message", { hasText: command }),
  ).toBeVisible();
});
