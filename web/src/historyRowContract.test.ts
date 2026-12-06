import userReferenceStreams from "./testing/user-reference-streams.json";
import {
  applyTaskControl,
  enqueueHistoryRequest,
  reduceTaskEvent,
  reduceUnconfirmedUserMessage,
  insertOptimisticUserInput,
} from "./taskFrames";
import { describe, expect, it } from "vitest";
import {
  append,
  canonicalReplay,
  reducerStarts,
  replay,
  stampHistoryOperations,
  transcript,
  type HistoryOperation,
} from "./historyWindowTestHelpers";
import {
  rowBoundaryStreams,
  confirmedEchoStream,
  lateClaudeMergeStream,
  unconfirmedStderrStream,
} from "./testing/rowBoundaryStreams";
import type { AgnosticEvent } from "./protocol";
import { makeTaskState, type TaskState } from "./types";

function fullTranscriptAtCut(
  full: TaskState,
  cut: number,
  operations: HistoryOperation[],
) {
  const view = transcript(full, cut);
  const receipts = new Set(
    operations.flatMap((op) => (op.kind === "unconfirmed" ? [op.seq] : [])),
  );
  const outsideReceiptEchoes = new Map(
    operations.flatMap((op) =>
      op.kind === "event" &&
      op.event.type === "item/started" &&
      op.event.item_type === "user_message" &&
      typeof op.refs?.base === "number" &&
      op.refs.base < cut &&
      receipts.has(op.refs.base)
        ? [[op.seq, op.event] as const]
        : [],
    ),
  );
  // Rule B gives an echo with an omitted receipt its own presentation.
  // Keep the row and its origin in the comparison.
  return {
    ...view,
    messages: view.messages.map((row) => {
      const echo =
        row.originSeq === undefined
          ? undefined
          : outsideReceiptEchoes.get(row.originSeq);
      if (!echo) return row;
      return {
        ...row,
        nativeSubmissionUuid: echo.native_submission_uuid,
        correlationId: echo.correlation_id,
        ackState: echo.pending ? 3 : undefined,
        pending: echo.pending || undefined,
        echoPending: undefined,
      };
    }),
  };
}

function contractStarts(operations: HistoryOperation[], resultCloses: boolean) {
  let open = false;
  const starts: number[] = [];
  for (const { kind, event, seq } of operations) {
    if (kind !== "event") continue;
    if ("parent_tool_use_id" in event && event.parent_tool_use_id) continue;
    if (event.type === "item/started") {
      if (!open) starts.push(seq);
      if (event.item_type !== "user_message") open = true;
    } else if (
      event.type === "turn/stop" ||
      (resultCloses && event.type === "turn/result")
    ) {
      open = false;
    }
  }
  return starts;
}

describe.each(rowBoundaryStreams)("$name", (stream) => {
  const { driver, operations, allSplits } = stream;
  const initial = { ...makeTaskState(1), driver };
  const starts = reducerStarts(initial, operations);
  const notifications = operations.filter((op) => {
    if (op.kind !== "event" || op.event.type !== "task/notification")
      return false;
    const { task_id, run_id } = op.event;
    return !operations.some(
      (start) =>
        start.kind === "event" &&
        start.seq < op.seq &&
        start.event.type === "task/started" &&
        start.event.tool_use_id !== undefined &&
        start.event.task_id === task_id &&
        start.event.run_id === run_id,
    );
  });

  it("has exactly the reducer's cuts under the root boundary contract", () => {
    expect(contractStarts(operations, true)).toEqual(starts);
  });

  it.each(starts)(
    "matches full replay, live suffix and Load all at cut %i",
    (start) => {
      const full = replay(initial, operations, 0);
      const window = replay(initial, operations, start);
      expect(transcript(window, start)).toEqual(
        fullTranscriptAtCut(full, start, operations),
      );
      if (stream.userOrigins) {
        const userOrigins = (state: TaskState) =>
          state.messages
            .filter((row) => row.type === "user")
            .map((row) => row.originSeq);
        expect(userOrigins(full)).toEqual(stream.userOrigins);
        expect(userOrigins(window)).toEqual(
          stream.userOrigins.filter((seq) => seq >= start),
        );
      }
      for (const notification of notifications) {
        if (start > notification.seq) continue;
        for (const state of [full, window]) {
          expect(
            state.messages.find((row) => row.seq === notification.seq)?.subtype,
          ).toBe("task_lifecycle");
        }
      }
      expect(canonicalReplay(replay(window, operations, 0), window)).toEqual(
        canonicalReplay(full, initial),
      );

      const afterCut =
        operations.findIndex((op) => op.kind === "event" && op.seq === start) +
        1;
      const splits = allSplits
        ? Array.from(
            { length: operations.length - afterCut + 1 },
            (_, i) => afterCut + i,
          )
        : new Set([afterCut, Math.floor((afterCut + operations.length) / 2)]);
      for (const split of splits) {
        const history = operations.slice(0, split);
        const live = operations.slice(split);
        const fullLive = append(replay(initial, history, 0), live);
        const windowLive = append(replay(initial, history, start), live);
        expect(
          transcript(windowLive, start),
          `history/live split ${split}`,
        ).toEqual(fullTranscriptAtCut(fullLive, start, operations));
      }
    },
  );

  it("matches a fresh window after expanding to an earlier cut", () => {
    const sample =
      operations.length <= 50 || starts.length <= 3
        ? starts
        : [starts[0]!, starts[Math.floor(starts.length / 2)]!, starts.at(-1)!];
    for (const [index, early] of sample.entries()) {
      const fresh = canonicalReplay(
        replay(initial, operations, early),
        initial,
      );
      for (const late of sample.slice(index + 1)) {
        const narrow = replay(initial, operations, late);
        expect(
          canonicalReplay(replay(narrow, operations, early), narrow),
        ).toEqual(fresh);
      }
    }
  });
});

it("detects the stop-only scan missing cuts after Copilot's ID-less idle", () => {
  const { driver, operations } = rowBoundaryStreams.find(
    ({ name }) => name === "Copilot live ID-less idle",
  )!;
  const starts = reducerStarts({ ...makeTaskState(1), driver }, operations);
  expect(contractStarts(operations, false)).not.toEqual(starts);
});

it("keeps stderr rows separate across a persisted unconfirmed envelope", () => {
  const { driver, operations } = unconfirmedStderrStream;
  const initial = { ...makeTaskState(1), driver };
  const full = replay(initial, operations, 0);
  expect(
    full.messages
      .filter((row) => row.subtype === "stderr")
      .map((row) => row.seq),
  ).toEqual([2, 4]);
});

it("includes a grandchild whose launcher is in a visible nested row", () => {
  const events = [
    { type: "item/started", item_type: "tool_use", item_id: "root-launcher" },
    {
      type: "item/started",
      item_type: "tool_use",
      item_id: "child-launcher",
      parent_tool_use_id: "root-launcher",
    },
    {
      type: "item/started",
      item_type: "text",
      item_id: "answer",
      parent_tool_use_id: "child-launcher",
    },
  ] as const;
  const operations = events.map(
    (event, seq): HistoryOperation => ({
      kind: "event",
      event,
      seq,
      ts: seq + 1,
    }),
  );
  const state = replay(makeTaskState(1), operations, 0);
  expect(
    transcript(state, 0).messages.map((row) => row.parentToolUseId),
  ).toEqual([undefined, "root-launcher", "child-launcher"]);
});

it("detects a missing unconfirmed row in the canonical replay comparison", () => {
  const initial = makeTaskState(1);
  const { operations } = unconfirmedStderrStream;
  const full = replay(initial, operations, 0);
  const missing = {
    ...full,
    messages: full.messages.filter((row) => !row.isProvisional),
  };
  expect(canonicalReplay(full, initial)).not.toEqual(
    canonicalReplay(missing, initial),
  );
});

it.each(["stored", "live"])(
  "keeps late task starts attached to pre-window launchers (%s)",
  (delivery) => {
    const events: AgnosticEvent[] = [
      { type: "item/started", item_type: "tool_use", item_id: "launcher" },
      { type: "turn/stop" },
      {
        type: "item/started",
        item_type: "text",
        item_id: "next",
        text: "next",
      },
      {
        type: "task/started",
        task_id: "task",
        run_id: "run",
        tool_use_id: "launcher",
        is_backgrounded: true,
      },
      {
        type: "task/notification",
        task_id: "task",
        run_id: "run",
        status: "completed",
        summary: "finished",
      },
      { type: "turn/stop" },
    ];
    const ops: HistoryOperation[] = stampHistoryOperations(
      events.map((event, seq) => ({
        kind: "event",
        event,
        seq,
        ts: seq + 1,
      })),
    );
    const cut = 2;
    const initial = makeTaskState(1, false);
    const build = (start: number) =>
      delivery === "stored"
        ? replay(initial, ops, start)
        : append(replay(initial, ops.slice(0, 3), start), ops.slice(3));
    const full = build(0);
    expect(
      [...full.blocks.values()].find((b) => b.itemId === "launcher"),
    ).toMatchObject({ nativeTask: { status: "completed" } });
    expect(transcript(build(cut), cut)).toEqual(transcript(full, cut));
  },
);

it("uses the receipt in full replay and starts a fresh echo at the cut", () => {
  const { driver, operations } = confirmedEchoStream;
  const initial = { ...makeTaskState(1), driver };
  const cut = 3;
  const history = operations.slice(0, cut);
  const live = operations.slice(cut);
  const full = append(replay(initial, history, 0), live);
  const window = append(replay(initial, history, cut), live);
  expect(transcript(window, cut)).toEqual(transcript(full, cut));
  const pending = replay(initial, history, 0).messages.at(-1)!;
  expect(pending).toMatchObject({ originSeq: 2, pending: true });
  expect(full.messages.find((row) => row.originSeq === cut)).toMatchObject({
    id: pending.id,
    nativeSubmissionUuid: "native-uuid",
  });
  expect(
    window.messages.find((row) => row.originSeq === cut)?.nativeSubmissionUuid,
  ).toBeUndefined();
});

it("detects a missing in-window unconfirmed row without relying on stderr", () => {
  const { operations } = unconfirmedStderrStream;
  const initial = makeTaskState(1);
  const cut = 1;
  const full = replay(initial, operations, 0);
  const window = replay(initial, operations, cut);
  const missing = {
    ...window,
    messages: window.messages.filter((row) => !row.isProvisional),
  };
  expect(transcript(window, cut)).toEqual(transcript(full, cut));
  expect(transcript(missing, cut)).not.toEqual(transcript(full, cut));
});

it("Load all closes Copilot's historically outstanding nested tools", () => {
  const { driver, operations } = rowBoundaryStreams.find(
    (stream) =>
      stream.name === "Copilot history with an outstanding nested tool",
  )!;
  const initial = { ...makeTaskState(1), driver };
  const lastStart = reducerStarts(initial, operations).at(-1)!;
  const window = replay(initial, operations, lastStart);
  const expanded = replay(window, operations, 0);
  expect(
    expanded.messages.some((row) => row.parentToolUseId === "launcher"),
  ).toBe(true);
  expect(expanded.messages.filter((row) => row.streaming)).toEqual([]);
});

it.each([
  { start: 29, canonicalVisible: true },
  { start: 30, canonicalVisible: false },
])(
  "preserves late Claude merge parity and Load all at cut $start",
  ({ start, canonicalVisible }) => {
    const { driver, operations } = lateClaudeMergeStream;
    const merge = operations
      .map(({ event }) => event)
      .find((event) => event.type === "user_message/merged")!;
    const initial = { ...makeTaskState(1), driver };
    const full = replay(initial, operations, 0);
    const window = replay(initial, operations, start);
    expect(window.messages.some((row) => row.nativeId === merge.uuid)).toBe(
      canonicalVisible,
    );
    expect(transcript(window, start)).toEqual(transcript(full, start));

    const expanded = replay(window, operations, 0);
    expect(canonicalReplay(expanded, window)).toEqual(
      canonicalReplay(full, initial),
    );
    expect(
      expanded.messages.find((row) => row.nativeId === merge.uuid)?.mergedUuids,
    ).toEqual(merge.merged_uuids);
  },
);

interface UserReferenceFrame {
  seq: number;
  base?: number | null;
  merge_base?: number;
  event?: object;
  unconfirmedUserEvent?: object;
  browser_nonce?: string;
  correlation_id?: string;
  native_uuid?: string;
  agent_acked?: boolean;
}

const receiptStreams: {
  name: string;
  driver: string;
  frames: UserReferenceFrame[];
}[] = userReferenceStreams;

it.each(
  receiptStreams.filter(
    ({ frames }) =>
      frames.some(
        (frame) => frame.unconfirmedUserEvent && frame.browser_nonce,
      ) &&
      !frames.some(
        (frame) =>
          (frame.event as AgnosticEvent | undefined)?.type ===
            "user_message/merged" && frame.base === null,
      ),
  ),
)(
  "preserves stored rows and settles only stamped nonces at every cut of $name",
  ({ frames, driver }) => {
    const initial: TaskState = { ...makeTaskState(1), driver };
    const operations = frames.map(
      (frame): HistoryOperation =>
        frame.unconfirmedUserEvent
          ? {
              kind: "unconfirmed",
              seq: frame.seq,
              base: frame.base,
              event: frame.unconfirmedUserEvent as AgnosticEvent,
              browserNonce: frame.browser_nonce,
              correlationId: frame.correlation_id,
              nativeUuid: frame.native_uuid,
              agentAcked: frame.agent_acked,
            }
          : {
              kind: "event",
              seq: frame.seq,
              event: frame.event as AgnosticEvent,
              ts: frame.seq,
              refs:
                frame.base === undefined
                  ? undefined
                  : {
                      base: frame.base,
                      ...(frame.merge_base !== undefined && {
                        mergeBase: frame.merge_base,
                      }),
                    },
            },
    );
    const nonceOf = (op: HistoryOperation) => {
      if (op.kind === "unconfirmed") return op.browserNonce;
      if (
        op.kind === "event" &&
        op.event.type === "item/started" &&
        op.event.item_type === "user_message"
      )
        return op.event.browser_nonce;
      return undefined;
    };
    const nonces = [
      ...new Set(
        operations.map(nonceOf).filter((nonce) => nonce !== undefined),
      ),
    ];
    const initiator = nonces.reduce(
      (task, nonce, index) =>
        insertOptimisticUserInput(task, {
          id: `opt-${index}`,
          nonce,
          content: [{ type: "text", text: nonce }],
        }),
      { ...initial, msgIdCounter: nonces.length },
    );

    const reduce = (task: TaskState, op: HistoryOperation) => {
      if (op.kind === "unconfirmed")
        return reduceUnconfirmedUserMessage(
          task,
          op.event,
          op.browserNonce,
          op.nativeUuid,
          op.agentAcked,
          op.seq,
          op.correlationId,
          op.base,
        );
      if (op.kind === "boundary")
        throw new Error("Unexpected boundary replacement in fixture");
      return reduceTaskEvent(task, op.event, op.seq, op.ts, op.refs);
    };
    const stored = (task: TaskState) =>
      task.messages
        .filter((row) => row.type === "user" && row.ackState !== 4)
        .map(({ id: _id, ...row }) => row);

    for (const cut of new Set([0, ...reducerStarts(initial, operations)])) {
      const selected = operations.filter((op) => op.seq >= cut);
      for (let split = 0; split <= selected.length; split++) {
        const start = (task: TaskState) =>
          applyTaskControl(enqueueHistoryRequest(task, "replace"), {
            type: "task_history_start",
            tid: 1,
            total: split,
            window_start: cut,
            history_length: frames.at(-1)!.seq + 1,
            user_before_window: cut > 0,
          });
        let sender = start(initiator);
        let observer = start(initial);
        const pending = new Set(nonces);
        const compare = (where: string) => {
          const label = `cut ${cut}; split ${split}; ${where}`;
          expect(stored(sender), label).toEqual(stored(observer));
          expect(
            stored(sender).every((row) => row.originSeq! >= cut),
            label,
          ).toBe(true);
          expect(
            sender.messages
              .filter((row) => row.ackState === 4)
              .map((row) => row.nonce),
            label,
          ).toEqual([...pending]);
        };
        for (const [index, op] of selected.entries()) {
          if (index === split) {
            sender = applyTaskControl(sender, {
              type: "task_history_end",
              tid: 1,
            });
            observer = applyTaskControl(observer, {
              type: "task_history_end",
              tid: 1,
            });
            compare("history end");
          }
          sender = reduce(sender, op);
          observer = reduce(observer, op);
          const nonce = nonceOf(op);
          if (nonce !== undefined) pending.delete(nonce);
          compare(`seq ${op.seq}`);
        }
        if (split === selected.length) {
          sender = applyTaskControl(sender, {
            type: "task_history_end",
            tid: 1,
          });
          observer = applyTaskControl(observer, {
            type: "task_history_end",
            tid: 1,
          });
          compare("history end");
        }
      }
    }
  },
);
