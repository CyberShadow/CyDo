import { fieldsOfClass } from "../../web/src/taskStateFields";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { messageListView, taskView } from "../../web/src/headless/render";
import type { HistoryCheckpoint, TaskState } from "../../web/src/types";
import type { AgentType } from "../lib/agent";
import { waitForSettledTurnHistory } from "../lib/settled-history";
import { harnessTest } from "../lib/harness";
import { enableClaudePromptSnapshots } from "../lib/history";
import { activeStatusBand, assistantText } from "../lib/rendered-fixtures";
import {
  confirmConversationUndo,
  previewUndo,
  waitForReplyBoundary,
  waitForUserHistoryAnchor,
} from "./history-actions";

const prefix = "History resume prefix";
const suffix = ' é😀 "quoted" \\ path\nsecond line';
const prefixRelease = "/tmp/cydo-test-workspace/history-resume-prefix.release";
const tailRelease = "/tmp/cydo-test-workspace/history-resume-tail.release";
const endRelease = "/tmp/cydo-test-workspace/history-resume-end.release";

type WireFrame = {
  tid?: number;
  operation?: string;
  type?: string;
  seq?: number;
  cursor?: number;
  from_length?: number;
  history_length?: number;
  event?: { type: string; content?: string; category?: string };
};

function wireSince(client: HarnessClient, tid: number, offset = 0) {
  return (client.rawFrames.slice(offset) as WireFrame[]).filter(
    (frame) => frame.tid === tid,
  );
}

async function resume(client: HarnessClient, tid: number) {
  const offset = client.rawFrames.length;
  await client.reconnect();
  await client.waitForHistory();
  const frames = wireSince(client, tid, offset);
  assert.ok(frames.every((frame) => frame.type !== "task_history_start"));
  const [header] = frames.filter(
    (frame) => frame.type === "task_history_resume",
  );
  assert.ok(header);
  assert.ok(frames.some((frame) => frame.type === "task_history_end"));
  return { header, frames };
}

const projectionFields = fieldsOfClass("history", "snapshot");

function projection(task: TaskState) {
  const blockIds = [...task.blocks.keys()];
  return {
    ...Object.fromEntries(
      projectionFields.map((field) => [field, task[field]]),
    ),
    messages: task.messages.map(({ id: _id, blockIds: ids, ...row }) => {
      const sequences = Array.isArray(row.seq) ? row.seq : [row.seq];
      const effectiveEvent = (raw: unknown, index: number) => {
        const seq = sequences[index];
        return seq === undefined
          ? raw
          : (task.replacementEvents.get(seq) ?? raw);
      };
      return {
        ...row,
        rawSource: Array.isArray(row.rawSource)
          ? row.rawSource.map(effectiveEvent)
          : effectiveEvent(row.rawSource, 0),
        originalUserEvent: row.originalUserEvent
          ? effectiveEvent(row.originalUserEvent, 0)
          : undefined,
        blockIds: ids?.map((id) => blockIds.indexOf(id)),
      };
    }),
    blocks: [...task.blocks.values()].map(({ itemId: _id, ...block }) => block),
    itemIdMap: new Map(
      [...task.itemIdMap].map(([id, key]) => [id, blockIds.indexOf(key)]),
    ),
    itemEnrichments: new Map(
      [...task.itemEnrichments].map(([key, event]) => [
        blockIds.indexOf(key),
        event,
      ]),
    ),
    lastStderrRowId: task.messages.findIndex(
      ({ id }) => id === task.lastStderrRowId,
    ),
    alive: task.alive,
    isProcessing: task.isProcessing,
    ending: task.ending,
    canKill: task.canKill,
    killScope: task.killScope,
  };
}

function markup(client: HarnessClient, tid: number) {
  return taskView(client, tid)
    .render()
    .replace(/\bid="msg-[^"]+"/g, 'id="msg"');
}

for (const mode of ["reconnect", "reconnect-tail", "unsubscribe"] as const) {
  const tailOnly = mode === "reconnect-tail";
  const detach = mode === "unsubscribe";
  harnessTest(
    detach
      ? "resumes held history after unsubscribing on the same socket"
      : tailOnly
        ? "resumes growth of the same tail row"
        : "resumed transcript matches full replay",
    {},
    async ({ client, agentType }) => {
      for (const file of [prefixRelease, tailRelease, endRelease])
        rmSync(file, { force: true });
      const restoreMaster =
        agentType === "claude" ? enableClaudePromptSnapshots() : undefined;
      const peer = new HarnessClient();
      try {
        const tid = await client.createTask(
          agentType,
          "stream held history resume fixture",
        );
        await peer.waitForTaskList();
        if (agentType === "claude") {
          // The SDK mirrors its initial prompt context after streaming starts.
          // Let that context reach history before opening the block under test.
          await client.waitFor("Claude prompt context snapshot", () =>
            wireSince(client, tid).some(
              ({ event }) =>
                event?.type === "agent/context" &&
                event.category === "prompt_snapshot",
            ),
          );
          writeFileSync(prefixRelease, "");
        }
        const held = await client.waitFor("first text delta", () =>
          wireSince(client, tid).find(
            ({ event, seq, cursor }) =>
              seq !== undefined &&
              cursor !== undefined &&
              event?.type === "item/delta" &&
              event.content?.includes(prefix),
          ),
        );
        await peer.waitFor("peer sees the streaming task", () =>
          peer.tasks.has(tid),
        );
        await peer.reloadHistory(tid);
        const checkpoint = client.tasks.get(tid)?.historyCheckpoint;
        assert.ok(checkpoint);
        await client.waitForHistory();
        if (detach) {
          client.unsubscribeHistory(tid);
          assert.equal(client.tasks.get(tid)?.historyOperations, null);
        } else client.disconnect();
        const offset = client.rawFrames.length;
        writeFileSync(tailRelease, "");
        await peer.waitFor("all held chunks on the same row", () =>
          [...peer.tasks.get(tid)!.blocks.values()].some(
            (block) => block.type === "text" && block.text === prefix + suffix,
          ),
        );
        if (!tailOnly) {
          writeFileSync(endRelease, "");
          await waitForSettledTurnHistory(peer, tid, agentType);
        }

        let reply;
        if (detach) {
          client.subscribeHistory(tid);
          await client.waitForHistory();
          const frames = wireSince(client, tid, offset);
          const headers = frames.filter(
            ({ type }) =>
              type === "task_history_resume" || type === "task_history_start",
          );
          assert.deepEqual(
            headers.map(({ type }) => type),
            ["task_history_resume"],
          );
          assert.ok(frames.some(({ type }) => type === "task_history_end"));
          reply = { header: headers[0]!, frames };
        } else {
          reply = await resume(client, tid);
        }
        const { header, frames } = reply;
        assert.equal(header.from_length, checkpoint.length);
        const [tail] = frames.filter((frame) => frame.seq === held.seq);
        assert.equal(tail?.event?.content, suffix);
        assert.equal(tail?.cursor, held.cursor! + Buffer.byteLength(suffix));
        if (tailOnly) {
          assert.ok(
            [...client.tasks.get(tid)!.blocks.values()].some(
              (block) =>
                block.type === "text" && block.text === prefix + suffix,
            ),
          );
        } else {
          assert.ok(header.history_length! > header.from_length!);
          if (agentType === "claude") {
            assert.ok(
              frames.some(
                (frame) => frame.event?.type === "cydo/boundary_patch",
              ),
            );
          }
        }
        const fresh = new HarnessClient();
        try {
          await fresh.waitForTaskList();
          await fresh.reloadHistory(tid);
          assert.deepEqual(
            projection(client.tasks.get(tid)!),
            projection(fresh.tasks.get(tid)!),
          );
          assert.equal(markup(client, tid), markup(fresh, tid));
          if (detach)
            await expect(
              assistantText(taskView(client, tid), "second line"),
            ).toBeVisible();
        } finally {
          fresh.close();
        }
        if (tailOnly) {
          writeFileSync(endRelease, "");
          await client.waitForTurnIdle(tid);
        }
      } finally {
        peer.close();
        restoreMaster?.();
        for (const file of [prefixRelease, tailRelease, endRelease])
          rmSync(file, { force: true });
      }
    },
  );
}

harnessTest(
  "resumes with the replacement question and its current draft",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call askuserquestion-multi Which regions?",
    );
    const before = await client.waitFor(
      "first question",
      () => client.tasks.get(tid)?.pendingAskUser ?? undefined,
    );
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      assert.equal(
        peer.tasks.get(tid)?.pendingAskUser?.toolUseId,
        before.toolUseId,
      );
      client.disconnect();
      peer.answerAskUserQuestion(tid, [{ selectedOptions: ["East, Central"] }]);
      await peer.waitForTurnIdle(tid, (task) => task.pendingAskUser === null);
      peer.sendMessage(tid, "call askuserquestion-multi Which offices?");
      const next = await peer.waitFor(
        "replacement question",
        () => peer.tasks.get(tid)?.pendingAskUser ?? undefined,
      );
      assert.notEqual(next.toolUseId, before.toolUseId);
      const draft = {
        answers: [
          { selectedOptions: [], other: true, customText: "Remote offices" },
        ],
        comment: "",
      };
      peer.setAskUserDraft(tid, draft);
      await peer.reloadHistory(tid);
      await resume(client, tid);
      assert.deepEqual(client.tasks.get(tid)?.pendingAskUser, {
        ...next,
        draft,
      });
      await expect(
        taskView(client, tid).locator(".ask-custom-input"),
      ).toHaveText("Remote offices");
    } finally {
      peer.close();
    }
  },
);

async function seed(client: HarnessClient, agentType: AgentType) {
  const marker = "history-resume-fallback-seed";
  const tid = await client.createTask(agentType, `reply with "${marker}"`);
  await expect(assistantText(taskView(client, tid), marker)).toBeVisible();
  await waitForSettledTurnHistory(client, tid, agentType);
  assert.ok(client.tasks.get(tid)?.historyCheckpoint);
  return tid;
}

harnessTest(
  "reconnect takes readiness from the current task snapshot",
  {},
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    await client.waitFor(
      "ready before reconnect",
      () => client.tasks.get(tid)?.inputState === "ready",
    );
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      client.disconnect();
      peer.closeStdin(tid);
      await peer.waitFor(
        "session stopped while disconnected",
        () => peer.tasks.get(tid)?.inputState === "stopped",
      );

      await client.reconnect();
      assert.equal(client.tasks.get(tid)?.inputState, "stopped");
      await client.waitForHistory();
      assert.equal(client.tasks.get(tid)?.inputState, "stopped");
    } finally {
      peer.close();
    }
  },
);

harnessTest(
  "resume preserves catalog processing during the next turn",
  {},
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      client.disconnect();

      const completed = "resume-intervening-turn";
      peer.sendMessage(tid, `Please reply with "${completed}"`);
      await expect(assistantText(taskView(peer, tid), completed)).toBeVisible();
      await peer.waitForTurnIdle(tid);
      peer.sendMessage(tid, "stall session");
      await expect(activeStatusBand(taskView(peer, tid))).toHaveAttribute(
        "data-status",
        "working",
      );

      const { frames } = await resume(client, tid);
      assert.ok(frames.some((frame) => frame.event?.type === "turn/result"));
      assert.equal(client.tasks.get(tid)?.isProcessing, true);
      assert.equal(client.tasks.get(tid)?.turnWorking, true);
      await expect(activeStatusBand(taskView(client, tid))).toHaveAttribute(
        "data-status",
        "working",
      );
    } finally {
      peer.close();
    }
  },
);

async function expectFullReplay(
  client: HarnessClient,
  tid: number,
  stale: HistoryCheckpoint,
) {
  const offsetSent = client.sentFrames.length;
  const offset = client.rawFrames.length;
  await client.reconnect();
  await client.waitForHistory();
  const requests = client.sentFrames
    .slice(offsetSent)
    .filter((frame) => frame.tid === tid && frame.type === "request_history");
  assert.equal(requests.length, 1);
  const { epoch, generation, length, cursor, window_start } = stale;
  assert.deepEqual(requests[0]?.resume, {
    epoch,
    generation,
    length,
    window_start,
    ...(cursor !== undefined && { cursor }),
  });
  const frames = wireSince(client, tid, offset);
  assert.ok(frames.some((frame) => frame.type === "task_history_start"));
  assert.ok(frames.every((frame) => frame.type !== "task_history_resume"));
  assert.ok(frames.some((frame) => frame.type === "task_history_end"));
}

harnessTest(
  "replays stale checkpoints after a backend restart",
  {
    claudeProtocol: {
      expect: ["transcript_mirror", "journal/user", "journal/assistant"],
    },
  },
  async ({ client, agentType, backend }) => {
    const tid = await seed(client, agentType);
    const old = client.tasks.get(tid)!.historyCheckpoint!;
    client.disconnect();
    await backend.restart();
    await expectFullReplay(client, tid, old);
    assert.notEqual(client.tasks.get(tid)?.historyCheckpoint?.epoch, old.epoch);
  },
);

harnessTest(
  "does not restore a task deleted while disconnected",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createDraftTask(
      agentType,
      "Delete a checkpointed draft",
      "local",
      "/tmp/cydo-test-workspace",
    );
    await client.reloadHistory(tid);
    assert.ok(client.tasks.get(tid)?.historyCheckpoint);
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      client.disconnect();
      peer["send"]({ type: "delete_task", tid });
      await peer.waitFor("peer sees deletion", () => !peer.tasks.has(tid));
      const offset = client.sentFrames.length;
      await client.reconnect();
      await client.waitForHistory();
      assert.ok(!client.tasks.has(tid));
      assert.ok(
        client.sentFrames
          .slice(offset)
          .every(
            (frame) => frame.tid !== tid || frame.type !== "request_history",
          ),
      );
    } finally {
      peer.close();
    }
  },
);

// Pi, Antigravity, and OpenCode expose no Undo history operation.
harnessTest(
  "replays a new generation after another client undoes while disconnected",
  {
    except: ["pi", "agy", "opencode"],
    because: "Requires the agent's conversation Undo operation.",
  },
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    const marker = "history-resume-undo-target";
    client.sendMessage(tid, `reply with "${marker}"`);
    const anchor = await waitForUserHistoryAnchor(client, tid, marker);
    const view = taskView(client, tid);
    await expect(assistantText(view, marker)).toBeVisible();
    await waitForReplyBoundary(client, tid, view, marker);
    await waitForSettledTurnHistory(client, tid, agentType);
    const old = client.tasks.get(tid)!.historyCheckpoint!;
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      const preview = await previewUndo(peer, tid, anchor);
      client.disconnect();
      await confirmConversationUndo(peer, tid, preview);
      await expectFullReplay(client, tid, old);
      assert.notEqual(
        client.tasks.get(tid)?.historyCheckpoint?.generation,
        old.generation,
      );
      await expect(assistantText(view, marker)).toHaveCount(0);
    } finally {
      peer.close();
    }
  },
);

// Claude's accepted user echo stays provisional until the assistant starts.
harnessTest(
  "promotes a Claude echo held across reconnect",
  {
    only: ["claude"],
    because:
      "Exercises provisional Claude user echoes before assistant output.",
  },
  async ({ client, agentType }) => {
    for (const file of [prefixRelease, tailRelease, endRelease])
      rmSync(file, { force: true });
    const marker = "stream held Claude echo fixture";
    const tid = await seed(client, agentType);
    const peer = new HarnessClient();
    const user = (c: HarnessClient) =>
      c.tasks
        .get(tid)
        ?.messages.find(
          (row) =>
            row.type === "user" &&
            row.content.some(
              (block) => block.type === "text" && block.text === marker,
            ),
        );
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      client.sendMessage(tid, marker);
      await client.waitFor(
        "replayed pending echo",
        () => user(client)?.echoPending,
      );
      client.disconnect();
      writeFileSync(prefixRelease, "");
      writeFileSync(tailRelease, "");
      writeFileSync(endRelease, "");
      await expect(assistantText(taskView(peer, tid), prefix)).toBeVisible();
      await peer.waitForTurnIdle(tid);
      const { frames } = await resume(client, tid);
      assert.ok(
        frames.some((f) => f.event?.type === "item/started"),
        "resume suffix lacked assistant item start",
      );
      const fresh = new HarnessClient();
      try {
        await fresh.waitForTaskList();
        await fresh.reloadHistory(tid);
        assert.ok(user(fresh));
        assert.ok(user(client));
        assert.ok(
          !client.tasks
            .get(tid)!
            .messages.some(
              (row) =>
                row.type === "user" && (row.pending || row.ackState === 3),
            ),
        );
        assert.equal(user(peer)?.ackState, user(fresh)?.ackState);
        assert.equal(user(client)?.ackState, user(fresh)?.ackState);
        assert.equal(user(client)?.pending, user(fresh)?.pending);
      } finally {
        fresh.close();
      }
    } finally {
      peer.close();
      for (const f of [prefixRelease, tailRelease, endRelease])
        rmSync(f, { force: true });
    }
  },
);

// Pi, Antigravity, and OpenCode expose no Undo history operation.
harnessTest(
  "restores history when a peer reloads before the resume header",
  {
    except: ["pi", "agy", "opencode"],
    because: "Requires the agent's conversation Undo operation.",
  },
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    const removed = "headless-reconnect-undone";
    const view = taskView(client, tid);
    client.sendMessage(tid, `reply with "${removed}"`);
    await expect(assistantText(view, removed)).toBeVisible();
    await waitForReplyBoundary(client, tid, view, removed);
    await waitForSettledTurnHistory(client, tid, agentType);

    const peer = new HarnessClient();
    const send = WebSocket.prototype.send;
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      const anchor = await waitForUserHistoryAnchor(peer, tid, removed);
      const preview = await previewUndo(peer, tid, anchor);
      client.disconnect();
      const sentOffset = client.sentFrames.length;
      const receivedOffset = client.rawFrames.length;
      const held: (() => void)[] = [];
      WebSocket.prototype.send = function (payload) {
        const frame = JSON.parse(String(payload));
        if (
          this === client["socket"] &&
          frame.type === "request_history" &&
          frame.tid === tid
        ) {
          held.push(() => send.call(this, payload));
        } else {
          send.call(this, payload);
        }
      };
      await client.reconnect();
      assert.equal(held.length, 1);
      await confirmConversationUndo(peer, tid, preview);
      await client.waitFor("peer task_reload", () =>
        wireSince(client, tid, receivedOffset).find(
          ({ type }) => type === "task_reload",
        ),
      );
      assert.equal(client.tasks.get(tid)?.resume, undefined);
      WebSocket.prototype.send = send;
      for (const release of held) release();
      await client.waitForHistory();
      await expect(
        assistantText(view, "history-resume-fallback-seed"),
      ).toBeVisible();
      await expect(assistantText(view, removed)).toHaveCount(0);
      assert.deepEqual(
        client.sentFrames
          .slice(sentOffset)
          .filter((f) => f.tid === tid && f.type === "request_history")
          .map((f) => Boolean(f.resume)),
        [true, false],
      );
      assert.deepEqual(
        wireSince(client, tid, receivedOffset)
          .filter(
            ({ type }) =>
              type === "task_reload" || type?.startsWith("task_history_"),
          )
          .map(({ type }) => type),
        [
          "task_reload",
          "task_history_start",
          "task_history_end",
          "task_history_start",
          "task_history_end",
        ],
      );
    } finally {
      WebSocket.prototype.send = send;
      peer.close();
    }
  },
);

harnessTest(
  "grafts the same task after two reconnects",
  {},
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    const original = client.tasks.get(tid)!;
    const marker = "accepted-in-the-reconnect-gap";
    const peer = new HarnessClient();
    const send = WebSocket.prototype.send;
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      const { epoch, generation, length, cursor, window_start } =
        client.tasks.get(tid)!.historyCheckpoint!;
      const checkpoint = {
        epoch,
        generation,
        length,
        window_start,
        ...(cursor === undefined ? {} : { cursor }),
      };
      client.disconnect();
      peer.sendMessage(tid, `reply with "${marker}"`);
      await expect(assistantText(taskView(peer, tid), marker)).toBeVisible();
      await waitForSettledTurnHistory(peer, tid, agentType);

      for (const secondReconnect of [false, true]) {
        const offset = client.sentFrames.length;
        const held: (() => void)[] = [];
        WebSocket.prototype.send = function (payload) {
          if (
            this === client["socket"] &&
            JSON.parse(String(payload)).type === "request_history"
          )
            held.push(() => send.call(this, payload));
          else send.call(this, payload);
        };
        await client.reconnect();
        WebSocket.prototype.send = send;
        const requests = client.sentFrames
          .slice(offset)
          .filter(({ type }) => type === "request_history");
        assert.deepEqual(
          requests.map(({ tid, resume }) => ({ tid, resume })),
          [{ tid, resume: checkpoint }],
        );
        assert.equal(held.length, 1);
        assert.equal(client.tasks.get(tid)?.uuid, original.uuid);
        assert.equal(client.tasks.get(tid)?.historyLoaded, false);
        assert.deepEqual(client.tasks.get(tid)?.messages, []);
        if (!secondReconnect) {
          client.disconnect();
          continue;
        }
        const received = client.rawFrames.length;
        held[0]!();
        await client.waitForHistory();
        const view = taskView(client, tid);
        await expect(assistantText(view, marker)).toBeVisible();
        await expect(
          view.locator(".user-message", { hasText: marker }),
        ).toHaveCount(1);
        assert.equal(client.tasks.get(tid)?.uuid, original.uuid);
        assert.deepEqual(
          wireSince(client, tid, received)
            .filter(({ type }) => type?.startsWith("task_history_"))
            .map(({ type }) => type),
          ["task_history_resume", "task_history_end"],
        );
      }
    } finally {
      WebSocket.prototype.send = send;
      peer.close();
    }
  },
);

harnessTest(
  "drops a projection interrupted during a full replay",
  {},
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    const old = client.tasks.get(tid)!;
    // Keep the backend's real history end out of the reducer until we disconnect.
    const socket = client["socket"]!;
    const receive = socket.onmessage!;
    socket.onmessage = (event: MessageEvent<string | ArrayBuffer>) => {
      const frame = JSON.parse(
        typeof event.data === "string"
          ? event.data
          : new TextDecoder().decode(event.data),
      );
      if (frame.tid !== tid || frame.type !== "task_history_end")
        receive.call(socket, event);
    };
    const offset = client.rawFrames.length;
    client["historyRequests"].tryExplicitReload(tid, () => {
      throw new Error("The interrupted replay unexpectedly completed");
    });
    await client.waitFor("real full replay starts", () =>
      wireSince(client, tid, offset).find(
        ({ type }) => type === "task_history_start",
      ),
    );
    assert.equal(client.tasks.get(tid)?.historyCheckpoint, undefined);
    assert.equal(client.tasks.get(tid)?.historyLoaded, false);
    assert.equal(client.tasks.get(tid)?.uuid, old.uuid);
    client.disconnect();

    const sentOffset = client.sentFrames.length;
    await client.reconnect();
    const seeded = client.tasks.get(tid)!;
    assert.notEqual(seeded.uuid, old.uuid);
    assert.deepEqual(seeded.messages, []);
    assert.equal(seeded.historyCheckpoint, undefined);
    assert.equal(
      client.sentFrames
        .slice(sentOffset)
        .some(({ type }) => type === "request_history"),
      false,
    );
    await client.reloadHistory(tid);
    const view = taskView(client, tid);
    await expect(
      assistantText(view, "history-resume-fallback-seed"),
    ).toBeVisible();
  },
);

harnessTest(
  "settles an explicit history reload after a server error",
  {},
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    await client.waitForHistory();
    const socket = client["socket"]!;
    const nativeSend = WebSocket.prototype.send;
    const message = "History start_before exceeds history length";
    try {
      WebSocket.prototype.send = function (payload) {
        if (this === socket) {
          const frame = JSON.parse(String(payload));
          if (frame.tid === tid && frame.type === "request_history") {
            nativeSend.call(
              this,
              JSON.stringify({ ...frame, start_before: 2147483647 }),
            );
            return;
          }
        }
        nativeSend.call(this, payload);
      };
      await Promise.all([
        client.expectServerError(tid, message, "request_history"),
        assert.rejects(client.reloadHistory(tid), { message }),
      ]);
    } finally {
      WebSocket.prototype.send = nativeSend;
    }

    await client.waitForHistory();
    assert.deepEqual(client.tasks.get(tid)?.historyRequests, []);
    const reloaded = await client.reloadHistory(tid);
    assert.equal(reloaded.historyLoaded, true);
    await client.waitForHistory();
  },
);

// Claude provides two successive native peer rewinds.
harnessTest(
  "restores headless history after two peer reloads and a request error",
  {
    only: ["claude"],
    because: "Uses Claude peer conversation undo.",
    claudeProtocol: {
      expect: [
        "transcript_mirror",
        "stdin/control_request/rewind_conversation",
        "control_response/rewind_conversation",
      ],
    },
  },
  async ({ client, agentType }) => {
    const [kept, middle, last] = [
      "DOUBLE_RELOAD_KEEP",
      "DOUBLE_RELOAD_MIDDLE",
      "DOUBLE_RELOAD_LAST",
    ];
    const tid = await client.createTask(agentType, `reply with "${kept}"`);
    const view = messageListView(client, tid);
    await expect(assistantText(view, kept)).toBeVisible();
    await client.waitForTurnIdle(tid);
    for (const marker of [middle, last]) {
      client.sendMessage(tid, `reply with "${marker}"`);
      await expect(assistantText(view, marker)).toBeVisible();
      await waitForReplyBoundary(client, tid, view, marker);
      await waitForSettledTurnHistory(client, tid, agentType);
    }
    const supportsResume = Boolean(client.tasks.get(tid)?.historyCheckpoint);
    client.disconnect();

    await client.reconnect();
    if (!supportsResume) await client.reloadHistory(tid);
    await client.waitForHistory();
    const peer = new HarnessClient();
    const held: Record<string, unknown>[] = [];
    const socket = client["socket"]!;
    const nativeSend = WebSocket.prototype.send;
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      const offset = client.rawFrames.length;
      const relevant = () =>
        wireSince(client, tid, offset)
          .filter(
            ({ type, operation }) =>
              type === "task_reload" ||
              type?.startsWith("task_history_") ||
              operation === "request_history",
          )
          .map(({ type }) => type);
      WebSocket.prototype.send = function (payload) {
        const frame = JSON.parse(String(payload));
        if (
          this === socket &&
          frame.tid === tid &&
          frame.type === "request_history"
        ) {
          held.push(frame);
          return;
        }
        nativeSend.call(this, payload);
      };

      for (const marker of [last, middle]) {
        const anchor = await waitForUserHistoryAnchor(peer, tid, marker);
        await confirmConversationUndo(
          peer,
          tid,
          await previewUndo(peer, tid, anchor),
        );
        await expect(
          assistantText(messageListView(peer, tid), marker),
        ).toHaveCount(0);
        await peer.waitForHistory();
      }
      await client.waitFor(
        "two genuine peer reloads",
        () => relevant().filter((type) => type === "task_reload").length === 2,
      );
      assert.ok(held[0], "the first reload requests history");
      nativeSend.call(
        socket,
        JSON.stringify({ ...held[0], start_before: 2147483647 }),
      );
      await client.waitFor("genuine history bounds error", () =>
        relevant().includes("error"),
      );
      assert.ok(held[1], "the second reload queued a full replacement");
      assert.equal(held[1].resume, undefined);
      WebSocket.prototype.send = nativeSend;
      nativeSend.call(socket, JSON.stringify(held[1]));
      await client.waitForHistory();
      await expect(assistantText(view, kept)).toBeVisible();
      for (const marker of [middle, last])
        await expect(assistantText(view, marker)).toHaveCount(0);
      assert.deepEqual(relevant(), [
        "task_reload",
        "task_reload",
        "error",
        "task_history_start",
        "task_history_end",
      ]);
    } finally {
      WebSocket.prototype.send = nativeSend;
      peer.close();
    }
  },
);

// Codex app-server exposes delegated child threads as virtual resource tasks.
harnessTest(
  "virtual route task resumes missed rows after reconnect",
  {
    only: ["codex"],
    because:
      "Codex app-server exposes delegated child threads as virtual resource tasks",
    cydoConfig: () => `
log_level: trace
default_agent: codex
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  codex:
    model_aliases:
      large: gpt-5.6-sol
`,
  },
  async ({ client, backend, agentType }) => {
    const gate = join(backend.wsDir, `virtual-resume-${randomUUID()}.release`);
    const hasCommandOutput = ({ event }: WireFrame) =>
      event?.type === "item/delta" && event.content?.includes("busy-child-done");
    const peer = new HarnessClient();
    try {
      const ownerTid = await client.createTask(
        agentType,
        `spawn child run held-question gate ${gate}`,
        "blank",
      );
      const child = await client.waitFor("virtual child task", () =>
        [...client.tasks.values()].find(
          (task) =>
            task.tid !== null &&
            task.parentTid === ownerTid &&
            task.resourceKind === "codex_thread",
        ),
      );
      const childTid = child.tid!;
      await peer.waitForTaskList();
      await peer.waitFor("peer sees the virtual child", () =>
        peer.tasks.has(childTid),
      );
      await peer.reloadHistory(childTid);

      await client.waitFor(
        "virtual child history and gated command",
        () =>
          client.tasks.get(childTid)?.historyCheckpoint !== undefined &&
          client
            .toolBlocks(childTid, "codex/commandExecution")
            .some((block) => JSON.stringify(block.input).includes(gate)),
      );
      const peerOffset = peer.rawFrames.length;
      const before = client.tasks.get(childTid)?.historyCheckpoint;
      assert.ok(before, "virtual child has a history checkpoint");
      client.disconnect();
      writeFileSync(gate, "");
      await peer.waitFor("peer sees output from the released command", () =>
        wireSince(peer, childTid, peerOffset).some(hasCommandOutput),
      );
      await peer.waitForTurnIdle(childTid);

      const { header, frames } = await resume(client, childTid);
      assert.equal(header.from_length, before.length);
      const historyLength = header.history_length;
      assert.ok(
        historyLength !== undefined && historyLength > before.length,
        "resume delivered rows appended while disconnected",
      );
      assert.ok(
        frames.some(
          (frame) =>
            frame.seq !== undefined &&
            frame.seq < historyLength &&
            hasCommandOutput(frame),
        ),
        "resume delivered output from the released command",
      );

      const fresh = new HarnessClient();
      try {
        await fresh.waitForTaskList();
        await fresh.reloadHistory(childTid);
        assert.deepEqual(
          projection(client.tasks.get(childTid)!),
          projection(fresh.tasks.get(childTid)!),
        );
        assert.equal(markup(client, childTid), markup(fresh, childTid));
      } finally {
        fresh.close();
      }
    } finally {
      peer.close();
      rmSync(gate, { force: true });
    }
  },
);

async function waitForUnsubscribeBarrier(client: HarnessClient, tid: number) {
  const offset = client.rawFrames.length;
  client["send"]({ type: "request_task_settings", tid });
  await client.waitFor("settings reply after unsubscribe", () =>
    wireSince(client, tid, offset).find(({ type }) => type === "task_settings"),
  );
}

harnessTest(
  "restores a replacement question across a same-socket detach",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call askuserquestion-multi Which regions?",
    );
    const original = await client.waitFor(
      "initial question",
      () => client.tasks.get(tid)?.pendingAskUser ?? undefined,
    );
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      client.unsubscribeHistory(tid);
      const checkpoint = client.tasks.get(tid)!.historyCheckpoint!;
      await waitForUnsubscribeBarrier(client, tid);
      const offset = client.rawFrames.length;

      peer.answerAskUserQuestion(tid, [{ selectedOptions: ["East, Central"] }]);
      await peer.waitForTurnIdle(tid, (task) => task.pendingAskUser === null);
      peer.sendMessage(tid, "call askuserquestion-multi Which offices?");
      const next = await peer.waitFor("replacement question", () => {
        const prompt = peer.tasks.get(tid)?.pendingAskUser;
        if (prompt && prompt.toolUseId !== original.toolUseId) return prompt;
      });
      const draft = {
        answers: [
          { selectedOptions: [], other: true, customText: "Remote offices" },
        ],
        comment: "",
      };
      peer.setAskUserDraft(tid, draft);
      await peer.reloadHistory(tid);
      assert.equal(client.tasks.get(tid)?.pendingAskUser, undefined);
      assert.deepEqual(client.tasks.get(tid)?.historyCheckpoint, checkpoint);

      client.subscribeHistory(tid);
      await client.waitForHistory();
      assert.deepEqual(
        wireSince(client, tid, offset)
          .filter(
            ({ type }) =>
              type === "task_history_resume" || type === "task_history_start",
          )
          .map(({ type, from_length }) => [type, from_length]),
        [["task_history_resume", checkpoint.length]],
      );
      assert.deepEqual(client.tasks.get(tid)?.pendingAskUser, {
        ...next,
        draft,
      });
      await expect(
        taskView(client, tid).locator(".ask-custom-input"),
      ).toHaveText("Remote offices");
    } finally {
      peer.close();
    }
  },
);

for (const detached of [false, true]) {
  // Use Claude's persisted user boundary and the browser's replay draft recovery.
  harnessTest(
    detached
      ? "recovers a known Undo prompt after detach"
      : "recovers a known Undo prompt with uninterrupted history",
    { only: ["claude"], because: "Checks Claude's conversation Undo." },
    async ({ client, agentType }) => {
      const tid = await seed(client, agentType);
      const marker = "known-undo-draft-from-first-tab";
      const prompt = `reply with "${marker}"`;
      client.sendMessage(tid, prompt);
      const view = taskView(client, tid);
      await expect(assistantText(view, marker)).toBeVisible();
      await waitForReplyBoundary(client, tid, view, marker);
      const anchor = await waitForUserHistoryAnchor(client, tid, marker);

      const peer = new HarnessClient();
      try {
        await peer.waitForTaskList();
        await peer.reloadHistory(tid);
        const preview = await previewUndo(peer, tid, anchor);
        if (detached) {
          client.unsubscribeHistory(tid);
          await waitForUnsubscribeBarrier(client, tid);
        }
        const offset = client.rawFrames.length;
        await confirmConversationUndo(peer, tid, preview);
        await client.waitFor("first tab receives Undo reload", () =>
          wireSince(client, tid, offset).find(
            ({ type }) => type === "task_reload",
          ),
        );
        if (detached) client.subscribeHistory(tid);
        await client.waitForHistory();
        await expect(
          assistantText(messageListView(client, tid), marker),
        ).toHaveCount(0);
        assert.deepEqual(
          client.tasks.get(tid)?.recoveredDrafts.map(({ text }) => text),
          [prompt],
        );
      } finally {
        peer.close();
      }
    },
  );
}

for (const detach of [true, false]) {
  // Pi, Antigravity, and OpenCode expose no Undo history operation.
  harnessTest(
    detach
      ? "revisits a detached task after a peer undoes a missed turn"
      : "revisits a subscribed task after a peer undoes a new turn",
    {
      except: ["pi", "agy", "opencode"],
      because: "Requires conversation Undo.",
    },
    async ({ client, agentType }) => {
      const tid = await seed(client, agentType);
      const old = client.tasks.get(tid)!.historyCheckpoint!;
      assert.equal(old.window_start, 0);
      const peer = new HarnessClient();
      try {
        await peer.waitForTaskList();
        await peer.reloadHistory(tid);
        if (detach) {
          client.unsubscribeHistory(tid);
          await waitForUnsubscribeBarrier(client, tid);
        }
        const offset = client.rawFrames.length;
        const marker = "verifier-missed-undo-anchor";
        peer.sendMessage(tid, `reply with "${marker}"`);
        const view = taskView(peer, tid);
        await expect(assistantText(view, marker)).toBeVisible();
        await waitForReplyBoundary(peer, tid, view, marker);
        await peer.waitForTurnIdle(tid);
        const anchor = await waitForUserHistoryAnchor(peer, tid, marker);
        if (detach) {
          assert.deepEqual(client.tasks.get(tid)!.historyCheckpoint, old);
          assert.equal(
            wireSince(client, tid, offset).some(({ seq }) => seq !== undefined),
            false,
          );
        } else {
          await waitForUserHistoryAnchor(client, tid, marker);
        }
        await confirmConversationUndo(
          peer,
          tid,
          await previewUndo(peer, tid, anchor),
        );
        await client.waitFor("undo reload reaches the first tab", () =>
          wireSince(client, tid, offset).find(
            ({ type }) => type === "task_reload",
          ),
        );
        client.subscribeHistory(tid);
        await client.waitForHistory();
        assert.notEqual(
          client.tasks.get(tid)!.historyCheckpoint!.generation,
          old.generation,
        );
        const firstView = messageListView(client, tid);
        await expect(
          assistantText(firstView, "history-resume-fallback-seed"),
        ).toBeVisible();
        await expect(assistantText(firstView, marker)).toHaveCount(0);
      } finally {
        peer.close();
      }
    },
  );
}

harnessTest(
  "resubscribes immediately then sends after a second detach",
  {},
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    const old = client.tasks.get(tid)!.historyCheckpoint!;
    let offset = client.rawFrames.length;
    client.unsubscribeHistory(tid);
    client.subscribeHistory(tid);
    await client.waitForHistory();
    assert.deepEqual(
      wireSince(client, tid, offset)
        .filter(
          ({ type }) =>
            type === "task_history_resume" || type === "task_history_start",
        )
        .map(({ type, from_length }) => [type, from_length]),
      [["task_history_resume", old.length]],
    );
    assert.deepEqual(client.tasks.get(tid)!.historyCheckpoint, old);
    offset = client.rawFrames.length;
    client.unsubscribeHistory(tid);
    const marker = "verifier-send-while-detached";
    client.sendMessage(tid, `reply with "${marker}"`);
    client.subscribeHistory(tid);
    await client.waitForHistory();
    await expect(assistantText(taskView(client, tid), marker)).toBeVisible();
    await client.waitForTurnIdle(tid);
    assert.ok(client.tasks.get(tid)!.historyCheckpoint!.length > old.length);
    assert.equal(
      wireSince(client, tid, offset).filter(
        ({ type }) => type === "task_history_resume",
      ).length,
      1,
    );
  },
);

harnessTest(
  "stays usable when deletion crosses an unsubscribe",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createDraftTask(
      agentType,
      "Verifier delete after detach",
      "local",
      "/tmp/cydo-test-workspace",
    );
    await client.reloadHistory(tid);
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      const offset = client.rawFrames.length;
      peer["send"]({ type: "delete_task", tid });
      client.unsubscribeHistory(tid);
      await client.waitFor(
        "deleted task removed without closing socket",
        () =>
          !client.tasks.has(tid) &&
          wireSince(client, tid, offset).some(
            ({ type }) => type === "task_deleted",
          ),
      );
      await seed(client, agentType);
    } finally {
      peer.close();
    }
  },
);
