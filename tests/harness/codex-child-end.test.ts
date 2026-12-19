import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { rmSync } from "node:fs";
import { join } from "node:path";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";

const titleGate = "http://127.0.0.1:9000/api/codex-child-end-title";

// Codex child threads keep running on a shared app-server unless their owner interrupts them.
harnessTest(
  "Ending a Codex owner interrupts its running child",
  {
    only: ["codex"],
    because:
      "Codex child threads keep running on a shared app-server unless their owner interrupts them",
    cydoConfig: () => `
log_level: trace
default_agent: codex
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  codex:
    model_aliases:
      large: codex-mini-latest
`,
  },
  async ({ client, backend, agentType }) => {
    const gate = join(backend.wsDir, `codex-child-${randomUUID()}.release`);
    const ownerTid = await client.createTask(
      agentType,
      `spawn child run held-question gate ${gate} codex-child-end-title-fixture`,
      "blank",
    );

    try {
      const child = await client.waitFor(
        "child running its gated command",
        () =>
          [...client.tasks.values()].find(
            (task) =>
              task.tid !== null &&
              task.parentTid === ownerTid &&
              task.resourceKind === "codex_thread" &&
              task.isProcessing &&
              client
                .toolBlocks(task.tid, "codex/commandExecution")
                .some((block) => JSON.stringify(block.input).includes(gate)),
          ),
      );
      const childTid = child.tid;
      assert.ok(childTid !== null);
      await client.waitForTurnIdle(
        ownerTid,
        (task) =>
          task.alive &&
          [...task.blocks.values()].some(
            (block) =>
              block.type === "text" && block.text.trim() === "spawn child done",
          ),
      );
      await client.waitFor(
        "owner title request held by mock",
        async () => (await fetch(titleGate)).status === 204,
      );

      assert.equal(client.tasks.get(childTid)?.isProcessing, true);
      assert.equal(client.tasks.get(ownerTid)?.alive, true);
      const beforeEnd = client.frames.length;
      await endTask(client, ownerTid);
      await client.waitFor(
        "owner session ended",
        () => client.tasks.get(ownerTid)?.alive === false,
      );

      // The WebSocket may deliver both transitions between waitFor samples.
      const frames = client.frames.slice(beforeEnd);
      const childIdle = frames.findIndex(
        (frame) =>
          "type" in frame &&
          (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
          frame.task.tid === childTid &&
          !frame.task.isProcessing,
      );
      const ownerEnded = frames.findIndex(
        (frame) =>
          "type" in frame &&
          (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
          frame.task.tid === ownerTid &&
          !frame.task.alive,
      );
      assert.ok(ownerEnded >= 0, "owner published its stopped snapshot");
      assert.ok(
        childIdle >= 0 && childIdle < ownerEnded,
        "child stopped processing before the owner ended",
      );
      const lastChildResult = frames
        .slice(0, ownerEnded)
        .reverse()
        .find(
          (frame) =>
            "event" in frame &&
            frame.tid === childTid &&
            frame.event.type === "turn/result",
        );
      assert.ok(
        lastChildResult &&
          "event" in lastChildResult &&
          lastChildResult.event.type === "turn/result",
        "child reported its turn outcome before the owner ended",
      );
      assert.equal(lastChildResult.event.end_reason, "interrupted");
      assert.equal(client.tasks.get(childTid)?.isProcessing, false);

      await client.archiveTask(childTid);
      await client.archiveTask(ownerTid);

      const release = await fetch(titleGate, { method: "POST" });
      assert.equal(
        release.status,
        204,
        "title request stayed held through archive",
      );
      await client.waitFor(
        "owner title generated after release",
        () => client.tasks.get(ownerTid)?.title === "Child End Title",
      );
    } finally {
      rmSync(gate, { force: true });
    }
  },
);
