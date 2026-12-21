import { readCopilotProxyLog } from "../../web/src/test-support/appendLogs";
import { existsSync } from "node:fs";
import type { ControlMessage, TaskCatalogRow, TaskDetails } from "../../web/src/protocol";
import { blockedCommand } from "../lib/blocked-command";
import { requestPromptReader } from "../lib/outbox-requests";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  steerMessage,
  assistantText,
  responseTimeout,
  type Page,
} from "./fixtures";

function queuedBadge(page: Page, prompt: string) {
  return page
    .locator(".user-message:visible", { hasText: prompt })
    .locator("..")
    .locator(".message-meta .meta-badge.pending", { hasText: /^Queued$/ });
}

// Copilot holds the item in the queue until the active turn ends.
test(
  "reload with an item queued behind a running turn shows the pending row, and the item reaches the agent once after the turn",
  { tag: "@copilot-only" },
  async ({ page, backend, agentType }) => {
    const gate = blockedCommand(backend.wsDir, "outbox-reload");
    const prompt = 'reply with "outbox-after-reload"';
    const delivered = () => {
      const readPrompts = requestPromptReader([prompt]);
      return readCopilotProxyLog().flatMap((line) => {
        const messages = /chat completions requestMessages=(.+)$/.exec(
          line,
        )?.[1];
        return messages ? readPrompts({ messages: JSON.parse(messages) }) : [];
      });
    };

    await enterSession(page);
    await sendMessage(page, gate.prompt);
    await expect.poll(() => existsSync(gate.started)).toBe(true);
    const row = page.locator(".user-message:visible", { hasText: prompt });
    const queued = queuedBadge(page, prompt);
    try {
      await steerMessage(page, prompt);
      await expect(queued).toBeVisible();

      // A fresh tab can only render this item after the server has sealed it.
      const peer = await page.context().newPage();
      await peer.goto(page.url());
      await expect(queuedBadge(peer, prompt)).toBeVisible();
      await peer.close();

      await page.reload();
      await expect(queued).toBeVisible();
      expect(delivered()).toEqual([]);
    } finally {
      gate.release();
    }

    await expect(assistantText(page, "outbox-after-reload")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    await expect(queued).toHaveCount(0);
    await expect(row).toHaveCount(1);
    expect(delivered()).toEqual([prompt]);
  },
);

// Copilot keeps the submitted item queued behind the blocked turn.
test(
  "Send survives an ordinary draft save starting between mouse down and mouse up",
  { tag: "@copilot-only" },
  async ({ page, backend }) => {
    const gate = blockedCommand(backend.wsDir, "outbox-save-during-click");
    const prompt = 'reply with "send-during-draft-save"';
    const sealed: string[] = [];
    let saveCorrelation: string | undefined;
    let savedDraftHeld = false;
    let resumeServerFrames: (() => void) | undefined;

    await page.routeWebSocket((url) => url.pathname === "/_/ws", (browser) => {
      const server = browser.connectToServer();
      const held: (string | Buffer)[] = [];
      resumeServerFrames = () => {
        savedDraftHeld = false;
        for (const payload of held.splice(0)) browser.send(payload);
      };
      browser.onMessage((payload) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "set_draft" && frame.content === prompt)
          saveCorrelation = frame.correlation_id;
        if (frame.type === "seal_draft" && frame.text === prompt)
          sealed.push(frame.text);
        server.send(payload);
      });
      server.onMessage((payload) => {
        const frame = JSON.parse(payload.toString());
        if (
          saveCorrelation !== undefined &&
          frame.type === "draft_updated" &&
          frame.correlation_id === saveCorrelation
        ) {
          saveCorrelation = undefined;
          savedDraftHeld = true;
        }
        if (savedDraftHeld) held.push(payload);
        else browser.send(payload);
      });
    });

    await enterSession(page);
    try {
      await sendMessage(page, gate.prompt);
      await expect.poll(() => existsSync(gate.started)).toBe(true);

      const clockStart = new Date();
      await page.clock.install({ time: clockStart });
      await page.clock.pauseAt(new Date(clockStart.getTime() + 1_000));
      const input = page.locator(".input-textarea:visible");
      const send = page.locator(".btn-send:visible");
      await input.fill(prompt);
      await expect(send).toBeEnabled({ timeout: 5_000 });
      const { x, y, width, height } = (await send.boundingBox())!;
      await page.mouse.move(x + width / 2, y + height / 2);
      await page.mouse.down();

      // Let the real debounce fire while the pointer is down. Hold the
      // backend's genuine acknowledgement until the click has finished.
      await page.clock.runFor(500);
      await expect.poll(() => savedDraftHeld, { timeout: 5_000 }).toBe(true);
      await page.mouse.up();
      expect(sealed).toEqual([]);
      resumeServerFrames!();
      await page.clock.resume();

      await expect.poll(() => sealed, { timeout: 5_000 }).toEqual([prompt]);
      await expect(queuedBadge(page, prompt)).toBeVisible({ timeout: 5_000 });
    } finally {
      gate.release();
    }
  },
);

// Copilot keeps the older prompt queued while the real tool runs. The browser
// clicks End before receiving the save echo that would seal the newer prompt.
test(
  "End cancels a follow-up still waiting for its draft save echo",
  { tag: "@copilot-only" },
  async ({ page, backend, agentType }) => {
    const gate = blockedCommand(backend.wsDir, "end-with-followup");
    const older = 'reply with "older-followup-before-explicit-end"';
    const prompt = 'reply with "followup-after-explicit-end"';
    const restored = `${older}\n\n${prompt}`;
    let tid: number;
    let saveCorrelation: string | undefined;
    let holding = false;
    let endSent = false;
    let stopped = false;
    let inputState: TaskDetails["input_state"];
    let restoredSaved = false;
    let canceledSeals = 0;
    let resumeServerFrames: (() => void) | undefined;

    await page.routeWebSocket((url) => url.pathname === "/_/ws", (browser) => {
      const server = browser.connectToServer();
      const held: (string | Buffer)[] = [];
      resumeServerFrames = () => {
        holding = false;
        for (const payload of held.splice(0)) browser.send(payload);
      };
      browser.onMessage((payload) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "set_draft" && frame.content === prompt)
          saveCorrelation = frame.correlation_id;
        if (frame.type === "close_stdin") endSent = true;
        if (frame.type === "seal_draft" && frame.text === prompt)
          canceledSeals++;
        server.send(payload);
      });
      server.onMessage((payload) => {
        const frame = JSON.parse(payload.toString()) as ControlMessage;
        if (frame.type === "draft_updated") {
          if (saveCorrelation && frame.correlation_id === saveCorrelation) {
            saveCorrelation = undefined;
            holding = true;
          }
          if (frame.tid === tid && frame.text === restored) restoredSaved = true;
        }
        // The Playwright manifest loads tests without the frontend runtime modules.
        if (
          (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
          frame.task.tid === tid
        ) {
          const alive: TaskCatalogRow["alive"] = frame.task.alive;
          if (frame.type === "task_updated") inputState = frame.details.input_state;
          if (endSent) stopped = (inputState ?? "stopped") === "stopped" && !(alive ?? false);
        }
        if (holding) held.push(payload);
        else browser.send(payload);
      });
    });

    await enterSession(page);
    try {
      await sendMessage(page, gate.prompt);
      await expect.poll(() => existsSync(gate.started)).toBe(true);
      tid = Number(new URL(page.url()).pathname.split("/").at(-1));

      await steerMessage(page, older);
      const olderRow = page.locator(".user-message:visible", { hasText: older });
      await olderRow.hover();
      await expect(
        olderRow
          .locator("..")
          .getByRole("button", { name: "Return to composer" }),
      ).toBeVisible();

      const input = page.locator(".input-textarea:visible");
      await input.fill(prompt);
      await expect.poll(() => holding).toBe(true);
      await page.locator(".btn-send:visible").click();
      const row = page.locator(".user-message:visible", { hasText: prompt });
      await expect(row).toBeVisible();
      await expect(queuedBadge(page, prompt)).toHaveCount(0);

      await page.getByRole("button", { name: "End", exact: true }).click();
      await expect.poll(() => endSent).toBe(true);
      gate.release();
      await expect
        .poll(() => stopped, { timeout: responseTimeout(agentType) })
        .toBe(true);
      resumeServerFrames!();

      await expect(input).toHaveValue(restored);
      await expect.poll(() => restoredSaved).toBe(true);
      await expect(olderRow).toHaveCount(0);
      await expect(row).toHaveCount(0);
      expect(stopped).toBe(true);
      expect(canceledSeals).toBe(0);
    } finally {
      gate.release();
    }
  },
);
