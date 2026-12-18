import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import type { SequencedUserReceipt } from "../../web/src/protocol";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { harnessTest } from "../lib/harness";
import { lastAssistantText } from "../lib/rendered-fixtures";
import { taskFrames } from "./history-actions";

const rejectionMarker = "/tmp/cydo-test-workspace/rejected-reminder";
const reminder = "Post-compaction task mode reminder";
const carrier = "the carrier";
const marker = "rearmed-reminder-observed";

// The relay delays Codex's first compaction steer until the native turn ends.
harnessTest(
  "rearms a rejected compaction reminder for the next turn",
  {
    only: ["codex"],
    because:
      "drives Codex auto-compaction and rejects its steer through the Codex relay",
    cydoConfig: () => {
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
        CYDO_REJECTED_STEER_MARKER: ${rejectionMarker}
`;
    },
  },
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(
      agentType,
      "trigger compaction",
      "sysprompt_mode_a",
    );
    const view = await taskView(client, tid);
    const frames = () => taskFrames(client, tid);
    const results = () =>
      frames().filter(
        (frame) => "event" in frame && frame.event.type === "turn/result",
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

    client.sendMessage(tid, "hold turn for rejected steer");
    await client.waitFor("Codex rejects the delayed compaction steer", () =>
      existsSync(rejectionMarker),
    );
    await client.waitForTurnIdle(tid, () => results().length >= 2);
    assert.equal(results().length, 2);
    assert.equal(client.systemMessages(tid, reminder).length, 0);

    client.sendMessage(tid, carrier);
    await client.waitFor(
      "carrier accepts its reminder",
      () =>
        diagnostics().length > 0 ||
        client.rawFrames.some((frame) => {
          const receipt = frame as Partial<SequencedUserReceipt>;
          const event = receipt.unconfirmedUserEvent;
          return (
            receipt.tid === tid &&
            receipt.agent_acked === true &&
            event &&
            "text" in event &&
            event.text?.startsWith(`[SYSTEM: ${reminder}]`)
          );
        }),
    );
    writeFileSync(join(backend.wsDir, "rearmed-reminder.release"), "");
    await client.waitForTurnIdle(tid, () => results().length >= 3);

    const reminders = client.systemMessages(tid, reminder);
    assert.deepEqual(
      { diagnostics: diagnostics(), reminderCount: reminders.length },
      { diagnostics: [], reminderCount: 1 },
    );
    assert.equal(results().length, 3);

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
        .slice(carrierIndex + 1, markerIndex)
        .every((row) => row.type !== "result"),
    );
    await expect(lastAssistantText(view, marker)).toBeVisible();
  },
);
