import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";
import { endTask } from "../lib/session-lifecycle";
import {
  assistantUndoAnchor,
  assertStaleUndoRefused,
  confirmConversationUndo,
  previewUndo,
  waitForReplyBoundary,
  waitForUserHistoryAnchor,
} from "./history-actions";

// Codex does not support undo at an assistant boundary (15d7792c).
// Pi and Antigravity lack conversation undo.
// The follow-up is sent as soon as reply text appears. OpenCode can deliver
// both prompts in one execution, leaving the follow-up without an undo boundary.
harnessTest(
  "offline assistant undo retains its prompt",
  {
    except: ["codex", "pi", "agy", "opencode"],
    because:
      "OpenCode can deliver the follow-up in the same execution when it is sent as soon as reply text appears, leaving it without an undo boundary.",
  },
  async ({ client, agentType }) => {
    const prompt = "ASSISTANT_UNDO_PROMPT";
    const selected = "ASSISTANT_UNDO_SELECTED";
    const later = "ASSISTANT_UNDO_LATER";

    // master undo.spec.ts:167
    // master undo.spec.ts:168
    const tid = await client.createTask(
      agentType,
      `Reply exactly with ${selected}. ${prompt}`,
    );
    let view = await messageListView(client, tid);
    // master undo.spec.ts:169
    await expect(assistantText(view, selected)).toBeVisible();
    // master undo.spec.ts:170
    client.sendMessage(tid, `reply with "${later}"`);
    // master undo.spec.ts:171
    await expect(assistantText(view, later)).toBeVisible();

    await client.waitForTurnIdle(tid);
    const selectedAnchor = await assistantUndoAnchor(
      client,
      tid,
      view,
      selected,
    );
    const laterAnchor = await assistantUndoAnchor(client, tid, view, later);

    const livePreview = await previewUndo(client, tid, selectedAnchor);
    // master undo.spec.ts:181
    assert.equal(livePreview.canRevertFiles, false);

    const laterPreview = await previewUndo(client, tid, laterAnchor);
    assert.ok(
      livePreview.messagesRemoved > laterPreview.messagesRemoved,
      "the selected assistant preview must remove more history than the later assistant preview",
    );

    // master undo.spec.ts:186
    await endTask(client, tid);
    client.disconnect();
    await client.reconnect();
    await client.reloadHistory(tid);
    view = await messageListView(client, tid);
    // master undo.spec.ts:188
    await expect(assistantText(view, selected)).toBeVisible();

    const anchor = await assistantUndoAnchor(client, tid, view, selected);
    const endedPreview = await previewUndo(client, tid, anchor);
    // master undo.spec.ts:195
    assert.equal(endedPreview.canRevertFiles, false);
    await confirmConversationUndo(client, tid, endedPreview);

    // master undo.spec.ts:206
    await expect(assistantText(view, selected)).toHaveCount(0);
    // master undo.spec.ts:207
    await expect(assistantText(view, later)).toHaveCount(0);
    // master undo.spec.ts:208
    await expect(
      view.locator(".message.user-message:not(.pending)", { hasText: prompt }),
    ).toBeVisible();
  },
);

// Pi and Antigravity do not support conversation undo.
harnessTest(
  "refuses a stale undo preview and accepts a fresh scope",
  {
    except: ["pi", "agy"],
    because: "Pi and Antigravity do not support conversation undo.",
  },
  async ({ client, agentType }) => {
    const first = "UNDO_SCOPE_FIRST";
    const selected = "UNDO_SCOPE_SELECTED";
    const later = "UNDO_SCOPE_LATER";
    const tid = await client.createTask(agentType, `reply with "${first}"`);
    const view = await messageListView(client, tid);

    await expect(assistantText(view, first)).toBeVisible();
    await client.waitForTurnIdle(tid);
    client.sendMessage(tid, `reply with "${selected}"`);
    const anchor = await waitForUserHistoryAnchor(client, tid, selected);
    await expect(assistantText(view, selected)).toBeVisible();
    await waitForReplyBoundary(client, tid, view, selected);
    const original = await previewUndo(client, tid, anchor);

    client.sendMessage(tid, `reply with "${later}"`);
    await waitForUserHistoryAnchor(client, tid, later);
    await expect(assistantText(view, later)).toBeVisible();
    await waitForReplyBoundary(client, tid, view, later);
    assert.equal(client.tasks.get(tid)?.undoPending?.kind, "stale");
    await expect(
      view.locator('[aria-label="Undo conversation"]'),
    ).toBeDisabled();

    await assertStaleUndoRefused(client, tid, original);
    const refreshed = await previewUndo(client, tid, anchor);
    await expect(assistantText(view, selected)).toBeVisible();
    await expect(assistantText(view, later)).toBeVisible();

    assert.ok(refreshed.messagesRemoved > original.messagesRemoved);
    if (agentType === "codex") assert.equal(refreshed.messagesRemoved, 2);
    await confirmConversationUndo(client, tid, refreshed);
    await expect(assistantText(view, first)).toBeVisible();
    await expect(assistantText(view, selected)).toHaveCount(0);
    await expect(assistantText(view, later)).toHaveCount(0);
    for (const marker of [selected, later]) {
      await expect(
        view.locator(".message.user-message", { hasText: marker }),
      ).toHaveCount(0);
    }
  },
);

// Claude-only: edit_message is supported only for Claude histories.
harnessTest(
  "undo rejects a preview of a row edited in place",
  { only: ["claude"], because: "Message editing requires Claude history." },
  async ({ client, agentType }) => {
    const prefix = "EDIT_PREFIX";
    const target = "EDIT_TARGET";
    const replacement = "EDIT_REPLACEMENT";
    const tid = await client.createTask(agentType, `reply with "${prefix}"`);
    const view = await messageListView(client, tid);
    await expect(assistantText(view, prefix)).toBeVisible();
    await waitForReplyBoundary(client, tid, view, prefix);

    client.sendMessage(tid, `reply with "${target}"`);
    const anchor = await waitForUserHistoryAnchor(client, tid, target);
    await expect(assistantText(view, target)).toBeVisible();
    await waitForReplyBoundary(client, tid, view, target);
    await endTask(client, tid);
    const original = await previewUndo(client, tid, anchor);

    client.editMessage(tid, anchor, replacement);
    const editedRow = view.locator(".message.user-message", { hasText: replacement });
    await expect(editedRow).toBeVisible();
    assert.equal(client.tasks.get(tid)?.undoPending, undefined);
    await assertStaleUndoRefused(client, tid, original);
    await expect(editedRow).toBeVisible();

    const fresh = await previewUndo(client, tid, anchor);
    assert.equal(fresh.messagesRemoved, original.messagesRemoved);
    assert.notEqual(fresh.scope, original.scope);
    await confirmConversationUndo(client, tid, fresh);
    await expect(editedRow).toHaveCount(0);
    await expect(assistantText(view, prefix)).toBeVisible();
  },
);

// The offline wake requires file-backed conversation undo with auto-resume.
harnessTest(
  "offline undo wakes the task before the client replays history",
  {
    except: ["codex", "pi", "agy", "opencode"],
    because: "Requires file-backed conversation undo with auto-resume.",
  },
  async ({ client, agentType }) => {
    const retained = "OFFLINE_UNDO_RETAINED";
    const reverted = "OFFLINE_UNDO_REVERTED";
    const tid = await client.createTask(agentType, `Please reply with "${retained}"`);
    await client.waitForTurnIdle(tid);
    client.sendMessage(tid, `Please reply with "${reverted}"`);
    await waitForUserHistoryAnchor(client, tid, reverted);
    await client.waitForTurnIdle(tid);
    await endTask(client, tid);
    const anchor = await waitForUserHistoryAnchor(client, tid, reverted);
    const preview = await previewUndo(client, tid, anchor);
    const release = client.holdHistoryReloads(tid);
    try {
      const cursor = client.frames.length;
      const outboundCursor = client.sentFrames.length;
      client.undoTask(tid, preview.anchor, false, true, false, preview.scope);
      await client.waitFor("offline undo reload and wake transition", () => {
        const frames = client.frames.slice(cursor);
        const reload = frames.findIndex(
          (frame) =>
            "type" in frame &&
            frame.type === "task_reload" &&
            frame.tid === tid,
        );
        if (reload === -1) return false;
        return frames
          .slice(reload + 1)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "task_updated" &&
              frame.task.tid === tid &&
              frame.task.alive &&
              frame.task.status === "active",
          );
      });
      assert.ok(
        !client.sentFrames
          .slice(outboundCursor)
          .some(
            (frame) => frame.type === "request_history" && frame.tid === tid,
          ),
        "history remained unsubscribed through the wake",
      );
    } finally {
      release();
    }
  },
);
