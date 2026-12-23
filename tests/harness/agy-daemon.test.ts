import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import { extractResultText } from "../../web/src/toolResultFields";
import { blockedCommand } from "../lib/blocked-command";
import { harnessTest } from "../lib/harness";

function hasText(client: HarnessClient, tid: number, text: string) {
  return [...client.tasks.get(tid)!.blocks.values()].some(
    (block) => block.type === "text" && block.text.trim() === text,
  );
}

function sessionFailure(client: HarnessClient, tid: number) {
  for (const frame of client.frames) {
    if (
      "event" in frame &&
      frame.tid === tid &&
      frame.event.type === "cydo/task_diagnostic" &&
      frame.event.subject === "Antigravity session failed"
    )
      return `${frame.event.subject}. ${frame.event.body}`;
  }
  return undefined;
}

// Antigravity reports a finished daemon by starting a model turn itself.
harnessTest(
  "agy shows the turn it starts when a daemon command finishes while idle",
  {
    only: ["agy"],
    because: "Checks the turn Antigravity starts without an ACP prompt",
    backendLogPath: "/tmp/cydo-agy-daemon.log",
  },
  async ({ client, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "agy-daemon");
    // printf assembles the output, so the command text does not contain it.
    const command = `${gate.command}; printf 'agy-daemon-%s' output`;
    try {
      const tid = await client.createTask(
        agentType,
        `run daemon command ${command}`,
      );
      await gate.waitForStart(client);
      await client.waitForTurnIdle(tid, () => hasText(client, tid, "Done."));
      const daemon = () => {
        const blocks = client.toolBlocks(tid, "agy/run_command");
        assert.equal(blocks.length, 1);
        return blocks[0]!;
      };
      assert.equal(daemon().result, undefined);
      assert.ok(client.tasks.get(tid)?.alive);

      const released = client.frames.length;
      gate.release();
      await client.waitFor(
        "the daemon's completion turn or a session failure",
        () =>
          hasText(client, tid, "Daemon finished.") ||
          sessionFailure(client, tid) !== undefined,
      );
      assert.equal(sessionFailure(client, tid), undefined);
      const result = daemon().result;
      assert.ok(result);
      assert.match(extractResultText(result.content)!, /agy-daemon-output/);
      const expectOneRow = async () =>
        expect(
          (await messageListView(client, tid)).locator(
            ".message.assistant-message",
            { hasText: "Daemon finished." },
          ),
        ).toHaveCount(1);
      await expectOneRow();
      // Antigravity does not report the end of its own turn, so CyDo shows the
      // output without a working state.
      for (const frame of client.frames.slice(released)) {
        if (!("type" in frame)) continue;
        const rows =
          frame.type === "task_updated" ||
          frame.type === "task_catalog_updated"
            ? [frame.task]
            : frame.type === "tasks_list"
              ? frame.tasks
              : [];
        for (const row of rows)
          if (row.tid === tid) {
            assert.equal(row.status, "alive");
            assert.ok(!row.isProcessing);
          }
      }
      assert.ok(client.tasks.get(tid)?.alive);

      const reply = "Agy answers after the daemon";
      client.sendMessage(tid, `reply with "${reply}"`);
      await client.waitForTurnIdle(tid, () => hasText(client, tid, reply));
      assert.ok(client.tasks.get(tid)?.alive);
      assert.equal(sessionFailure(client, tid), undefined);
      await expectOneRow();
      const assistantRows = async () =>
        (await messageListView(client, tid))
          .locator(".message.assistant-message")
          .count();
      const liveRows = await assistantRows();
      await client.reloadHistory(tid);
      await expectOneRow();
      assert.equal(await assistantRows(), liveRows);
      assert.ok(hasText(client, tid, reply));
    } finally {
      gate.release();
    }
  },
);
