import { existsSync, readFileSync, rmSync, writeFileSync } from "fs";
import { blockedCommand } from "../lib/blocked-command";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  killSession,
  assistantText,
} from "./fixtures";

// Regression test for background commands shown as still running after completion.
//
// When Codex's exec_command tool uses yield_time_ms, the command continues
// running in the background after the yield. The LLM gets partial output,
// responds, and the turn completes. Later, when the command actually finishes,
// item/completed arrives — but CyDo's backend drops it because
// handleTurnCompleted() already cleared activeItemId_.
//
// Result: the tool call spinner persists forever even though the command finished.

// Codex only: exercises live background exec sessions and their output
// through the Codex app-server (84517783).
test("background command spinner disappears after command completes", { tag: "@codex-only" }, async ({
  page,
  agentType,
  backend,
}) => {
  const gate = blockedCommand(backend.wsDir, "background-spinner");
  const spinner = page.locator(".tool-icon-spinner");

  await enterSession(page);
  try {
    // Codex yields after 500ms while the command is held, the mock LLM responds
    // with "Done.", and the turn completes.
    await sendMessage(page, `run background command ${gate.command}`);

    const timeout = responseTimeout(agentType);

    // Wait for the tool call to appear (commandExecution rendered as tool block).
    await expect(page.locator(".tool-call")).toBeVisible({ timeout });

    // Wait for the turn to end — the LLM's "Done." text response appears after
    // processing the yielded tool output.
    await expect(assistantText(page, "Done.")).toBeVisible({ timeout });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    await expect(spinner).toHaveCount(1);
  } finally {
    gate.release();
  }

  // The spinner must clear once the late item/completed arrives.
  await expect(spinner).not.toBeVisible();
});

// Regression test: multiple concurrent background commands.
//
// When two exec_command calls with yield_time_ms run sequentially in the same
// turn, both commands continue in the background after their yields.
// handleItemStarted sets activeItemId_ to each item's id as it starts, so
// after both items have started, activeItemId_ holds only the LAST item's id.
//
// When the commands finish later:
// - The first command's item/completed is either dropped (activeItemId_ was
//   cleared) or misattributed (activeItemId_ points to the second command).
// - At best, only the second command's spinner disappears.
//
// The proper fix should use params.item.id from item/completed instead of
// relying on the single activeItemId_ field.

// Codex only: exercises live background exec sessions and their output
// through the Codex app-server (84517783).
test("multiple background command spinners all disappear after completion", { tag: "@codex-only" }, async ({
  page,
  agentType,
}) => {
  const releasePath = "/tmp/cydo-test-workspace/background-commands.release";
  rmSync(releasePath, { force: true });
  try {
    await enterSession(page);
    await sendMessage(page, "run two background commands");

    const timeout = responseTimeout(agentType);
    await expect(page.locator(".tool-call")).toHaveCount(2, { timeout });
    await expect(assistantText(page, "Done.")).toBeVisible({ timeout });

    const spinners = page.locator(".tool-icon-spinner");
    await expect(spinners).toHaveCount(2);

    // Both commands yield while waiting for this file.
    writeFileSync(releasePath, "");
    await expect(spinners).toHaveCount(0);
  } finally {
    rmSync(releasePath, { force: true });
  }
});

// Regression test: late output_delta content after turn/stop is rendered.
//
// When a command continues producing output after the agent's turn ends
// (turn/stop seals the message), the output_delta events must be applied
// to the sealed content block and rendered in the UI.

// Codex only: exercises live background exec sessions and their output
// through the Codex app-server (e1725c52).
test("late command output appears after turn completes", { tag: "@codex-only" }, async ({
  page,
  agentType,
  backend,
}) => {
  const gate = blockedCommand(backend.wsDir, "late-output");
  const lateOutput = page.locator(".tool-result", {
    hasText: "late-output-marker",
  });

  await enterSession(page);
  try {
    // yield_time_ms=1 causes near-immediate yield. The command echoes a marker
    // string once released. The turn completes before the echo runs, so the
    // output arrives as a late output_delta on a sealed message.
    await sendMessage(
      page,
      `run quick-yield command ${gate.command} && echo late-output-marker`,
    );

    const timeout = responseTimeout(agentType);

    // Wait for the tool call to appear and the turn to complete.
    await expect(page.locator(".tool-call")).toBeVisible({ timeout });
    await expect(assistantText(page, "Done.")).toBeVisible({ timeout });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    await expect(lateOutput).toHaveCount(0);
  } finally {
    gate.release();
  }

  // The late output should appear in the tool call's output area.
  // This verifies that output_delta events are applied to the sealed content
  // block and rendered by the UI.
  await expect(lateOutput).toBeVisible();
});

// Codex only: exercises live background exec sessions and their output
// through the Codex app-server (73329447).
test("kill stops codex background command before delayed side effect", { tag: "@codex-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);

  const suffix = `${Date.now()}-${Math.random().toString(16).slice(2)}`;
  const marker = `/tmp/cydo-codex-kill-marker-${suffix}.txt`;
  const release = `/tmp/cydo-codex-kill-release-${suffix}.txt`;
  const pidfile = `/tmp/cydo-codex-kill-pid-${suffix}.txt`;
  rmSync(marker, { force: true });
  rmSync(release, { force: true });
  rmSync(pidfile, { force: true });

  try {
    // Single-quote the inner sh script so $$ is expanded by the inner writer
    // shell (not Codex's outer wrapper shell), and exec touch so the same PID
    // performs the side effect.
    await sendMessage(
      page,
      `run background command sh -c 'echo $$ > ${pidfile}; while [ ! -e ${release} ]; do sleep 0.1; done; exec touch ${marker}'`,
    );

    await expect(page.locator(".tool-call")).toBeVisible({
      timeout: responseTimeout(agentType),
    });

    // Wait for the inner writer shell to publish its own PID and confirm it is
    // indeed the inner shell (its cmdline contains the release path).
    let writerPid = 0;
    await expect
      .poll(() => {
        if (!existsSync(pidfile)) return 0;
        const text = readFileSync(pidfile, "utf8");
        if (!/^\d+\n$/.test(text)) return 0;
        writerPid = Number(text.trim());
        return writerPid;
      })
      .toBeGreaterThan(0);
    expect(
      readFileSync(`/proc/${writerPid}/cmdline`, "utf8"),
      "pidfile must identify the inner writer shell",
    ).toContain(release);

    await killSession(page, agentType);
    // Release the hold so any surviving writer runs `exec touch` and exits
    // promptly instead of hanging until hangTimeout.
    writeFileSync(release, "");
    await expect.poll(() => isProcessAlive(writerPid)).toBe(false);
    expect(existsSync(marker)).toBe(false);
  } finally {
    rmSync(pidfile, { force: true });
    rmSync(release, { force: true });
    rmSync(marker, { force: true });
  }
});

function procState(pid: number): string | null {
  let stat: string;
  try {
    stat = readFileSync(`/proc/${pid}/stat`, "utf8");
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code;
    if (code === "ENOENT" || code === "ESRCH") return null;
    throw error;
  }
  const rparen = stat.lastIndexOf(")");
  if (rparen === -1 || rparen + 2 >= stat.length) {
    throw new Error(`Malformed /proc/${pid}/stat: ${JSON.stringify(stat)}`);
  }
  return stat[rparen + 2]!;
}

function isProcessAlive(pid: number): boolean {
  const state = procState(pid);
  return state !== null && state !== "Z" && state !== "X";
}
