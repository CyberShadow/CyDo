import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";
import { endTask } from "../lib/session-lifecycle";
import {
  assistantUndoAnchor,
  confirmConversationUndo,
  previewUndo,
} from "./history-actions";

// Codex excluded: checks the non-Codex JSONL undo path rather than Codex
// native rollback (15d7792c).
// Offline assistant undo uses file-backed conversation history edits.
harnessTest(
  "offline assistant undo retains its prompt",
  {
    except: ["codex", "pi"],
    because:
      "Requires offline JSONL conversation undo, which Codex and Pi lack.",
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
    const view = messageListView(client, tid);
    // master undo.spec.ts:169
    await expect(assistantText(view, selected)).toBeVisible();
    // master undo.spec.ts:170
    client.sendMessage(tid, `Reply exactly with ${later}`);
    // master undo.spec.ts:171
    await expect(assistantText(view, later)).toBeVisible();

    await client.waitForTurnIdle(tid, 540_000);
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
    // master undo.spec.ts:188
    await expect(assistantText(view, selected)).toBeVisible();

    const anchor = await assistantUndoAnchor(client, tid, view, selected);
    const endedPreview = await previewUndo(client, tid, anchor);
    // master undo.spec.ts:195
    assert.equal(endedPreview.canRevertFiles, false);
    await confirmConversationUndo(client, tid, anchor);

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
