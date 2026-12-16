import assert from "node:assert/strict";
import { conversationOutline } from "../../web/src/conversationOutline";
import { messageListView } from "../../web/src/headless/render";
import type { HarnessClient } from "../../web/src/headless/client";
import type { TaskState } from "../../web/src/types";
import { harnessTest } from "../lib/harness";
import {
  confirmConversationUndo,
  previewUndo,
  waitForReplyBoundary,
  waitForUserHistoryAnchor,
} from "./history-actions";

const prompt = (reply: string) => `Please reply with "${reply}"`;
const overview = (task: TaskState) =>
  conversationOutline(task).map(({ kind, badge, preview, final }) => ({
    kind,
    label: badge?.label,
    preview,
    final,
  }));

async function waitForReply(client: HarnessClient, tid: number, reply: string) {
  await client.waitForTurnIdle(tid, (task) =>
    [...task.blocks.values()].some(
      (block) => block.type === "text" && block.text.trim() === reply,
    ),
  );
}

harnessTest(
  "overview lists full history and updates after a new turn",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, prompt("outline-first"));
    await waitForReply(client, tid, "outline-first");
    client.sendMessage(tid, "text before tool");
    await waitForReply(client, tid, "Done.");
    client.sendMessage(tid, prompt("outline-third"));
    await waitForReply(client, tid, "outline-third");

    const full = await client.reloadHistory(tid);
    const expected = overview(full);
    assert.deepEqual(
      expected.map(({ kind, preview, final }) => [kind, preview, final]),
      [
        ["user", prompt("outline-first"), false],
        ["agent", "outline-first", true],
        ["user", "text before tool", false],
        ["agent", "pre-tool-visible-text", false],
        ["agent", "Done.", true],
        ["user", prompt("outline-third"), false],
        ["agent", "outline-third", true],
      ],
    );

    client.sendMessage(tid, prompt("outline-live"));
    await waitForReply(client, tid, "outline-live");
    assert.deepEqual(overview(client.tasks.get(tid)!), [
      ...expected,
      {
        kind: "user",
        label: undefined,
        preview: prompt("outline-live"),
        final: false,
      },
      { kind: "agent", label: undefined, preview: "outline-live", final: true },
    ]);
  },
);

// Pi, Antigravity, and OpenCode do not support conversation undo.
harnessTest(
  "overview drops the undone turn after replay",
  { except: ["pi", "agy", "opencode"], because: "Pi, Antigravity, and OpenCode do not support conversation undo" },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, prompt("outline-kept"));
    await waitForReply(client, tid, "outline-kept");
    const kept = overview(await client.reloadHistory(tid));
    assert.deepEqual(
      kept.map(({ preview }) => preview),
      [prompt("outline-kept"), "outline-kept"],
    );

    client.sendMessage(tid, prompt("outline-undone"));
    await waitForReply(client, tid, "outline-undone");
    assert.deepEqual(
      overview(client.tasks.get(tid)!)
        .slice(-2)
        .map(({ preview }) => preview),
      [prompt("outline-undone"), "outline-undone"],
    );
    const anchor = await waitForUserHistoryAnchor(
      client,
      tid,
      "outline-undone",
    );
    await waitForReplyBoundary(client, tid, messageListView(client, tid), "outline-undone");
    const preview = await previewUndo(client, tid, anchor);
    await confirmConversationUndo(client, tid, preview);
    assert.deepEqual(overview(client.tasks.get(tid)!), kept);
  },
);
