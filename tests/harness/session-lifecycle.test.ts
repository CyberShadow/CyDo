import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import {
  all,
  one,
  renderSidebar,
  renderTaskPane,
} from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import {
  fillComposer,
  sendFromComposer,
  stopTask,
  waitForPaneElement,
} from "../lib/session-lifecycle";

async function resumeIdleTask(
  client: HarnessClient,
  tid: number,
  checkProcessingBanner = false,
) {
  await waitForPaneElement(client, tid, ".btn-banner-resume", true);
  client.resumeTask(tid);
  await waitForPaneElement(client, tid, ".btn-banner-stop");
  if (checkProcessingBanner)
    await client.waitFor(
      "rendered status band to show idle",
      () => one(renderTaskPane(client, tid), ".status-band")?.getAttribute("data-status") === "idle",
    );
  await client.waitFor(
    "rendered .btn-stop to disappear",
    () => !one(renderTaskPane(client, tid), ".btn-stop"),
  );
}

harnessTest(
  "no duplicate messages after reload",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "nodups"',
    );
    await client.waitForAssistantText(tid, "nodups");
    await stopTask(client, tid);

    const userSelector = ".message.user-message";
    const countUserRows = () =>
      client.waitFor("rendered user message nodups", () => {
        const pane = renderTaskPane(client, tid);
        return (
          one(pane, userSelector, "nodups") && all(pane, userSelector).length
        );
      });
    const before = await countUserRows();

    client.disconnect();
    await client.reconnect();
    const label = await client.waitFor("rendered sidebar label nodups", () =>
      one(renderSidebar(client), ".sidebar-item .sidebar-label", "nodups"),
    );
    assert.equal(
      label.closest(".sidebar-item")?.getAttribute("data-tid"),
      String(tid),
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
    await client.waitForAssistantText(tid, "resume-idle");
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
    await client.waitForAssistantText(tid, "pre-resume");
    await stopTask(client, tid);
    await resumeIdleTask(client, tid);
    await sendFromComposer(client, tid, 'Please reply with "post-resume"');
    await client.waitForAssistantText(tid, "post-resume");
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
    await client.waitForAssistantText(tid, "before-auto");
    await stopTask(client, tid);

    await sendFromComposer(client, tid, 'Please reply with "after-auto"');
    await client.waitForAssistantText(tid, "after-auto");
  },
);
