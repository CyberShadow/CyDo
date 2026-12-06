import { describe, expect, it } from "vitest";
import {
  append,
  canonicalReplay,
  reducerStarts,
  replay,
  stampHistoryOperations,
  transcript,
  unconfirmedPositions,
  type HistoryOperation,
} from "./historyWindowTestHelpers";
import {
  rowBoundaryStreams,
  confirmedEchoStream,
  lateClaudeMergeStream,
  unconfirmedStderrStream,
} from "./testing/rowBoundaryStreams";
import type { AgnosticEvent } from "./protocol";
import { makeTaskState } from "./types";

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
  const positions = unconfirmedPositions(operations);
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
      expect(transcript(window, start, positions)).toEqual(
        transcript(full, start, positions),
      );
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
          transcript(windowLive, start, positions),
          `history/live split ${split}`,
        ).toEqual(transcript(fullLive, start, positions));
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

it("keeps the nonce when the native echo at the cut is reduced live", () => {
  const { driver, operations } = confirmedEchoStream;
  const initial = { ...makeTaskState(1), driver };
  const cut = 3;
  const history = operations.slice(0, cut);
  const live = operations.slice(cut);
  const full = append(replay(initial, history, 0), live);
  const window = append(replay(initial, history, cut), live);
  expect(transcript(window, cut)).toEqual(transcript(full, cut));
});

it("detects a missing in-window unconfirmed row without relying on stderr", () => {
  const { operations } = unconfirmedStderrStream;
  const positions = unconfirmedPositions(operations);
  const initial = makeTaskState(1);
  const cut = 1;
  const full = replay(initial, operations, 0);
  const window = replay(initial, operations, cut);
  const missing = {
    ...window,
    messages: window.messages.filter((row) => !row.isProvisional),
  };
  expect(transcript(window, cut, positions)).toEqual(
    transcript(full, cut, positions),
  );
  expect(transcript(missing, cut, positions)).not.toEqual(
    transcript(full, cut, positions),
  );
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
