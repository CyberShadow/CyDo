import { randomUUID } from "node:crypto";
import { readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { TaskMessage } from "../../web/src/protocol";
import { readBackendLog } from "../lib/backend";
import {
  activeStatusBand,
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
  killTask,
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

test("End during a running turn lets it finish", async ({
  page,
  agentType,
  backend,
}) => {
  const releasePath = join(backend.wsDir, `end-hold-${randomUUID()}`);
  const timeout = responseTimeout(agentType);
  const end = page.locator(".btn-banner-end");
  const archive = page.locator(".btn-banner-archive");
  const exitReload = new Promise<void>((resolve) => {
    let exitedTid: number | undefined;
    page.on("websocket", (ws) => {
      ws.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.event?.type === "process/exit") exitedTid = frame.tid;
        if (frame.type === "task_reload" && frame.tid === exitedTid) resolve();
      });
    });
  });
  await enterSession(page);
  try {
    await sendMessage(
      page,
      `run command until test -f '${releasePath}'; do sleep 0.1; done && echo end-hold-done`,
    );
    await expect(page.locator(".tool-call").first()).toBeVisible({ timeout });

    await end.click();
    await expect(end).toHaveAttribute("aria-pressed", "true");
    await expect(end).toHaveAttribute("aria-label", "End now");
    await expect(activeStatusBand(page)).toHaveAttribute("data-status", "end-requested");
    await expect(archive).not.toBeVisible();
    await expect(page.locator(".sidebar-item.active .task-type-icon.ending")).toBeVisible();

    const archiveObservation = await page.evaluateHandle(() => {
      const observation: { firstVisible: { toolOutput: boolean; reply: boolean } | null } =
        { firstVisible: null };
      let toolOutput = false;
      let reply = false;
      const observer = new MutationObserver(() => {
        toolOutput ||= Array.from(document.querySelectorAll(".tool-result"))
          .some((node) => node.textContent?.includes("end-hold-done"));
        reply ||= Array.from(document.querySelectorAll('[data-testid="assistant-text"]'))
          .some((node) => node.textContent?.trim() === "Done.");

        const archive = document.querySelector<HTMLElement>(".btn-banner-archive");
        const rect = archive?.getBoundingClientRect();
        if (!archive || !rect?.width || !rect.height ||
            getComputedStyle(archive).visibility === "hidden") return;

        observation.firstVisible = { toolOutput, reply };
        observer.disconnect();
      });
      observer.observe(document.body, {
        subtree: true,
        childList: true,
        attributes: true,
        characterData: true,
      });
      return observation;
    });

    // Pause the animation frame and timer fallback so the reply, exit and reload reduce in one batch.
    const clockStart = new Date();
    await page.clock.install({ time: clockStart });
    await page.clock.pauseAt(new Date(clockStart.getTime() + 1_000));
    writeFileSync(releasePath, "");
    await exitReload;
    await page.clock.resume();
    await page.waitForFunction(
      (observation) => observation.firstVisible !== null,
      archiveObservation,
      { timeout },
    );
    expect(await archiveObservation.evaluate((observation) => observation.firstVisible))
      .toEqual({ toolOutput: true, reply: true });
    await expect(archive).toBeVisible();
    await expect(page.locator(".tool-result", { hasText: "end-hold-done" })).toBeVisible({ timeout });
    await expect(assistantText(page, /^Done\.$/)).toBeVisible({ timeout });
    await expect(activeStatusBand(page)).toHaveAttribute("data-status", "idle");
    await expect(end).not.toBeVisible();
    await expect(page.locator(".sidebar-item.active .task-type-icon.failed")).not.toBeVisible();
  } finally {
    rmSync(releasePath, { force: true });
  }
});

test("End stays held while an idle task waits for a subtask result", async ({
  page,
  agentType,
  backend,
}) => {
  const releasePath = join(backend.wsDir, `held-question-${randomUUID()}`);
  const timeout = responseTimeout(agentType);
  const parent = page.locator('.sidebar-item[data-tid="2"]');
  const end = page.locator(".btn-banner-end:visible");
  const archive = page.locator(".btn-banner-archive:visible");
  const parentExitReload = new Promise<void>((resolve) => {
    let exited = false;
    page.on("websocket", (ws) => {
      ws.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.tid !== 2) return;
        if (frame.event?.type === "process/exit") exited = true;
        if (exited && frame.type === "task_reload") resolve();
      });
    });
  });

  await enterSession(page);
  try {
    await sendMessage(page, `call task research call held-question-test ${releasePath}`);

    // The asking child releases the Task call. Its cycle resolves while
    // the other child is still blocked on the release file.
    await expect(
      page
        .locator('.sidebar-item[data-tid="4"]')
        .locator(".task-type-icon.completed, .task-type-icon.resumable"),
    ).toBeVisible({ timeout });
    await parent.click();
    await expect(parent.locator(".task-type-icon.waiting")).toBeVisible({
      timeout,
    });

    await end.click();
    await expect(end).toHaveAttribute("aria-pressed", "true");
    await expect(end).toHaveAttribute("aria-label", "End now");
    await expect(archive).not.toBeVisible();

    writeFileSync(releasePath, "");
    await parentExitReload;
  } finally {
    rmSync(releasePath, { force: true });
  }
});

// Copilot excluded: Copilot did not support the background-command fixture
// when introduced (26ce19f2).
// Pi does not support background commands.
test("background command output re-enters processing state", { tag: ["@no-copilot", "@no-pi"] }, async ({
  page,
  agentType,
  backend,
}) => {

  // Track task_updated isProcessing transitions via WebSocket frames.
  // The re-entry window may be brief (< 200ms for Claude) so we can't rely on
  // DOM visibility — instead we observe the backend broadcast directly.
  const processingTransitions: boolean[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if ((data.type === "task_updated" || data.type === "task_catalog_updated") && data.task) {
          const processing = data.task.isProcessing ?? false;
          const last = processingTransitions.at(-1);
          if (last !== processing) {
            processingTransitions.push(processing);
          }
        }
      } catch {
        /* ignore non-JSON frames */
      }
    });
  });

  await enterSession(page);

  const timeout = responseTimeout(agentType);
  if (agentType === "opencode") {
    // CyDo submits a reminder while the shell is running. Observe that turn
    // ending with the command held, then measure the native completion wake.
    const release = join(backend.wsDir, "session-ending-background.release");
    try {
      await sendMessage(
        page,
        `run command with timeout 1000 while [ ! -f '${release}' ]; do sleep 0.05; done; printf 'bg-done\\n'`,
      );
      await expect(assistantText(page, "Done.")).toHaveCount(2, { timeout });
      await expect.poll(() => processingTransitions.slice(-3)).toEqual([false, true, false]);
      const beforeRelease = processingTransitions.length;
      writeFileSync(release, "");
      await expect(assistantText(page, "Background command finished: bg-done")).toBeVisible({ timeout });
      await expect.poll(() => processingTransitions.slice(beforeRelease)).toEqual([true, false]);
    } finally {
      writeFileSync(release, "");
    }
    return;
  }

  // Use a background command with quick yield - the turn completes fast,
  // then the command continues running in the background.
  const cmd =
    agentType === "codex"
      ? "run background command sleep 3"
      : "run command with timeout 1000 sleep 5";
  await sendMessage(page, cmd);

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
    await page.getByRole("button", { name: "End now", exact: true }).click();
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
  await page.getByRole("button", { name: "End now", exact: true }).click();
  const band = activeStatusBand(page);
  const kill = page.getByRole("button", { name: "Kill", exact: true });
  const archive = page.getByRole("button", { name: "Archive", exact: true });
  await expect(band).toHaveAttribute("data-status", "ending");
  await expect(kill).toBeVisible();
  await expect(kill).toBeEnabled();

  // Leave End in effect long enough to catch an automatic force-kill.
  // Kept window: asserts the absence of a CyDo force-kill timer (9c2fb31ad), which has no observable event; load only causes a false pass.
  await page.waitForTimeout(3_000);
  await expect(band).toHaveAttribute("data-status", "ending");
  await expect(archive).not.toBeVisible();

  await killTask(page);
  await expect(archive).toBeVisible();
  await expect.poll(() => exitCodes).toEqual([-9]);
  await expect(
    page.locator(".sidebar-item.active .task-type-icon.failed"),
  ).toBeVisible();

  await page.reload();
  await expect(
    page.locator(".message.user-message", { hasText: command }),
  ).toBeVisible();
});

test.describe("Antigravity shutdown", () => {
  const closeLog = "/tmp/cydo-agy-close.log";
  test.use({
    backendLog: closeLog,
    cydoConfig: `default_agent: agy
log_level: trace
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`,
  });

  async function findWorker(tid: number) {
    const launchLine = new RegExp(`agent process spawned: agy-${tid} pid (\\d+)$`, "gm");
    await expect
      .poll(() => [...readBackendLog(closeLog).matchAll(launchLine)].length)
      .toBe(1);
    const launches = [...readBackendLog(closeLog).matchAll(launchLine)];
    // Follow this task's launch through the sandbox supervisor.
    const pids = [Number(launches[0]![1])];
    const workers: number[] = [];
    for (const pid of pids) {
      try {
        const args = readFileSync(`/proc/${pid}/cmdline`, "utf8").split("\0");
        if (
          args[0].endsWith("/agy") &&
          args[1] === "acp" &&
          args.includes("--stdio")
        )
          workers.push(pid);

        const children = readFileSync(
          `/proc/${pid}/task/${pid}/children`,
          "utf8",
        ).trim();
        if (children) pids.push(...children.split(/\s+/).map(Number));
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
      }
    }
    expect(workers).toHaveLength(1);
    return workers[0]!;
  }

  // Antigravity uses a native ACP close request when ending an idle session.
  test(
    "Kill remains available while agy awaits session close",
    { tag: "@agy-only" },
    async ({ page, agentType }) => {
      const exits: { tid: number; code: number }[] = [];
      page.on("websocket", (ws) => {
        ws.on("framereceived", ({ payload }) => {
          const { tid, event }: TaskMessage = JSON.parse(payload.toString());
          if (event?.type === "process/exit")
            exits.push({ tid, code: event.code });
        });
      });

      await enterSession(page);
      const prompt = "Agy shutdown first reply";
      await sendMessage(page, prompt);
      await expect(assistantText(page, prompt)).toBeVisible({
        timeout: responseTimeout(agentType),
      });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0);

      const tid = Number(new URL(page.url()).pathname.split("/").at(-1));
      expect(tid).toBeGreaterThan(0);
      const pid = await findWorker(tid);
      const beforeEnd = readFileSync(closeLog, "utf8").length;
      const end = page.getByRole("button", { name: "End", exact: true });
      const kill = page.getByRole("button", { name: "Kill", exact: true });
      const archive = page.getByRole("button", {
        name: "Archive",
        exact: true,
      });

      const outbound = `[agy-${tid}] > `;
      let exited = false;
      process.kill(pid, "SIGSTOP");
      try {
        await expect
          .poll(() => readFileSync(`/proc/${pid}/status`, "utf8"))
          .toMatch(/^State:\s+T\b/m);
        await end.click();
        await expect
          .poll(() =>
            readFileSync(closeLog, "utf8")
              .slice(beforeEnd)
              .split("\n")
              .slice(0, -1)
              .filter((line) => line.includes(outbound))
              .some((line) => {
                const rpc: { method?: string } = JSON.parse(
                  line.slice(line.indexOf(outbound) + outbound.length),
                );
                return rpc.method === "session/close";
              }),
          )
          .toBe(true);

        await expect(kill).toBeEnabled();
        await expect(archive).toHaveCount(0);
        await killTask(page);
        await expect
          .poll(() => exits.filter((exit) => exit.tid === tid))
          .toEqual([{ tid, code: -9 }]);
        exited = true;
        await expect(archive).toBeVisible();
      } finally {
        if (!exited) {
          try {
            process.kill(pid, "SIGCONT");
          } catch (error) {
            if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error;
          }
        }
      }
    },
  );
});
