import { readMockCapture } from "../../web/src/test-support/appendLogs";
import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect } from "../../web/src/headless/locator";
import type { HarnessClient } from "../../web/src/headless/client";
import { follow, taskView } from "../../web/src/headless/render";
import { assistantText, activeStatusBand } from "../lib/rendered-fixtures";
import { harnessTest } from "../lib/harness";
import { claudeHasEnqueued } from "../lib/history";
import {
  fillComposer,
  sendFromComposer,
  killTask,
} from "../lib/session-lifecycle";

async function resumeIdleTask(
  client: HarnessClient,
  tid: number,
  checkProcessingBanner = false,
) {
  const view = await taskView(client, tid);
  await expect(view.locator(".btn-banner-resume")).toBeEnabled();
  client.resumeTask(tid);
  await expect(view.locator(".btn-banner-stop")).toBeVisible();
  if (checkProcessingBanner)
    await expect(activeStatusBand(view)).toHaveAttribute("data-status", "idle");
  await expect(view.locator(".btn-stop")).toHaveCount(0);
}

harnessTest(
  "status band restores working on reconnect and clears when stopped",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "band-ready"',
    );
    const view = await taskView(client, tid);
    const band = activeStatusBand(view);
    await expect(assistantText(view, "band-ready")).toBeVisible();
    await expect(band).toHaveAttribute("data-status", "idle");

    await sendFromComposer(client, tid, "stall session");
    await expect(band).toHaveAttribute("data-status", "working");

    client.disconnect();
    await client.reconnect();
    await client.reloadHistory(tid);
    const restoredBand = activeStatusBand(await taskView(client, tid));
    await expect(restoredBand).toHaveAttribute("data-status", "working");

    await killTask(client, tid);
    await expect(restoredBand).toHaveAttribute("data-status", "idle");
  },
);

// Codex signals work once per native turn, so answering cannot restore a lost signal.
harnessTest(
  "status band resumes working after reconnect during a prompt",
  {
    only: ["codex"],
    because: "Codex emits turn/started only once for the paused native turn",
  },
  async ({ client, agentType }) => {
    const question = "Resume work after reconnect? stall-on-followup";
    const tid = await client.createTask(
      agentType,
      'Please reply with "band-ready"',
    );
    const view = await taskView(client, tid);
    const band = activeStatusBand(view);
    await expect(assistantText(view, "band-ready")).toBeVisible();
    await expect(band).toHaveAttribute("data-status", "idle");
    await sendFromComposer(client, tid, `call askuserquestion ${question}`);

    await client.waitFor("paused turn with a pending question", () => {
      const task = client.tasks.get(tid);
      return task?.pendingAskUser != null && !task.isProcessing;
    });
    await expect(band).toHaveAttribute("data-status", "idle");

    client.disconnect();
    await client.reconnect();
    await client.reloadHistory(tid);
    await client.waitFor("work signal and prompt restored", () => {
      const task = client.tasks.get(tid);
      return task?.pendingAskUser != null && !task.isProcessing && task.turnWorking;
    });
    await expect(band).toHaveAttribute("data-status", "idle");

    client.answerAskUserQuestion(tid, [{ selectedOptions: ["Yes"] }]);
    await expect(band).toHaveAttribute("data-status", "working");

    await killTask(client, tid);
    await expect(band).toHaveAttribute("data-status", "idle");
  },
);

// Claude's native queue can start a new turn after a tool turn is interrupted.
harnessTest(
  "status band shows working on a queued turn before assistant output",
  {
    only: ["claude"],
    because: "Exercises Claude's native queue after interrupt",
  },
  async ({ client, agentType, backend }) => {
    const release = join(backend.wsDir, "status-band-tool.release");
    const prompt = "stall session";
    const command = `while [ ! -f ${release} ]; do sleep 0.1; done`;
    const requests = () =>
      readMockCapture<{ stream: boolean; lastUserTextBlocks: string[] }>(
        "anthropic",
      );
    const tid = await client.createTask(agentType, `run command ${command}`);
    const view = await taskView(client, tid);
    const band = activeStatusBand(view);
    try {
      await expect(
        view.locator(".tool-call", { hasText: command }),
      ).toBeVisible();
      await sendFromComposer(client, tid, prompt);
      await client.waitFor("Claude enqueues the stalled follow-up", () =>
        claudeHasEnqueued(tid, prompt),
      );
      const interruptFrame = client.frames.length;
      const requestCursor = requests().length;
      client.interrupt(tid);
      await client.waitFor("new work after the interrupted turn result", () => {
        const events = client.frames
          .slice(interruptFrame)
          .flatMap((frame) =>
            "event" in frame && frame.tid === tid ? [frame.event] : [],
          );
        const result = events.findIndex(
          (event) =>
            event.type === "turn/result" && event.end_reason === "interrupted",
        );
        return (
          result >= 0 &&
          events
            .slice(result + 1)
            .some((event) => event.type === "turn/working")
        );
      });
      await client.waitFor("Claude requests the queued stalled turn", () =>
        requests()
          .slice(requestCursor)
          .some(
            (request) =>
              request.stream && request.lastUserTextBlocks.includes(prompt),
          ),
      );
    } finally {
      writeFileSync(release, "");
    }
    await client.waitFor(
      "working band before queued turn produces assistant output",
      async () => (await band.getAttribute("data-status")) === "working",
    );

    client.disconnect();
    await client.reconnect();
    await client.reloadHistory(tid);
    const restoredBand = activeStatusBand(await taskView(client, tid));
    await expect(restoredBand).toHaveAttribute("data-status", "working");

    await killTask(client, tid);
    await expect(restoredBand).toHaveAttribute("data-status", "idle");
  },
);

harnessTest(
  "no duplicate messages after reload",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "nodups"',
    );
    await expect(
      (await taskView(client, tid)).locator('[data-testid="assistant-text"]', {
        hasText: "nodups",
      }),
    ).toBeVisible();
    await killTask(client, tid);

    let view = await taskView(client, tid);
    const countUserRows = async () => {
      const rows = view.locator(".message.user-message");
      await expect(rows.filter({ hasText: "nodups" })).toBeVisible();
      return rows.count();
    };
    const before = await countUserRows();

    client.disconnect();
    await client.reconnect();
    await client.reloadHistory(tid);
    view = await taskView(client, tid);
    await follow(
      view.locator(".sidebar-item .sidebar-label", { hasText: "nodups" }),
      tid,
    );

    const after = await countUserRows();
    assert.ok(
      after <= before,
      `User message count grew from ${before} to ${after}`,
    );
  },
);

harnessTest(
  "resumed session starts in idle state",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "resume-idle"',
    );
    await expect(
      (await taskView(client, tid)).locator('[data-testid="assistant-text"]', {
        hasText: "resume-idle",
      }),
    ).toBeVisible();
    await killTask(client, tid);
    await resumeIdleTask(client, tid, true);
    await fillComposer(client, tid, "hello");
  },
);

harnessTest(
  "session resume continues conversation",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "pre-resume"',
    );
    await expect(
      (await taskView(client, tid)).locator('[data-testid="assistant-text"]', {
        hasText: "pre-resume",
      }),
    ).toBeVisible();
    await killTask(client, tid);
    await resumeIdleTask(client, tid);
    await sendFromComposer(client, tid, 'Please reply with "post-resume"');
    await expect(
      (await taskView(client, tid)).locator('[data-testid="assistant-text"]', {
        hasText: "post-resume",
      }),
    ).toBeVisible();
  },
);

harnessTest(
  "sending message to stopped session auto-resumes it",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "before-auto"',
    );
    const view = await taskView(client, tid);
    // master session-lifecycle.spec.ts:136
    await expect(assistantText(view, "before-auto")).toBeVisible();
    // master session-lifecycle.spec.ts:140
    await killTask(client, tid);

    await sendFromComposer(client, tid, 'Please reply with "after-auto"');
    // master session-lifecycle.spec.ts:145
    await expect(assistantText(view, "after-auto")).toBeVisible();
  },
);
