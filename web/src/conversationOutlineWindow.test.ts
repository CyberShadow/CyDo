import { describe, expect, it } from "vitest";
import { conversationOutline, wholeTaskOutline } from "./conversationOutline";
import { beginTaskHistoryReplay } from "./historyReplayReset";
import type { AgnosticEvent } from "./protocol";
import type { HistoryReferences } from "./frameDispatch";
import { reduceMessage } from "./sessionReducer";
import { makeTaskState, type TaskState } from "./types";

type OutlineEntry = TaskState["outlinePrefix"][number];

function prefixEntry(
  origin: number,
  kind: OutlineEntry["kind"],
  row?: number,
): OutlineEntry {
  return {
    origin,
    kind,
    text: `Entry ${origin}`,
    label_is_preview: false,
    markdown: kind === "agent" || kind === "question",
    steering: false,
    synthetic: false,
    ...(row === undefined ? {} : { row }),
  };
}

function replayStart(
  task: TaskState,
  windowStart: number,
  outline: OutlineEntry[],
) {
  return beginTaskHistoryReplay(task, {
    type: "task_history_start",
    epoch: "test-epoch",
    generation: 1,
    tid: 1,
    total: 25 - windowStart,
    history_length: 25,
    window_start: windowStart,
    user_before_window: windowStart > 0,
    outline,
  });
}

function outline(task: TaskState) {
  return wholeTaskOutline(task.outlinePrefix, conversationOutline(task));
}

const echo: AgnosticEvent = {
  type: "item/started",
  item_type: "user_message",
  item_id: "echo",
  content: [{ type: "text", text: "Canonical prompt" }],
};

describe("windowed conversation overview", () => {
  it.each([
    [echo, { base: null }, true],
    [
      {
        type: "item/started",
        item_type: "text",
        item_id: "reply",
        text: "Reply",
      },
      { rowBase: 24 },
      false,
    ],
  ] as const)(
    "recomputes final on the prefix across the replay seam (%j)",
    (event, refs, final) => {
      const initial = replayStart(makeTaskState(1), 24, [
        prefixEntry(12, "agent", 10),
      ]);
      const task = reduceMessage(initial, event, 24, undefined, refs);
      expect(outline(task).map((entry) => [entry.origin, entry.final])).toEqual(
        [
          [12, final],
          [24, !final],
        ],
      );
    },
  );

  it("uses the same native origin badge on unloaded and loaded user entries", () => {
    const prefix = replayStart(makeTaskState(1), 20, [
      {
        ...prefixEntry(2, "user"),
        markdown: true,
        steering: true,
        synthetic: true,
        native_origin: "peer",
      },
    ]);
    const loaded = reduceMessage(
      makeTaskState(1),
      {
        ...echo,
        is_steering: true,
        is_synthetic: true,
        native_origin: "peer",
      },
      2,
      undefined,
      { base: null },
    );

    const badge = outline(loaded)[0]?.badge;
    expect(badge).toMatchObject({ label: "peer", nativeOrigin: true });
    expect(outline(prefix)[0]?.badge).toEqual(badge);
  });

  it.each<AgnosticEvent>([
    {
      type: "user_message/consumed",
      uuid: "enqueue-42",
      native_uuid: "native-42",
      consumed_as: "steering",
      native_origin: "task-notification",
    },
    {
      type: "user_message/origin",
      uuid: "enqueue-42",
      native_uuid: "native-42",
      native_origin: "task-notification",
    },
  ])("updates the unloaded user badge on $type", (event) => {
    const initial = replayStart(makeTaskState(1), 20, [
      { ...prefixEntry(2, "user"), steering: true },
      { ...prefixEntry(3, "user"), steering: true },
    ]);
    const reduced = reduceMessage(initial, event, 25, undefined, { base: 2 });

    expect(outline(reduced)).toMatchObject([
      { origin: 2, badge: { label: "task notification", nativeOrigin: true } },
      { origin: 3, badge: { label: "steering" } },
    ]);
  });

  it("replaces the prefix on a reset and replaces it again on expansion", () => {
    const initial = replayStart(makeTaskState(1), 20, [
      prefixEntry(5, "user"),
      prefixEntry(16, "agent", 15),
    ]);
    const reset = replayStart(initial, 20, [prefixEntry(13, "user")]);
    expect(outline(reset).map(({ origin }) => origin)).toEqual([13]);
    const expanded = replayStart(reset, 10, [prefixEntry(8, "user")]);
    expect(outline(expanded).map(({ origin }) => origin)).toEqual([8]);
    expect(outline(replayStart(expanded, 0, []))).toEqual([]);
  });

  it.each<{
    name: string;
    event: AgnosticEvent;
    refs: HistoryReferences;
    remaining: number[];
  }>([
    {
      name: "echo",
      event: echo,
      refs: { base: 2 },
      remaining: [3, 5, 6, 8, 24],
    },
    {
      name: "consumed removal",
      event: {
        type: "user_message/consumed",
        uuid: "old",
        consumed_as: "cancelled",
      },
      refs: { base: 2 },
      remaining: [3, 5, 6, 8],
    },
    {
      name: "abandonment",
      event: { type: "item/abandoned", item_id: "discarded" },
      refs: { base: 5 },
      remaining: [2, 3, 6, 8],
    },
  ])(
    "removes the prefix entries named by $name",
    ({ event, refs, remaining }) => {
      const initial = replayStart(makeTaskState(1), 20, [
        prefixEntry(2, "user"),
        prefixEntry(3, "user"),
        prefixEntry(5, "agent", 4),
        prefixEntry(6, "agent", 4),
        prefixEntry(8, "agent", 7),
      ]);
      const apply = (task: TaskState) =>
        reduceMessage(task, event, 24, undefined, refs);
      expect(outline(apply(initial)).map(({ origin }) => origin)).toEqual(
        remaining,
      );

      // The server fold may already have removed the entry before the suffix replays.
      const snapshot = replayStart(
        initial,
        20,
        initial.outlinePrefix.filter(({ origin }) =>
          remaining.includes(origin),
        ),
      );
      expect(outline(apply(snapshot)).map(({ origin }) => origin)).toEqual(
        remaining,
      );
    },
  );

  it.each(["turn/delta", "turn/stop"] as const)(
    "removes every prefix entry on the sidechain row on %s",
    (type) => {
      const initial = replayStart(makeTaskState(1), 20, [
        prefixEntry(5, "agent", 4),
        prefixEntry(6, "question", 4),
        prefixEntry(8, "answer", 4),
        prefixEntry(10, "agent", 9),
        prefixEntry(11, "question", 9),
        prefixEntry(12, "answer", 9),
      ]);
      const apply = (task: TaskState) =>
        reduceMessage(task, { type, is_sidechain: true }, 24, undefined, {
          rowBase: 4,
        });
      const reduced = apply(initial);
      expect(outline(reduced).map(({ origin }) => origin)).toEqual([
        10, 11, 12,
      ]);
      expect(outline(apply(reduced))).toEqual(outline(reduced));
    },
  );
});
