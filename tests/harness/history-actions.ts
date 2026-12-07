import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import type { ProbeView } from "../../web/src/headless/locator";
import { hasHistoryBoundary } from "../../web/src/taskFrames";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";

type Frame = HarnessClient["frames"][number];
export type TaskFrame = Exclude<Frame, { type: string }>;

function isTaskFrame(frame: Frame): frame is TaskFrame {
  return !("type" in frame);
}

export function taskFrames(client: HarnessClient, tid: number, cursor = 0) {
  return client.frames
    .slice(cursor)
    .filter((frame) => "tid" in frame && frame.tid === tid);
}

export function replayPayload(frames: readonly Frame[], after: number) {
  const starts = frames.flatMap((frame, index) =>
    "type" in frame && frame.type === "task_history_start"
      ? [{ frame, index }]
      : [],
  );
  const ends = frames.flatMap((frame, index) =>
    "type" in frame && frame.type === "task_history_end" ? [index] : [],
  );
  assert.ok(
    starts.length <= 1 && ends.length <= 1,
    "one start and end per history replay",
  );
  const [start] = starts;
  const [end] = ends;
  if (end === undefined) return;
  assert.ok(start && after < start.index && start.index < end);
  assert.ok(Number.isSafeInteger(start.frame.total) && start.frame.total >= 0);
  const payload = frames.slice(start.index + 1, end);
  assert.ok(
    payload.every(
      (frame) =>
        !("type" in frame) || frame.type !== "task_history_boundary_replaced",
    ),
    "history replay carries its boundaries inline",
  );
  const events = payload.filter(isTaskFrame);
  assert.deepEqual(
    events.map(({ seq }) => seq),
    Array.from({ length: start.frame.total }, (_, seq) => seq),
    "the complete sequence was delivered between the replay markers",
  );
  return { payload, events, end };
}

export function waitForUserHistoryAnchor(
  client: HarnessClient,
  tid: number,
  marker: string,
) {
  return client.waitFor(`reply boundary for ${marker}`, () => {
    const task = client.tasks.get(tid)!;
    const messages = task.messages.filter(
      (message) =>
        message.type === "user" &&
        !message.isMeta &&
        !message.pending &&
        canonicalUserTextFromDisplayMessage(message).includes(marker),
    );
    assert.ok(messages.length <= 1, `ambiguous user message for ${marker}`);
    const [message] = messages;
    if (!message || message.seq === undefined) return;
    const seqs = Array.isArray(message.seq) ? message.seq : [message.seq];
    assert.equal(new Set(seqs).size, seqs.length);
    const boundaries = seqs.flatMap((seq) => {
      assert.ok(Number.isSafeInteger(seq) && seq >= 0);
      const event = task.replacementEvents.get(seq);
      if (
        (event?.type === "item/started" || event?.type === "turn/stop") &&
        event.history_boundary !== undefined
      )
        return [{ event, boundary: event.history_boundary }];
      return [];
    });
    assert.ok(boundaries.length <= 1, `ambiguous boundary for ${marker}`);
    const [resolved] = boundaries;
    if (!resolved) return;
    const { event, boundary } = resolved;
    assert.ok(
      event.type === "item/started" && event.item_type === "user_message",
    );
    const prompt = event.content
      ?.filter((block) => block.type === "text")
      .map((block) => block.text)
      .join("");
    assert.ok(prompt?.includes(marker), `boundary must belong to ${marker}`);
    assert.ok(boundary.kind === "user" || boundary.kind === "provisional_user");
    // MessageList.tsx:1248–1284 uses the first eligible user row to
    // select the advertised capability for this boundary.
    const firstUserMessage = task.messages.find(
      (row) =>
        row.type === "user" &&
        !row.isMeta &&
        !row.isSynthetic &&
        !row.isSidechain &&
        !row.pending &&
        !row.parentToolUseId,
    );
    const operationKind =
      boundary.kind === "user" && message === firstUserMessage
        ? "first_user"
        : boundary.kind;
    if (!task.historyOperations?.undo[operationKind]) return;
    assert.ok(
      typeof boundary.anchor === "string" && boundary.anchor.trim().length > 0,
    );
    return boundary.anchor;
  });
}

/** A boundary published after you request a preview makes it stale. Settle the
 * last reply before requesting a preview you intend to confirm. */
export async function previewUndo(
  client: HarnessClient,
  tid: number,
  anchor: string,
) {
  await client.waitForHistory();
  const correlationId = crypto.randomUUID();
  const start = client.frames.length;
  const task = client.tasks.get(tid)!;
  const boundary = [...task.replacementEvents.values()]
    .filter(hasHistoryBoundary)
    .find((event) => event.history_boundary.anchor === anchor);
  // Seed the requesting state as useSessionManager.undoPreview does. The
  // normal task reducer handles the response and supplies the menu state.
  client.tasks.set(tid, {
    ...task,
    undoPending: {
      anchor,
      kind: "requesting",
      requestId: correlationId,
      retainsPrompt: boundary?.history_boundary.kind === "agent_turn",
    },
  });
  client.undoTask(tid, anchor, true, false, false, undefined, correlationId);
  const preview = await client.waitForOne("undo preview", () =>
    taskFrames(client, tid, start).filter(
      (frame) => "type" in frame && frame.type === "undo_preview",
    ),
  );
  assert.equal(preview.correlation_id, correlationId);
  const request = await client.waitForOne(
    "correlated undo preview request",
    () =>
      client.sentFrames.filter(
        (frame) =>
          frame.type === "undo_task" &&
          frame.tid === tid &&
          frame.dry_run === true &&
          frame.correlation_id === preview.correlation_id,
      ),
  );
  assert.equal(request.anchor, anchor, "dispatched undo preview anchor");
  const pending = client.tasks.get(tid)?.undoPending;
  assert.ok(
    pending && pending.kind === preview.count_unit,
    "expected undo preview",
  );
  assert.ok(pending.scope);
  assert.equal(pending.scope, preview.scope);
  assert.ok(
    Number.isSafeInteger(pending.messagesRemoved) &&
      pending.messagesRemoved > 0,
  );
  return pending;
}

export async function waitForReplyBoundary(
  client: HarnessClient,
  tid: number,
  view: ProbeView,
  marker: string,
) {
  await client.waitForTurnIdle(tid);
  const wrapper = view
    .locator(".message-wrapper", {
      has: view.locator(".assistant-message", { hasText: marker }),
    })
    .last();
  const id = await wrapper.getAttribute("id");
  return client.waitFor(`undo anchor for ${marker}`, () => {
    const task = client.tasks.get(tid)!;
    const message = task.messages.find((row) => `msg-${row.id}` === id);
    assert.ok(message?.type === "assistant");
    const seqs = Array.isArray(message.seq) ? message.seq : [message.seq];
    const boundaries = seqs
      .map((seq) =>
        seq === undefined ? undefined : task.replacementEvents.get(seq),
      )
      .filter((event) => event !== undefined)
      .filter(hasHistoryBoundary);
    assert.ok(boundaries.length <= 1, `ambiguous undo boundary for ${marker}`);
    const [event] = boundaries;
    if (!event) return;
    assert.equal(event.history_boundary.kind, "agent_turn");
    assert.ok(
      typeof event.history_boundary.anchor === "string" &&
        event.history_boundary.anchor.length > 0,
    );
    return event.history_boundary.anchor;
  });
}

export async function assistantUndoAnchor(
  client: HarnessClient,
  tid: number,
  view: ProbeView,
  marker: string,
) {
  const anchor = await waitForReplyBoundary(client, tid, view, marker);
  await client.waitFor(`undo capability for ${marker}`, () =>
    client.tasks.get(tid)?.historyOperations?.undo.agent_turn,
  );
  return anchor;
}

export async function assertStaleUndoRefused(
  client: HarnessClient,
  tid: number,
  preview: Awaited<ReturnType<typeof previewUndo>>,
) {
  const cursor = client.frames.length;
  const refusal = client.expectServerError(
    tid,
    "The conversation changed since Undo was opened. Open Undo again to review what will be removed.",
  );
  client.undoTask(tid, preview.anchor, false, true, false, preview.scope);
  await refusal;
  const frames = taskFrames(client, tid, cursor);
  assert.equal(
    frames.filter((frame) => "type" in frame && frame.type === "error").length,
    1,
  );
  assert.ok(
    !frames.some((frame) => "type" in frame && frame.type === "task_reload"),
  );
  assert.ok(
    ![...client.tasks.values()].some(
      (task) => task.relationType === "undo-backup",
    ),
  );
}

export async function confirmConversationUndo(
  client: HarnessClient,
  tid: number,
  preview: Awaited<ReturnType<typeof previewUndo>>,
) {
  await client.waitForHistory();
  const confirmation = client.frames.length;
  client.undoTask(tid, preview.anchor, false, true, false, preview.scope);
  return client.waitFor("history replay after undo confirmation", () => {
    const frames = taskFrames(client, tid, confirmation);
    const reloads = frames.flatMap((frame, index) =>
      "type" in frame && frame.type === "task_reload" ? [index] : [],
    );
    assert.ok(reloads.length <= 1, "one reload for the undo confirmation");
    const [reload] = reloads;
    if (reload === undefined) return;
    return replayPayload(frames, reload);
  });
}
