/**
 * Backend restart / resume tests.
 *
 * Uses a test-scoped custom fixture that manages its own CyDo backend instance
 * with a `restart()` method, independent of the worker-scoped backend fixture.
 */
import { test as base, expect } from "../playwright-fixtures";
import { spawn, execSync, execFileSync } from "child_process";
import type { ChildProcess } from "child_process";
import type { Locator, Page } from "@playwright/test";
import {
  mkdirSync,
  rmSync,
  symlinkSync,
  cpSync,
  existsSync,
  readFileSync,
  writeFileSync,
} from "fs";
import {
  assistantText,
  enterSession,
  killBackend,
  queryLiveBackendDb,
  sendMessage,
} from "./fixtures";

// ---------------------------------------------------------------------------
// Custom fixture
// ---------------------------------------------------------------------------

type RestartableBackend = {
  port: number;
  baseURL: string;
  workDir: string;
  stop: () => Promise<void>;
  start: () => Promise<void>;
  restart: () => Promise<void>;
};

async function waitForBackend(
  baseURL: string,
  proc?: ChildProcess,
  timeoutMs = 540_000,
): Promise<void> {
  const processExited = proc
    ? new Promise<never>((_, reject) => {
        if (proc.exitCode !== null) {
          reject(
            new Error(
              `Backend process already exited with code ${proc.exitCode}`,
            ),
          );
          return;
        }
        proc.on("exit", (code, signal) => {
          reject(
            new Error(
              `Backend process exited with code ${code}` +
                `${signal ? ` (signal ${signal})` : ""} before becoming ready`,
            ),
          );
        });
      })
    : new Promise<never>(() => {});

  const polling = (async () => {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      try {
        const res = await fetch(baseURL);
        if (res.ok || res.status < 500) return;
      } catch {
        // not ready yet
      }
      await new Promise((r) => setTimeout(r, 300));
    }
    throw new Error(`Backend at ${baseURL} did not start in time`);
  })();

  await Promise.race([polling, processExited]);
}

function spawnBackend(
  workDir: string,
  workerHome: string,
  codexHome?: string,
): ChildProcess {
  return spawn(process.env.CYDO_BIN!, [], {
    detached: true,
    cwd: workDir,
    env: {
      ...process.env,
      CYDO_AUTH: "disabled",
      HOME: workerHome,
      CLAUDE_CONFIG_DIR: `${workerHome}/.claude`,
      XDG_DATA_HOME: `${workDir}/data`,
      ...(codexHome ? { CODEX_HOME: codexHome } : {}),
    },
    stdio: ["ignore", "inherit", "inherit"],
  });
}

const test = base.extend<{
  restartableBackend: RestartableBackend;
  relaySteer: boolean;
}>({
  relaySteer: [false, { option: true }],
  restartableBackend: async ({ relaySteer }, use, testInfo) => {
    const workDir = "/tmp/cydo-restart";
    const workerHome = `${workDir}/home`;

    rmSync(workDir, { recursive: true, force: true });
    mkdirSync(`${workDir}/data`, { recursive: true });
    symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);
    mkdirSync(`${workerHome}/.config/cydo`, { recursive: true });
    cpSync(
      "/tmp/playwright-home/.config/cydo/config.yaml",
      `${workerHome}/.config/cydo/config.yaml`,
    );

    if (relaySteer) {
      const relay = `${workDir}/codex-steer-relay.mjs`;
      const realCodexBin = execFileSync("sh", ["-lc", "command -v codex"], {
        encoding: "utf8",
      }).trim();
      writeFileSync(
        relay,
        `#!${process.execPath}\n${readFileSync("codex-steer-relay.mjs", "utf8")}`,
        { mode: 0o755 },
      );
      writeFileSync(
        `${workerHome}/.config/cydo/config.yaml`,
        `\nagents:\n  codex:\n    sandbox:\n      env:\n        CYDO_CODEX_BIN: ${relay}\n        CYDO_REAL_CODEX_BIN: ${realCodexBin}\n`,
        { flag: "a" },
      );
    }

    const claudeConfigDir = `${workerHome}/.claude`;
    mkdirSync(claudeConfigDir, { recursive: true });
    writeFileSync(
      `${claudeConfigDir}/settings.json`,
      JSON.stringify({
        hasCompletedOnboarding: true,
        theme: "dark",
        skipDangerousModePermissionPrompt: true,
        autoUpdates: false,
      }),
    );

    const codexHome = `${workDir}/codex-home`;
    mkdirSync(codexHome, { recursive: true });
    mkdirSync(`${codexHome}/shell_snapshots`, { recursive: true });
    writeFileSync(
      `${codexHome}/config.toml`,
      `model = "codex-mini-latest"
model_provider = "cydo-mock"
approval_policy = "never"
sandbox_mode = "danger-full-access"

[model_providers.cydo-mock]
name = "CyDo mock OpenAI"
base_url = "http://127.0.0.1:9000/v1"
wire_api = "responses"
requires_openai_auth = false
supports_websockets = false
`,
    );

    const baseURL = "http://localhost:3940";
    let proc = spawnBackend(workDir, workerHome, codexHome);
    try {
      await waitForBackend(baseURL, proc);
    } catch (e) {
      try {
        process.kill(-proc.pid!, "SIGTERM");
      } catch {}
      throw e;
    }

    const stop = async () => {
      await killBackend(proc);
      // Brief drain for agent children to finish writing JSONL —
      // restart tests read JSONL on the next start.
      await new Promise((r) => setTimeout(r, 5000));
    };

    const start = async () => {
      proc = spawnBackend(workDir, workerHome, codexHome);
      await waitForBackend(baseURL, proc);
    };

    const restart = async () => {
      await stop();
      await start();
    };

    await use({ port: 3940, baseURL, workDir, stop, start, restart });

    await killBackend(proc);
  },
  baseURL: async ({ restartableBackend }, use) => {
    await use(restartableBackend.baseURL);
  },
});

// ---------------------------------------------------------------------------
// Helper: wait for a task to appear in the sidebar
// ---------------------------------------------------------------------------

async function waitForSidebarTask(
  page: Page,
  labelText: string,
  timeoutMs = 540_000,
) {
  await expect(
    page.locator(".sidebar-item .sidebar-label", { hasText: labelText }),
  ).toBeVisible({ timeout: timeoutMs });
}

function sidebarTaskByLabel(page: Page, labelText: string): Locator {
  return page.locator(".sidebar-item:not(.sidebar-new-task)", {
    has: page.locator(".sidebar-label", { hasText: labelText }),
  });
}

async function openSidebarTaskByLabel(
  page: Page,
  labelText: string,
  timeoutMs = 540_000,
): Promise<Locator> {
  const row = sidebarTaskByLabel(page, labelText);
  await expect(row).toBeVisible({ timeout: timeoutMs });
  await row.click();
  await expect(row).toHaveClass(/active/, { timeout: timeoutMs });
  return row;
}

async function expectVisibleToolCall(
  page: Page,
  commandText: string,
  timeoutMs = 540_000,
): Promise<void> {
  await expect(
    page.locator(".tool-call:visible", { hasText: commandText }),
  ).toBeVisible({ timeout: timeoutMs });
}

async function openRunningChildTask(
  page: Page,
  labelText: string,
  commandText: string,
  timeoutMs = 540_000,
): Promise<Locator> {
  const row = await openSidebarTaskByLabel(page, labelText, timeoutMs);
  await expect(row.locator(".task-type-icon.processing")).toBeVisible({
    timeout: timeoutMs,
  });
  await expectVisibleToolCall(page, commandText, timeoutMs);
  return row;
}

async function expectPersistedCompletion(dbPath: string, tid: number) {
  await expect
    .poll(
      () => {
        const [row] = queryLiveBackendDb<{ status: string }>(
          dbPath,
          `SELECT status FROM tasks WHERE tid = ${tid};`,
        );
        return row?.status;
      },
      { timeout: 540_000 },
    )
    .toBe("completed");
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

// Codex excluded: the original resume suite skipped Codex as a historical
// lane restriction (1623dc71).
test("idle task is not nudged after resume + restart", { tag: "@no-codex" }, async ({
  page,
  restartableBackend,
}, testInfo) => {
  // Create a task and let it become idle (alive)
  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  const input = page.locator(".input-textarea:visible").first();
  await expect(input).toBeEnabled();
  await input.fill('Please reply with "restart-alive"');
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  // Wait for the response — task becomes "alive" (idle)
  await expect(assistantText(page, "restart-alive")).toBeVisible();

  // Exactly one assistant message before restart
  await expect(page.locator(".message.assistant-message")).toHaveCount(1);

  // Brief pause to let the agent binary finish writing its session log
  // (events.jsonl) before killing the backend.  The binary may write
  // asynchronously after sending the ACP turn-complete notification, so
  // without this the file can be incomplete when the new backend reads it.
  await page.waitForTimeout(1_000);

  // --- First restart ---
  await restartableBackend.restart();
  await page.goto("/");
  await waitForSidebarTask(page, "restart-alive");
  await page
    .locator(".sidebar-item .sidebar-label", { hasText: "restart-alive" })
    .click();

  // Click the Resume button (this is where the bug was: handleResumeMsg
  // set status to "active" even though the session is idle).
  const resumeBtn = page.locator(".btn-banner-resume");
  const isResumeVisible = await resumeBtn
    .isVisible()
    .catch(() => false);
  if (isResumeVisible) {
    await resumeBtn.click();
    await expect(page.locator(".btn-banner-stop")).toBeVisible();
  }

  // History preserved, still one assistant message
  await expect(assistantText(page, "restart-alive")).toBeVisible();
  await expect(page.locator(".message.assistant-message")).toHaveCount(1);

  // --- Second restart ---
  // Before the fix, handleResumeMsg persisted status="active", so
  // resumeInFlightTasks would send a [SYSTEM:] nudge here.
  await restartableBackend.restart();
  await page.goto("/");
  await waitForSidebarTask(page, "restart-alive");
  await page
    .locator(".sidebar-item .sidebar-label", { hasText: "restart-alive" })
    .click();

  // Wait for history to load
  await expect(assistantText(page, "restart-alive")).toBeVisible();

  // Wait to give any [SYSTEM:] nudge time to trigger a response.
  // If nudged, the mock API responds with "Done." — a second assistant message.
  await page.waitForTimeout(5_000);

  // Still exactly one assistant message — the idle task was NOT nudged
  await expect(page.locator(".message.assistant-message")).toHaveCount(1);
});

test("MCP tools work after backend restart", async ({
  page,
  restartableBackend,
}) => {
  // Create a task and let it become idle
  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  const input = page.locator(".input-textarea:visible").first();
  await expect(input).toBeEnabled();
  await input.fill('reply with "mcp-ready"');
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  await expect(assistantText(page, "mcp-ready")).toBeVisible();

  // Restart — task is auto-resumed with the new MCP socket
  await restartableBackend.restart();
  await page.goto("/");
  await waitForSidebarTask(page, "mcp-ready");
  await page
    .locator(".sidebar-item .sidebar-label", { hasText: "mcp-ready" })
    .click();

  // Send a message that triggers an MCP tool call (Task tool).
  // If the MCP socket is broken, this will fail with "Backend connection failed".
  const input2 = page.locator(".input-textarea:visible").first();
  await expect(input2).toBeEnabled();
  await input2.fill('call task research reply with "sub-task-done"');
  const sendBtn2 = page.locator(".btn-send:visible").first();
  await expect(sendBtn2).toBeEnabled();
  await sendBtn2.click();

  // The sub-task should be created and complete. Its result ("sub-task-done")
  // appears in the tool result display, proving the MCP socket works.
  // Scope to the tool result section to avoid matching duplicates elsewhere.
  await expect(
    page
      .locator(".tool-result-section")
      .getByText("sub-task-done", { exact: true }),
  ).toBeVisible();
});

// Codex only: reproduces interrupted Ask delivery in the Codex restart path
// (47035fc3).
test(
  "Answer a restored child question before asking the child a follow-up",
  { tag: "@codex-only" },
  async ({ page, restartableBackend }) => {
    const parentTaskUpdates: {
      status: string;
      isProcessing: boolean;
    }[] = [];
    let refusedQuestionId: string | undefined;
    page.on("websocket", (ws) => {
      ws.on("framereceived", (frame) => {
        try {
          const data = JSON.parse(frame.payload.toString()) as {
            type?: string;
            tid?: number;
            event?: { type?: string; is_error?: boolean; content?: unknown };
            task?: {
              tid?: number;
              status?: string;
              isProcessing?: boolean;
            };
          };
          if (
            data.tid === 1 &&
            data.event?.type === "item/result" &&
            data.event.is_error
          ) {
            const match = JSON.stringify(data.event.content)?.match(
              /Sub-task has a pending question \(qid=(\d+)\)\. Use Answer/,
            );
            if (match) refusedQuestionId = match[1];
          }
          if (
            data.type === "task_updated" &&
            data.task?.tid === 1 &&
            typeof data.task.status === "string" &&
            typeof data.task.isProcessing === "boolean"
          ) {
            parentTaskUpdates.push({
              status: data.task.status,
              isProcessing: data.task.isProcessing,
            });
          }
        } catch {
          // Ignore non-JSON frames and unrelated events.
        }
      });
    });

    await page.goto("/");
    await page.locator('a[title="New task"]').first().click();
    await sendMessage(
      page,
      "call task research call ask restart-interrupted-question",
    );

    await expect(page.locator('.sidebar-item[data-tid="2"]')).toBeVisible();
    await page.locator('.sidebar-item[data-tid="1"]').click();

    // The child is blocked in Ask with a live qid when the backend stops.
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("restart-interrupted-question", { exact: true })
        .last(),
    ).toBeVisible();
    const parentUrl = page.url();
    await restartableBackend.restart();
    await page.goto(parentUrl);
    await expect(page.locator('.sidebar-item[data-tid="1"]')).toBeVisible();
    await expect(page.locator('.sidebar-item[data-tid="2"]')).toBeVisible();
    await page.locator('.sidebar-item[data-tid="1"]').click();

    // The restored question is presented to the parent and must be answered
    // before a follow-up Ask can reach the child.
    await sendMessage(page, "call ask 2 restart-follow-up");
    await expect.poll(() => refusedQuestionId).toMatch(/^\d+$/);
    await sendMessage(page, `call answer ${refusedQuestionId} restart-reply`);
    const child = page.locator('.sidebar-item[data-tid="2"]');
    await expect(
      child.locator(".task-type-icon.completed, .task-type-icon.resumable"),
    ).toBeVisible();
    await page.locator('.sidebar-item[data-tid="1"]').click();

    const updateStart = parentTaskUpdates.length;
    await sendMessage(page, "call ask 2 restart-follow-up");
    await expect
      .poll(
        () =>
          parentTaskUpdates.slice(updateStart).some(
            (update) => update.status === "waiting" && update.isProcessing,
          ),
      )
      .toBe(true);

    const parentMessages = page.locator('[data-tid="1"] .message-list');
    const followUpAnswer = parentMessages
      .getByText("follow-up-answered", { exact: true })
      .last();
    await expect(followUpAnswer).toBeVisible();
  },
);

test("active task receives nudge and continues after restart", async ({
  page,
  restartableBackend,
}, testInfo) => {
  // Create a task and start a long-running command (will be mid-turn when we kill).
  // Commands in this file sleep at most 20s: Claude ≥2.1.3xx refuses a
  // foreground `sleep N` with N ≥ 25 before running it.
  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  const input = page.locator(".input-textarea:visible").first();
  await expect(input).toBeEnabled();
  await input.fill("run command sleep 20");
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  // Wait until the tool call is visible (task is mid-turn / "active")
  await expect(
    page.locator(".tool-call", { hasText: "sleep 20" }),
  ).toBeVisible();

  // Kill and restart the backend while task is "active"
  await restartableBackend.restart();

  // Reload the page
  await page.goto("/");

  // Task should still be in the sidebar
  await expect(page.locator(".sidebar-item")).toHaveCount(1);

  // Click on the task
  await page.locator(".sidebar-item").first().click();

  // The nudge message and the agent's reply should appear
  // After nudge, the agent retries and eventually responds with "Done."
  await expect(assistantText(page, "Done.")).toBeVisible();
});

// Claude-only: exercises the CLI background_tasks_changed event and restart
// nudge for an interrupted background command (520f5d2f).
test("task waiting for a background command is nudged after restart", { tag: "@claude-only" }, async ({
  page,
  restartableBackend,
}) => {
  // The command blocks on a FIFO nobody writes to: the task's turn ends with
  // it still running, so the task waits for it. The restart takes the agent
  // process, and with it the command and the turn its exit would have
  // started — only the nudge can wake the task again.
  const fifo = `/tmp/bgw-${Math.random().toString(36).slice(2, 10)}`;
  try {
    await page.goto("/");
    await page.locator('a[title="New task"]').first().click();
    const input = page.locator(".input-textarea:visible").first();
    await expect(input).toBeEnabled();
    await input.fill(`run detached command mkfifo ${fifo} && read r < ${fifo}`);
    const sendBtn = page.locator(".btn-send:visible").first();
    await expect(sendBtn).toBeEnabled();
    await sendBtn.click();

    // One "Done." ends the turn that started the command, another answers
    // CyDo asking whether the agent is waiting for it.
    await expect(
      page.locator(".sidebar-item .task-type-icon.waiting"),
    ).toBeVisible();
    await expect(assistantText(page, "Done.")).toHaveCount(2);

    await restartableBackend.restart();
    await page.goto("/");
    await expect(page.locator(".sidebar-item")).toHaveCount(1);
    await page.locator(".sidebar-item").first().click();

    // The agent answers the nudge, and with nothing left to wait for the
    // task ends up idle.
    await expect(assistantText(page, "Done.")).toHaveCount(3);
    await expect(
      page.locator(".sidebar-item .task-type-icon.alive"),
    ).toBeVisible();
  } finally {
    rmSync(fifo, { force: true });
  }
});

// Copilot's completeOneShot can leave its title-prompt session on disk
// across a restart. Discovery lists it as a second top-level task.
test("sub-task result delivered to parent after backend restart", { tag: "@no-copilot" }, async ({
  page,
  restartableBackend,
}, testInfo) => {
  // Create a parent task that spawns a sub-task running a slow command,
  // so the sub-task is guaranteed to be in-flight when we kill the backend.
  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  const input = page.locator(".input-textarea:visible").first();
  await expect(input).toBeEnabled();
  await input.fill("call task research run command sleep 10");
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  // Wait for the sub-task's shell tool call to appear — this confirms the sub-task
  // is actively running "sleep 10" and is in-flight at kill time.
  // Use :visible to avoid strict-mode errors from hidden tool-calls in other tasks.
  await expect(
    page.locator(".tool-call:visible", { hasText: "sleep 10" }),
  ).toBeVisible();

  // Kill and restart the backend while the sub-task is still running
  await restartableBackend.restart();

  // Reload the page
  await page.goto("/");

  // Navigate to the parent task. The parent has the lower task ID so it appears
  // last when tasks are sorted by descending tid (WelcomePage) or in the Sidebar.
  const taskItems = page.locator(".sidebar-item:not(.sidebar-new-task)");
  await expect(taskItems).toHaveCount(1);
  await taskItems.last().click();

  // The parent should eventually process the sub-task result and respond with "Done."
  await expect(assistantText(page, "Done.")).toBeVisible();
});

// Codex 0.171 thread/items/list returns only the user message from the
// interrupted turn after restart, dropping the in-flight Task tool call.
// Copilot replay emits the Task start without a turn boundary, merging
// the resumed reply into the pre-restart assistant message (4a6a10bd).
test("waiting parent receives batch results after restart", { tag: "@claude-only" }, async ({
  page,
  restartableBackend,
}, testInfo) => {

  // Create a parent that spawns 2 sub-tasks, both running slow commands.
  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  const input = page.locator(".input-textarea:visible").first();
  await expect(input).toBeEnabled();
  await input.fill("call 2 tasks research run command sleep 20");
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  // Wait for parent + 2 children to appear in the sidebar.
  const allTaskItems = page.locator(".sidebar-item:not(.sidebar-new-task)");
  await expect(allTaskItems).toHaveCount(3);

  // Navigate to each child and verify both are running.
  await openRunningChildTask(page, "Test task 1", "sleep 20");
  await openRunningChildTask(page, "Test task 2", "sleep 20");

  // Restart while both sub-tasks are still running.
  await restartableBackend.restart();
  await page.goto("/");

  // Navigate to the parent task (lowest tid → last in desc-sorted sidebar).
  const taskItems = page.locator(".sidebar-item:not(.sidebar-new-task)");
  await expect(taskItems).toHaveCount(1);
  await taskItems.last().click();

  // Wait for the parent to respond to the batch delivery.
  await expect(assistantText(page, "Done.")).toBeVisible();

  // Allow time for any spurious additional messages.
  await page.waitForTimeout(3_000);

  // With the fix: 2 assistant messages (pre-restart task call + batch "Done.").
  // Without the fix: 4+ messages (task call + nudge "Done." + 2 per-child "Done.").
  await expect(page.locator(".message.assistant-message")).toHaveCount(2);
});

// Copilot's completeOneShot destroys its SDK session only on completion.
// Restarting before then leaves the persisted title-prompt session visible
// to native-session discovery as an importable top-level task.
test("waiting parent retains pre-restart completed child in batch results", { tag: "@no-copilot" }, async ({
  page,
  restartableBackend,
}, testInfo) => {
  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  const input = page.locator(".input-textarea:visible").first();
  await expect(input).toBeEnabled();
  await input.fill("call partial-restart-batch");
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  const allTaskItems = page.locator(".sidebar-item:not(.sidebar-new-task)");
  await expect(allTaskItems).toHaveCount(3);

  await openRunningChildTask(page, "Slow child", "sleep 20");
  const completedFastChild = sidebarTaskByLabel(page, "Fast child");
  const fastTid = Number(await completedFastChild.getAttribute("data-tid"));
  const dbPath = `${restartableBackend.workDir}/data/cydo/cydo.db`;
  await expectPersistedCompletion(dbPath, fastTid);
  const fastChildRow = await openSidebarTaskByLabel(page, "Fast child");
  await expect(
    fastChildRow.locator(
      ".task-type-icon.completed, .task-type-icon.resumable",
    ),
  ).toBeVisible();

  // Restart after one child has completed but before the slow child has.
  await restartableBackend.restart();
  await page.goto("/");

  const taskItems = page.locator(".sidebar-item:not(.sidebar-new-task)");
  await expect(taskItems).toHaveCount(1);
  await taskItems.last().click();

  const batchDivider = page.locator(".result-divider.system-user-message", {
    hasText: "Sub-task results",
  });
  await expect(batchDivider).toBeVisible();
  await batchDivider.click();

  const batchMessage = page.locator(".message.user-message.system-user-expanded", {
    hasText: "Sub-task results",
  });
  await expect(batchMessage.locator(".system-user-pre")).toContainText(
    "first-child-done",
  );
  await expect(batchMessage.locator(".system-user-pre")).toContainText(
    '"tid":2',
  );
  await expect(batchMessage.locator(".system-user-pre")).toContainText(
    '"tid":3',
  );
});

// Exercises restart delivery of Claude-created questions and their native history.
test("restart restores a partial batch and outstanding questions", { tag: "@claude-only" }, async ({
  page,
  restartableBackend,
}) => {
  const task = (tid: number) => page.locator(`.sidebar-item[data-tid="${tid}"]`);
  const messages = page.locator(".message-list:visible");

  await enterSession(page);
  await sendMessage(page, 'reply with "restart-parent-ready"');
  await expect(assistantText(page, "restart-parent-ready")).toBeVisible();

  await enterSession(page);
  await sendMessage(page, 'reply with "restart-answerer-ready"');
  await expect(assistantText(page, "restart-answerer-ready")).toBeVisible();

  await enterSession(page);
  await sendMessage(page, "call ask 1 restart-unanswered-question");
  await task(1).click();
  await expect(task(1)).toHaveClass(/active/);
  const parentUrl = page.url();
  const question = messages.locator(".system-user-message", {
    hasText: "restart-unanswered-question",
  });
  await expect(question).toHaveCount(1);
  await expect(task(1).locator(".task-type-icon.alive")).toBeVisible();

  await sendMessage(page, "call partial-restart-batch-with-ask");
  const waitingChild = sidebarTaskByLabel(page, "Waiting child");
  const fastChild = sidebarTaskByLabel(page, "Fast child");
  await expect(waitingChild.locator(".task-type-icon.waiting")).toBeVisible();
  await expect(
    fastChild.locator(".task-type-icon.completed, .task-type-icon.resumable"),
  ).toBeVisible();
  await expect(task(1).locator(".task-type-icon.waiting")).toBeVisible();
  const waitingTid = Number(await waitingChild.getAttribute("data-tid"));
  const fastTid = Number(await fastChild.getAttribute("data-tid"));

  await waitingChild.click();
  await expect(waitingChild).toHaveClass(/active/);
  const waitingChildUrl = page.url();
  await task(2).click();
  await expect(
    messages.locator(".system-user-message", {
      hasText: "restart-answer-pending",
    }),
  ).toBeVisible();

  // Pin the crash window between Answer write-through and delivery settlement.
  // The D unittest covers write-through, and Claude created both questions.
  const dbPath = `${restartableBackend.workDir}/data/cydo/cydo.db`;
  await expectPersistedCompletion(dbPath, fastTid);
  await restartableBackend.stop();
  let answeredQid: string;
  try {
    answeredQid = execSync(
      `sqlite3 "${dbPath}" "UPDATE questions SET answer = 'restart-recorded-answer'
     WHERE asker_tid = ${waitingTid} AND text = 'restart-answer-pending'
       AND answer IS NULL AND cancelled = 0 RETURNING qid;"`,
      { encoding: "utf8" },
    ).trim();
    expect(answeredQid).toMatch(/^\d+$/);
  } finally {
    await restartableBackend.start();
  }

  await page.goto(parentUrl);
  // The original presentation remains in history, with one new system message.
  await expect(question).toHaveCount(2);
  const batch = messages.locator(".result-divider.system-user-message", {
    hasText: "Sub-task results",
  });
  await expect(batch).toHaveCount(1);
  await batch.click();
  const batchBody = messages
    .locator(".system-user-expanded", { hasText: "Sub-task results" })
    .locator(".system-user-pre");
  await expect(batchBody).toContainText("first-child-done");
  await expect
    .poll(async () =>
      Array.from(
        ((await batchBody.textContent()) ?? "").matchAll(/"tid"\s*:\s*(\d+)/g),
        (match) => Number(match[1]),
      ),
    )
    .toEqual([waitingTid, fastTid]);
  await expect(
    messages.locator(".system-user-message", { hasText: "Restart nudge" }),
  ).toHaveCount(0);

  // Completed batch children are hidden by default after restart.
  await page.goto(waitingChildUrl);
  const answer = messages.locator(".result-divider.system-user-message", {
    hasText: `Answer to your question ${answeredQid}`,
  });
  await expect(answer).toHaveCount(1);
  await answer.click();
  await expect(
    messages.locator(".system-user-expanded .system-user-pre"),
  ).toContainText("restart-recorded-answer");
});

test("waiting parent with completed children gets results after restart", async ({
  page,
  restartableBackend,
}) => {
  // The parent is "waiting" and all children are "completed", with a batch
  // still awaiting delivery.
  //
  // Strategy: create a simple task (which gets an agent_session_id), then
  // manipulate the DB to simulate the race condition: set parent to "waiting",
  // create a fake completed child, and insert a task_deps row.

  // Create a task and let it complete a turn so it has an agent_session_id.
  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  const input = page.locator(".input-textarea:visible").first();
  await expect(input).toBeEnabled();
  await input.fill('reply with "parent-ready"');
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  // Wait for the response — task is now "alive" with a valid session.
  await expect(assistantText(page, "parent-ready")).toBeVisible();

  // Stop the backend before manipulating the DB to avoid "database is locked".
  await restartableBackend.stop();

  // Manipulate the DB to simulate the race condition:
  // 1. Set parent (tid=1) status to "waiting"
  // 2. Create a fake completed child task (tid=2)
  // 3. Insert task_deps row linking parent to child
  const dbPath = `${restartableBackend.workDir}/data/cydo/cydo.db`;
  execSync(
    `sqlite3 "${dbPath}" "` +
      `UPDATE tasks SET status='waiting' WHERE tid=1; ` +
      `INSERT INTO tasks (workspace, project_path, agent_type, status, description, task_type, parent_tid, relation_type) ` +
      `VALUES ('local', '/tmp/cydo-test-workspace', 'claude', 'completed', 'fake child', 'research', 1, 'subtask'); ` +
      `INSERT OR IGNORE INTO task_deps (parent_tid, child_tid, batch_id, ordinal) VALUES (1, 2, 2, 0);"`,
  );

  // Start fresh so mailbox delivery can send the reconstructed batch.
  await restartableBackend.start();

  // Reload and navigate to the parent task.
  await page.goto("/");
  await waitForSidebarTask(page, "parent-ready");
  await page
    .locator(".sidebar-item .sidebar-label", { hasText: "parent-ready" })
    .click();

  // The parent processes the recovered system messages and responds.
  await expect(assistantText(page, "Done.")).toBeVisible();
});

// Codex only: asserts the deferred history watermark for Codex session/init
// (435fff5c).
test(
  "deferred history: no duplicate session/init on Codex resume after restart",
  { tag: "@codex-only" },
  async ({ page, restartableBackend }) => {
    // Create a Codex task and get one response so the JSONL has session_meta +
    // a completed turn.
    await page.goto("/");
    await page.locator('a[title="New task"]').first().click();
    const input = page.locator(".input-textarea:visible").first();
    await expect(input).toBeEnabled();
    await input.fill('reply with "deferred-history-check"');
    const sendBtn = page.locator(".btn-send:visible").first();
    await expect(sendBtn).toBeEnabled();
    await sendBtn.click();

    await expect(assistantText(page, "deferred-history-check")).toBeVisible();

    const modelBeforeRestart = await page.locator(".task-bar:visible .banner-model").textContent();
    expect(modelBeforeRestart).toBeTruthy();

    // Brief pause for JSONL to finish writing before killing.
    await page.waitForTimeout(2_000);

    await restartableBackend.restart();

    // Track session/init events delivered inside a history replay.
    // task_history_start resets the counter; only events between
    // task_history_start and task_history_end are counted.
    let inReplay = false;
    let sessionInitInReplay = 0;
    const sessionMetadataInReplay: Record<string, unknown>[] = [];
    let replayDone = false;
    page.on("websocket", (ws) => {
      ws.on("framereceived", (frame) => {
        try {
          const data = JSON.parse(frame.payload.toString()) as Record<
            string,
            unknown
          >;
          if (data.type === "task_history_start") {
            inReplay = true;
            sessionInitInReplay = 0;
            sessionMetadataInReplay.length = 0;
            replayDone = false;
          } else if (data.type === "task_history_end") {
            inReplay = false;
            replayDone = true;
          } else if (
            inReplay &&
            typeof data.tid === "number" &&
            data.event !== undefined
          ) {
            const ev = data.event as Record<string, unknown>;
            if (ev.type === "session/init") {
              sessionInitInReplay++;
            } else if (ev.type === "session/metadata") {
              sessionMetadataInReplay.push(ev);
            }
          }
        } catch {
          // ignore parse errors
        }
      });
    });

    await page.goto("/");
    await waitForSidebarTask(page, "deferred-history-check");
    await page
      .locator(".sidebar-item .sidebar-label", {
        hasText: "deferred-history-check",
      })
      .click();

    // Wait for history to load (prior turn's assistant response visible).
    await expect(
      assistantText(page, "deferred-history-check"),
    ).toBeVisible();

    // Wait for the history replay to complete.
    await expect(async () => {
      expect(replayDone).toBe(true);
    }).toPass();

    // Driver history supplies the single session/init in replay.
    // The history pipeline drops the resumed session's duplicate.
    expect(sessionInitInReplay).toBe(1);
    expect(sessionMetadataInReplay).toContainEqual(
      expect.objectContaining({ model: modelBeforeRestart }),
    );
    await expect(page.locator(".task-bar:visible .banner-model")).toHaveText(modelBeforeRestart!);
  },
);

// Claude-only mock fixture: Anthropic alone finds the original prompt canary
// on the resume turn and spawns the follow-up child (0f80c1c6).
test("resumed waiting parent can create a sub-task after batch delivery", { tag: "@claude-only" }, async ({
  page,
  restartableBackend,
}, testInfo) => {
  // A parent spawns 2 slow sub-tasks (in-flight at kill time) and carries a
  // canary the mock keys off: when the resumed parent processes the batch
  // results, the mock drives it to create another sub-task. With the fix the
  // parent is `active` while processing the injected batch message, so the
  // spawn succeeds; without it the parent is left `alive` and the guarded
  // pending|active -> waiting transition fails with "origin mismatch", so the
  // follow-up sub-task is never created.
  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  const input = page.locator(".input-textarea:visible").first();
  await expect(input).toBeEnabled();
  await input.fill(
    "RESPAWN-AFTER-RESUME call 2 tasks research run command sleep 20",
  );
  const sendBtn = page.locator(".btn-send:visible").first();
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();

  // Parent + 2 children in the sidebar, both running the slow command.
  const allTaskItems = page.locator(".sidebar-item:not(.sidebar-new-task)");
  await expect(allTaskItems).toHaveCount(3);
  await openRunningChildTask(page, "Test task 1", "sleep 20");
  await openRunningChildTask(page, "Test task 2", "sleep 20");

  // Restart while both sub-tasks are in-flight → the waiting parent receives
  // batch results on resume and (with the fix) spawns the follow-up sub-task.
  await restartableBackend.restart();
  await page.goto("/");

  // Navigate to the parent (lowest tid → last in desc-sorted sidebar).
  const parent = page
    .locator(".sidebar-item:not(.sidebar-new-task)")
    .last();
  await expect(parent).toBeVisible();
  await parent.click();

  // The follow-up sub-task's result reaching the parent proves the resumed
  // parent successfully created a new sub-task after batch delivery.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("respawn-child-done", { exact: true }),
  ).toBeVisible();
});

const rejectedSteerTest = test.extend({ relaySteer: true });

// Codex-only: the relay rejects Codex's native turn/steer request.
rejectedSteerTest(
  "restores the composer and waits for a manual resend after reload",
  { tag: "@codex-only" },
  async ({ page }) => {
    const carrier = "hold turn for rejected steer";
    const followUp = "rejected steer follow-up";
    const capture = process.env.MOCK_OPENAI_CAPTURE;
    if (!capture) throw new Error("MOCK_OPENAI_CAPTURE is unset");
    const captured = () =>
      existsSync(capture)
        ? readFileSync(capture, "utf8")
            .split("\n")
            .filter(Boolean)
            .map((line) => JSON.parse(line) as { userText: string | null })
        : [];
    const deliveries = () =>
      captured().filter(({ userText }) => userText === followUp).length;
    const outbound: string[] = [];
    page.on("websocket", (ws) => {
      ws.on("framesent", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (
          frame.type === "message" &&
          JSON.stringify(frame.content).includes(followUp)
        ) {
          outbound.push(frame.correlation_id);
        }
      });
    });

    await page.goto("/");
    await page.locator('a[title="New task"]').first().click();
    const earlierReply = "FORK_BEFORE_DELAYED_STEER";
    await sendMessage(page, `Reply exactly with "${earlierReply}"`);
    const earlier = page.locator(".message-list:visible .message-wrapper", {
      has: page.locator(".assistant-message", { hasText: earlierReply }),
    }).last();
    const fork = earlier.locator(".fork-btn");
    await expect(earlier).toBeVisible();
    await earlier.hover();
    await expect(fork).toBeVisible();

    await sendMessage(page, carrier);
    await expect
      .poll(
        () => captured().some(({ userText }) => userText === carrier),
        { timeout: 15_000 },
      )
      .toBe(true);
    await expect(fork).toHaveCount(0);
    await sendMessage(page, followUp);

    const composer = page.locator(".input-textarea:visible").first();
    const transcript = page.locator(".message-list:visible").first();
    const submitted = transcript.getByText(followUp, { exact: true });
    const reply = transcript.getByText("manual steer retry reached model", {
      exact: true,
    });
    await expect(
      transcript.getByText("no active turn to steer", { exact: true }),
    ).toBeVisible({ timeout: 15_000 });
    await expect(composer).toHaveValue(followUp);
    await expect(submitted).toHaveCount(0);
    expect(outbound).toHaveLength(1);

    await expect(
      transcript.getByText("original steer turn completed", { exact: true }),
    ).toBeVisible();
    await expect(fork).toHaveCount(1, { timeout: 5_000 });

    await page.reload();
    await expect(
      transcript.getByText("original steer turn completed", { exact: true }),
    ).toBeVisible();
    await expect(composer).toHaveValue(followUp);
    await expect(submitted).toHaveCount(0);
    expect(deliveries()).toBe(0);
    expect(outbound).toHaveLength(1);

    await composer.press("Enter");
    await expect(reply).toBeVisible();
    await expect(submitted).toHaveCount(1);
    expect(deliveries()).toBe(1);
    expect(outbound).toHaveLength(2);
    expect(outbound[1]).not.toBe(outbound[0]);

    await page.reload();
    await expect(reply).toBeVisible();
    await expect(composer).toHaveValue("");
    expect(deliveries()).toBe(1);
    expect(outbound).toHaveLength(2);
  },
);
