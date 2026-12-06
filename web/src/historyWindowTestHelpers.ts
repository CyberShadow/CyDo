import { beginTaskHistoryReplay } from "./historyReplayReset";
import { reduceMessage, replaceHistoryBoundary } from "./sessionReducer";
import { reduceUnconfirmedUserMessage } from "./taskFrames";
import type { AgnosticEvent } from "./protocol";
import { replayReferenceRecorder } from "./testing/replayReferences";
import type { ReplayOperation } from "./testing/replayStreams";
import type { DisplayMessage, TaskState } from "./types";

export type HistoryOperation =
  | Extract<ReplayOperation, { seq: number }>
  | {
      kind: "unconfirmed";
      seq: number;
      event: AgnosticEvent;
      correlationId: string;
      nativeUuid?: string;
    };

export function stampHistoryOperations(
  operations: HistoryOperation[],
  driver?: string,
) {
  const references = replayReferenceRecorder(driver);
  return operations.map((op): HistoryOperation => {
    if (op.kind === "unconfirmed") {
      references.recordReceipt(op.seq, {
        event: op.event,
        browserNonce: op.correlationId,
        correlationId: op.correlationId,
        nativeUuid: op.nativeUuid,
      });
    } else if (op.kind === "event") {
      return { ...op, refs: references.emit(op.event, op.seq) };
    }
    return op;
  });
}

export function append(state: TaskState, operations: HistoryOperation[]) {
  for (const op of operations) {
    if (op.kind === "event") {
      state = reduceMessage(state, op.event, op.seq, op.ts, op.refs);
    } else if (op.kind === "unconfirmed") {
      state = reduceUnconfirmedUserMessage(
        state,
        op.event,
        op.correlationId,
        op.nativeUuid,
      );
    } else if (op.seq >= state.historyWindowStart) {
      state = replaceHistoryBoundary(state, op.event, op.seq);
    }
  }
  return state;
}

export function replay(
  state: TaskState,
  operations: HistoryOperation[],
  start: number,
) {
  const selected = operations.filter(
    (op) =>
      op.seq >= start ||
      op.event.type === "session/init" ||
      op.event.type === "session/metadata",
  );
  return append(
    beginTaskHistoryReplay(state, {
      type: "task_history_start",
      tid: 1,
      total: selected.filter((op) => op.kind !== "boundary").length,
      window_start: start,
      history_length: operations.at(-1)!.seq + 1,
      user_before_window: start > 0,
    }),
    selected,
  );
}

function firstSeq(message: DisplayMessage) {
  return Array.isArray(message.seq) ? message.seq[0] : message.seq;
}

// Unconfirmed envelopes have a position in the store but no wire seq.
export function unconfirmedPositions(operations: HistoryOperation[]) {
  return new Map(
    operations.flatMap((op) =>
      op.kind === "unconfirmed" ? [[op.correlationId, op.seq] as const] : [],
    ),
  );
}

// Resolve display references using only the selected rows so allocation order
// in the discarded prefix cannot affect the comparison.
export function transcript(
  state: TaskState,
  start: number,
  unconfirmed?: ReadonlyMap<string, number> | "all",
) {
  const included = new Set<DisplayMessage>();
  const children = new Map<string, DisplayMessage[]>();
  for (const row of state.messages) {
    if (row.parentToolUseId) {
      const existing = children.get(row.parentToolUseId);
      if (existing) existing.push(row);
      else children.set(row.parentToolUseId, [row]);
    } else {
      const seq = firstSeq(row);
      const storedPosition =
        row.isProvisional && row.nonce !== undefined && unconfirmed !== "all"
          ? unconfirmed?.get(row.nonce)
          : undefined;
      if (
        (seq ?? storedPosition ?? -1) >= start ||
        (unconfirmed === "all" && row.isProvisional && seq === undefined)
      ) {
        included.add(row);
      }
    }
  }

  const pending = [...included];
  const toolIds = new Set<string>();
  while (pending.length > 0) {
    const row = pending.pop()!;
    for (const key of row.blockIds ?? []) {
      const block = state.blocks.get(key)!;
      if (block.type !== "tool_use" || toolIds.has(block.itemId)) continue;
      toolIds.add(block.itemId);
      for (const child of children.get(block.itemId) ?? []) {
        included.add(child);
        pending.push(child);
      }
    }
  }
  const messages = state.messages.filter((row) => included.has(row));
  const messageIds = new Map(messages.map(({ id }, index) => [id, index]));
  return {
    messages: messages.map(({ id, blockIds, ...message }) => ({
      ...message,
      // A receipt before the cut can add a second copy of the echo's native
      // identity. Compare that identity once in bounded transcript views.
      nativeSubmissionUuid:
        start > 0 && message.nativeSubmissionUuid === message.nativeId
          ? undefined
          : message.nativeSubmissionUuid,
      id: messageIds.get(id),
      blocks: blockIds?.map((key, index) => {
        const block = state.blocks.get(key)!;
        return {
          ...block,
          itemId:
            block.type === "diagnostic" ||
            block.type === "unrecognized" ||
            block.type === "command_output"
              ? index
              : block.itemId,
          enrichment: state.itemEnrichments.get(key),
        };
      }),
    })),
    trackedFiles: [...state.trackedFiles].flatMap(([path, file]) => {
      const edits = file.edits
        .filter((edit) => toolIds.has(edit.toolUseId))
        .map((edit) => ({
          ...edit,
          messageId: messageIds.get(edit.messageId),
        }));
      return edits.length ? [{ path, edits }] : [];
    }),
    sessionInfo: state.sessionInfo,
  };
}

export function reducerStarts(
  initial: TaskState,
  operations: HistoryOperation[],
) {
  let state = initial;
  const starts: number[] = [];
  for (const op of operations) {
    if (
      op.kind === "event" &&
      op.event.type === "item/started" &&
      !op.event.parent_tool_use_id &&
      !state.messages.some(
        (row) =>
          row.type === "assistant" && row.streaming && !row.parentToolUseId,
      )
    )
      starts.push(op.seq);
    state = append(state, [op]);
  }
  return starts;
}

export function canonicalReplay(state: TaskState, before: TaskState) {
  return {
    ...transcript(state, 0, "all"),
    msgIdCounter: state.msgIdCounter - before.msgIdCounter,
    historyWindowStart: state.historyWindowStart,
    historyLength: state.historyLength,
    historyUserBeforeWindow: state.historyUserBeforeWindow,
    replacementEvents: state.replacementEvents,
  };
}
