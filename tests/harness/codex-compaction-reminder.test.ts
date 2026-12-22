import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, watch, writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { readMockCapture } from "../../web/src/test-support/appendLogs";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { harnessTest } from "../lib/harness";
import { queryLiveBackendDb } from "../lib/history";
import { lastAssistantText } from "../lib/rendered-fixtures";
import { endTask } from "../lib/session-lifecycle";
import { taskFrames } from "./history-actions";

const reminder = "Post-compaction task mode reminder";
const carrier = "hold turn for rejected steer";
const marker = "boundary-compaction-reminder-observed";

function relayConfig(interrupt: boolean) {
  const relay = "/tmp/cydo-backend/codex-steer-relay.mjs";
  mkdirSync("/tmp/cydo-backend", { recursive: true });
  const realCodex = execFileSync("sh", ["-lc", "command -v codex"], {
    encoding: "utf8",
  }).trim();
  writeFileSync(
    relay,
    `#!${process.execPath}\n${readFileSync("codex-steer-relay.mjs", "utf8")}`,
    { mode: 0o755 },
  );
  return `default_agent: codex
log_level: trace
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  codex:
    sandbox:
      env:
        CYDO_CODEX_BIN: ${relay}
        CYDO_REAL_CODEX_BIN: ${realCodex}
        CYDO_DELAYED_START_PREFIX: '[SYSTEM: ${reminder}]'
        CYDO_INTERRUPT_COMPACTION: '${interrupt ? "1" : "0"}'
`;
}

type Case = Parameters<typeof harnessTest>[2];

function reminderScenario(interrupt: boolean): Case {
  return async ({ client, agentType, backend }) => {
    const tid = await client.createTask(
      agentType,
      "trigger compaction",
      "sysprompt_mode_a",
    );
    const view = await taskView(client, tid);
    const frames = () => taskFrames(client, tid);
    const results = () =>
      frames().flatMap((frame) =>
        "event" in frame && frame.event.type === "turn/result"
          ? [frame.event]
          : [],
      );
    const diagnostics = () =>
      frames().flatMap((frame) =>
        "event" in frame &&
        frame.event.type === "cydo/task_diagnostic" &&
        frame.event.subject.includes(
          "Failed to deliver post-compaction reminder",
        )
          ? [frame.event.subject]
          : [],
      );
    await expect(
      lastAssistantText(view, "Ready for compaction."),
    ).toBeVisible();
    await client.waitForTurnIdle(tid);

    if (interrupt) {
      const gate = "/tmp/cydo-backend/compaction-gated";
      const controller = new AbortController();
      try {
        const ready = new Promise<void>((resolve) => {
          watch("/tmp/cydo-backend", { signal: controller.signal }, () => {
            if (existsSync(gate)) resolve();
          });
          if (existsSync(gate)) resolve();
        });
        client.sendMessage(tid, carrier);
        await ready;
        client.interrupt(tid);
      } finally {
        controller.abort();
      }
    } else {
      client.sendMessage(tid, carrier);
    }
    await expect(lastAssistantText(view, marker)).toBeVisible();
    await client.waitForTurnIdle(tid, () => results().length >= 3);

    const reminders = client.systemMessages(tid, reminder);
    assert.deepEqual(
      { diagnostics: diagnostics(), reminderCount: reminders.length },
      { diagnostics: [], reminderCount: 1 },
    );
    const completed = results();
    assert.equal(completed.length, 3);
    assert.ok(completed.every((event) => !event.is_error));
    const reminderPrefix = `[SYSTEM: ${reminder}]`;
    const modelRequests = readMockCapture<{
      userText: string | null;
      input: { role?: string; content?: { text?: string }[] }[];
    }>("openai").filter(({ userText }) => userText?.startsWith(reminderPrefix));
    assert.equal(modelRequests.length, 1);
    assert.equal(
      modelRequests[0]!.input.filter(
        ({ role, content }) =>
          role === "user" &&
          Array.isArray(content) &&
          content.some(({ text }) => text?.includes(reminderPrefix)),
      ).length,
      1,
    );

    const { blocks, messages } = client.tasks.get(tid)!;
    const carrierIndex = messages.findIndex(
      (message) =>
        message.type === "user" &&
        !message.pending &&
        canonicalUserTextFromDisplayMessage(message) === carrier,
    );
    const reminderIndex = messages.indexOf(reminders[0]!);
    const markerIndex = messages.findIndex(
      (message) =>
        message.type === "assistant" &&
        message.blockIds?.some((id) => blocks.get(id)?.text === marker),
    );
    assert.ok(carrierIndex >= 0 && carrierIndex < reminderIndex);
    assert.ok(markerIndex > reminderIndex);
    assert.ok(
      messages
        .slice(carrierIndex + 1, reminderIndex)
        .some((row) => row.type === "result"),
    );

    if (interrupt) {
      assert.equal(completed[1]?.end_reason, "interrupted");
      client.sendMessage(tid, 'reply with "next-carrier-observed"');
      await expect(lastAssistantText(view, "next-carrier-observed")).toBeVisible();
      await client.waitForTurnIdle(tid, () => results().length >= 4);
      await endTask(client, tid);
      assert.equal(client.systemMessages(tid, reminder).length, 1);
      return;
    }

    await endTask(client, tid);
    const [task] = queryLiveBackendDb<{ result_text: string }>(
      join(backend.workDir, "data/cydo/cydo.db"),
      `SELECT result_text FROM tasks WHERE tid = ${tid}`,
    );
    assert.equal(task?.result_text, "original steer turn completed");
  };
}

// The relay releases the ordinary carrier before forwarding the reminder.
harnessTest(
  "delivers a post-compaction reminder as a new turn at the boundary",
  {
    only: ["codex"],
    because: "controls the native Codex auto-compaction boundary through the relay",
    cydoConfig: () => relayConfig(false),
  },
  reminderScenario(false),
);

// The relay releases the compaction notifications on the native Interrupt.
harnessTest(
  "delivers one post-compaction reminder when interrupting its carrier",
  {
    only: ["codex"],
    because: "interrupts the real Codex carrier before CyDo sees its auto-compaction",
    cydoConfig: () => relayConfig(true),
  },
  reminderScenario(true),
);
