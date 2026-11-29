import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import type { HarnessClient } from "../../web/src/headless/client";
import { follow, taskView } from "../../web/src/headless/render";
import { assistantText, activeStatusBand } from "../lib/rendered-fixtures";
import { harnessTest } from "../lib/harness";
import {
  fillComposer,
  sendFromComposer,
  stopTask,
} from "../lib/session-lifecycle";

async function resumeIdleTask(
  client: HarnessClient,
  tid: number,
  checkProcessingBanner = false,
) {
  const view = taskView(client, tid);
  await expect(view.locator(".btn-banner-resume")).toBeEnabled();
  client.resumeTask(tid);
  await expect(view.locator(".btn-banner-stop")).toBeVisible();
  if (checkProcessingBanner)
    await expect(activeStatusBand(view)).toHaveAttribute("data-status", "idle");
  await expect(view.locator(".btn-stop")).toHaveCount(0);
}

harnessTest(
  "no duplicate messages after reload",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "nodups"',
    );
    await expect(
      taskView(client, tid).locator('[data-testid="assistant-text"]', {
        hasText: "nodups",
      }),
    ).toBeVisible();
    await stopTask(client, tid);

    const view = taskView(client, tid);
    const countUserRows = async () => {
      const rows = view.locator(".message.user-message");
      await expect(rows.filter({ hasText: "nodups" })).toBeVisible();
      return rows.count();
    };
    const before = await countUserRows();

    client.disconnect();
    await client.reconnect();
    await follow(
      view.locator(".sidebar-item .sidebar-label", { hasText: "nodups" }),
      tid,
    );

    await client.reloadHistory(tid);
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
      taskView(client, tid).locator('[data-testid="assistant-text"]', {
        hasText: "resume-idle",
      }),
    ).toBeVisible();
    await stopTask(client, tid);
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
      taskView(client, tid).locator('[data-testid="assistant-text"]', {
        hasText: "pre-resume",
      }),
    ).toBeVisible();
    await stopTask(client, tid);
    await resumeIdleTask(client, tid);
    await sendFromComposer(client, tid, 'Please reply with "post-resume"');
    await expect(
      taskView(client, tid).locator('[data-testid="assistant-text"]', {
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
    const view = taskView(client, tid);
    // master session-lifecycle.spec.ts:136
    await expect(assistantText(view, "before-auto")).toBeVisible();
    // master session-lifecycle.spec.ts:140
    await stopTask(client, tid);

    await sendFromComposer(client, tid, 'Please reply with "after-auto"');
    // master session-lifecycle.spec.ts:145
    await expect(assistantText(view, "after-auto")).toBeVisible();
  },
);
