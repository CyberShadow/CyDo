import { randomUUID } from "node:crypto";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { Page } from "@playwright/test";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
} from "./fixtures";

const isCompactingStatusFrame = (msg: any): boolean =>
  msg?.event?.type === "session/status" &&
  typeof msg?.event?.status === "string" &&
  /compact/i.test(msg.event.status);

const findTaskHistoryEndIndex = (frames: any[]): number =>
  frames.findIndex((msg) => msg?.type === "task_history_end");

function collectFrames(page: Page): any[] {
  const frames: any[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        frames.push(JSON.parse(event.payload.toString()));
      } catch {
        // ignore non-JSON frames
      }
    });
  });
  return frames;
}

async function waitForAcknowledgedReminder(frames: any[], timeout: number) {
  await expect
    .poll(
      () => frames.some((frame) =>
        frame.unconfirmedUserEvent?.text.startsWith(
          "[SYSTEM: Post-compaction task mode reminder]",
        ) && frame.agent_acked === true
      ),
      { timeout },
    )
    .toBe(true);
}

// Codex only: drives Codex native compaction and its status or continuation
// events (29b12364).
test("codex context compaction shows compacting status", { tag: "@codex-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);
  const timeout = responseTimeout(agentType);

  // Turn 1: "trigger compaction" → mock returns text with total_tokens=500000,
  // which exceeds CYDO_CODEX_COMPACT_LIMIT=20000
  await sendMessage(page, "trigger compaction");
  await expect(assistantText(page, "Ready for compaction.")).toBeVisible({
    timeout,
  });

  // Turn 2: any follow-up triggers pre-turn compaction before processing
  await sendMessage(page, 'reply with "After compaction."');

  // Wait for the final response — confirms the turn completed after compaction
  await expect(assistantText(page, "After compaction.")).toBeVisible({
    timeout,
  });

  // session/status must not pollute the transcript.
  await expect(page.locator(".system-status-message")).toHaveCount(0);

  // Verify compaction boundary message appeared (from thread/compacted)
  await expect(page.locator(".compact-boundary-message")).toBeVisible({
    timeout,
  });
});

// Codex only: drives Codex native compaction and its status or continuation
// events (85c3b134).
test("codex reconnect during active turn does not replay stale compacting status", { tag: "@codex-only" }, async ({
  page,
  agentType,
  backend,
}) => {
  const frames = collectFrames(page);

  await enterSession(page);
  const timeout = responseTimeout(agentType);

  // Turn 1 inflates total_tokens so turn 2 triggers pre-turn compaction.
  await sendMessage(page, "trigger compaction");
  await expect(assistantText(page, "Ready for compaction.")).toBeVisible({
    timeout,
  });

  const releasePath = join(backend.wsDir, `compaction-reconnect-hold-${randomUUID()}`);
  try {
    // Keep the turn active until the reloaded page has replayed its history.
    await sendMessage(
      page,
      `run command until test -f '${releasePath}'; do sleep 0.1; done && echo compaction-reconnect-hold-done`,
    );

    await expect
      .poll(() => frames.some(isCompactingStatusFrame), { timeout })
      .toBe(true);

    const beforeReloadIdx = frames.length;
    await page.reload();
    await page.locator('.sidebar-item[data-tid="1"]').click();

    await expect
      .poll(() => findTaskHistoryEndIndex(frames.slice(beforeReloadIdx)), { timeout })
      .toBeGreaterThanOrEqual(0);

    const activeReplayFrames = frames.slice(beforeReloadIdx);
    const historyEndIdx = findTaskHistoryEndIndex(activeReplayFrames);

    // session/status is transient and must not appear in durable history.
    const historyStartIdx = activeReplayFrames.findIndex(
      (frame) => frame?.type === "task_history_start",
    );
    expect(historyStartIdx).toBeGreaterThanOrEqual(0);
    expect(historyEndIdx).toBeGreaterThan(historyStartIdx);
    const storedStatus = activeReplayFrames
      .slice(historyStartIdx + 1, historyEndIdx)
      .some(
        (frame) =>
          typeof frame?.seq === "number" && frame?.event?.type === "session/status",
      );
    expect(storedStatus).toBe(false);

    writeFileSync(releasePath, "");
    await expect(assistantText(page, "Done.")).toBeVisible({ timeout });

    await expect
      .poll(
        () => frames.slice(beforeReloadIdx + historyEndIdx + 1)
          .some((msg) => msg?.event?.type === "turn/result"),
        { timeout },
      )
      .toBe(true);
  } finally {
    rmSync(releasePath, { force: true });
  }

  await expect(page.locator(".system-status-message")).toHaveCount(0);
  await expect(page.locator(".compact-boundary-message")).toBeVisible({
    timeout,
  });

  const beforeCompletedReloadIdx = frames.length;
  await page.reload();
  await page
    .locator('.sidebar-item[data-tid="1"]')
    .click();
  await expect(assistantText(page, "Done.")).toBeVisible({ timeout });

  const completedReplayFrames = frames.slice(beforeCompletedReloadIdx);
  const completedHistoryEndIdx = findTaskHistoryEndIndex(completedReplayFrames);
  expect(completedHistoryEndIdx).toBeGreaterThanOrEqual(0);

  const completedHistoryStartIdx = completedReplayFrames.findIndex(
    (frame) => frame?.type === "task_history_start",
  );
  expect(completedHistoryStartIdx).toBeGreaterThanOrEqual(0);
  expect(completedHistoryEndIdx).toBeGreaterThan(completedHistoryStartIdx + 1);
  expect(completedReplayFrames[completedHistoryEndIdx - 1]).toMatchObject({
    type: "task_state",
    tid: completedReplayFrames[completedHistoryStartIdx].tid,
    session_status: null,
    session_status_ts: null,
    permission_mode: null,
  });
});

// Codex only: drives Codex native compaction and its status or continuation
// events (ef880f22).
test("codex compaction reminder steers active turn before keep_context continuation", { tag: "@codex-only" }, async ({
  page,
  agentType,
  backend,
}) => {
  const frames = collectFrames(page);
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await page.locator(".task-type-row", { hasText: "sysprompt_mode_a" }).click();
  await expect(
    page.locator(".task-type-row.selected .task-type-name"),
  ).toHaveText("sysprompt_mode_a");

  const releaseFile = `compaction-summary-${randomUUID()}.release`;
  const releasePath = join(backend.wsDir, releaseFile);
  try {
    await sendMessage(
      page,
      `trigger compaction; compaction summary hold ${releaseFile}`,
    );
    await expect(assistantText(page, "Ready for compaction.")).toBeVisible({
      timeout,
    });

    await sendMessage(page, "call switchmode check_old_user_absent");
    await waitForAcknowledgedReminder(frames, timeout);
    writeFileSync(releasePath, "");

    await expect(assistantText(page, "context-check-failed")).toBeVisible({
      timeout,
    });
  } finally {
    rmSync(releasePath, { force: true });
  }

  const reminderDivider = page
    .locator(".result-divider.system-user-message", {
      hasText: "Post-compaction task mode reminder",
    })
    .first();
  await expect(reminderDivider).toBeVisible({ timeout });
  await expect(reminderDivider).not.toContainText("[CYDO TASK MODE REMINDER]");
  await reminderDivider.click();
  await expect(
    page.locator(".message.user-message.system-user-expanded", {
      hasText: "[CYDO TASK MODE REMINDER]",
    }).first(),
  ).toBeVisible({ timeout });

  const order = await page.locator(".message").evaluateAll((nodes) => {
    const reminderIdx = nodes.findIndex((n) =>
      n.classList.contains("user-message") &&
      n.textContent?.includes("[CYDO TASK MODE REMINDER]"),
    );
    const resultIdx = nodes.findIndex((n) =>
      n.classList.contains("assistant-message") &&
      n.textContent?.includes("context-check-failed"),
    );
    return { reminderIdx, resultIdx };
  });
  expect(order.reminderIdx).toBeGreaterThanOrEqual(0);
  expect(order.resultIdx).toBeGreaterThanOrEqual(0);
  expect(order.reminderIdx).toBeLessThan(order.resultIdx);
});

// Codex only: drives Codex native compaction and its status or continuation
// events (ef880f22).
test("codex compaction reminder steers autonomous continuation without extra user message", { tag: "@codex-only" }, async ({
  page,
  agentType,
  backend,
}) => {
  const frames = collectFrames(page);
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await page.locator(".task-type-row", { hasText: "sysprompt_mode_a" }).click();
  await expect(
    page.locator(".task-type-row.selected .task-type-name"),
  ).toHaveText("sysprompt_mode_a");

  const releaseFile = `compaction-summary-${randomUUID()}.release`;
  const releasePath = join(backend.wsDir, releaseFile);
  try {
    await sendMessage(
      page,
      `autonomous compaction reminder fixture; compaction summary hold ${releaseFile}`,
    );
    await waitForAcknowledgedReminder(frames, timeout);
    writeFileSync(releasePath, "");

    await expect(
      assistantText(page, "autonomous-reminder-observed"),
    ).toBeVisible({ timeout });
  } finally {
    rmSync(releasePath, { force: true });
  }

  const reminderDivider = page
    .locator(".result-divider.system-user-message", {
      hasText: "Post-compaction task mode reminder",
    })
    .first();
  await expect(reminderDivider).toBeVisible({ timeout });
  await expect(reminderDivider).not.toContainText("[CYDO TASK MODE REMINDER]");
  await reminderDivider.click();
  await expect(
    page.locator(".message.user-message.system-user-expanded", {
      hasText: "[CYDO TASK MODE REMINDER]",
    }).first(),
  ).toBeVisible({ timeout });

  const order = await page.locator(".message").evaluateAll((nodes) => {
    const reminderIdx = nodes.findIndex((n) =>
      n.classList.contains("user-message") &&
      n.textContent?.includes("[CYDO TASK MODE REMINDER]"),
    );
    const resultIdx = nodes.findIndex((n) =>
      n.classList.contains("assistant-message") &&
      n.textContent?.includes("autonomous-reminder-observed"),
    );
    return { reminderIdx, resultIdx };
  });
  expect(order.reminderIdx).toBeGreaterThanOrEqual(0);
  expect(order.resultIdx).toBeGreaterThanOrEqual(0);
  expect(order.reminderIdx).toBeLessThan(order.resultIdx);
});
