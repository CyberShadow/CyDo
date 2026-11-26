import { describe, expect, it } from "vitest";
import {
  append,
  canonicalReplay,
  replay,
  transcript,
  type HistoryOperation,
} from "./historyWindowTestHelpers";
import type { AgnosticEvent } from "./protocol";
import { reduceMessage } from "./sessionReducer";
import { replayStream } from "./testing/replayStreams";
import { makeTaskState } from "./types";

type Driver = Parameters<typeof replayStream>[0];

function historyFixture(driver: Driver, seed: number) {
  const operations: HistoryOperation[] = [];
  for (const op of replayStream(driver, seed, { windowed: true })) {
    if (op.kind !== "event" && op.kind !== "boundary") continue;
    if (op.event.type === "item/started" && op.event.item_id === "turn-3-user")
      break;
    operations.push(op);
  }
  const liveStart = operations.findIndex(
    (op) =>
      op.kind === "boundary" &&
      op.event.history_boundary?.anchor === "turn-0-user-replaced",
  );
  expect(liveStart).toBeGreaterThan(0);
  return {
    history: operations.slice(0, liveStart),
    live: operations.slice(liveStart),
  };
}

describe.each(["claude", "codex"] as const)("%s history window", (driver) => {
  describe.each([0, 42, 673])("seed %i", (seed) => {
    const { history, live } = historyFixture(driver, seed);
    const completed = [...history, ...live];
    const [wide, middle, narrow] = [0, 1, 2].map(
      (turn) =>
        history.find(
          (op) =>
            op.event.type === "item/started" &&
            op.event.item_id === `turn-${turn}-user`,
        )!.seq,
    );
    const initial = { ...makeTaskState(1), driver };

    it("rebuilds a larger window from an existing smaller window", () => {
      const smaller = replay(initial, completed, narrow!);
      expect(
        canonicalReplay(replay(smaller, completed, wide!), smaller),
      ).toEqual(canonicalReplay(replay(initial, completed, wide!), initial));
    });

    it("restores the full transcript and late updates when loading all", () => {
      const smaller = replay(initial, completed, narrow!);
      const full = replay(smaller, completed, 0);
      expect(canonicalReplay(full, smaller)).toEqual(
        canonicalReplay(replay(initial, completed, 0), initial),
      );
      const backgroundTool = [...full.blocks.values()].find(
        (block) => block.itemId === "background-tool",
      );
      expect(backgroundTool).toMatchObject({
        output: "late output",
        completed: true,
        result: { content: "late result" },
      });
      const launcher = [...full.blocks.values()].find(
        (block) => block.itemId === "background-task",
      );
      expect(launcher?.nativeTask).toMatchObject({
        status: "completed",
        summary: "Background work finished",
      });
    });

    it("accepts live updates for pre-window items and preserves visible rows", () => {
      const window = append(replay(initial, history, middle!), live);
      const full = append(replay(initial, history, 0), live);
      expect(
        window.messages.some(
          (message) =>
            message.subtype === "task_lifecycle" &&
            (message.rawSource as { task_id?: string }).task_id ===
              "background-task",
        ),
      ).toBe(false);
      expect(transcript(window, middle!)).toEqual(transcript(full, middle!));
      expect(window.replacementEvents.get(narrow!)).toMatchObject({
        history_boundary: { anchor: "turn-2-user-replaced" },
      });
      expect(window.replacementEvents.has(wide!)).toBe(false);
    });
  });
});

it.each([
  [
    { type: "item/abandoned", item_id: "missing" },
    "Cannot abandon unknown item",
  ],
  [
    { type: "cydo/item_enriched", item_id: "missing", target_tid: 2 },
    "Cannot enrich unknown or non-tool item",
  ],
] satisfies [AgnosticEvent, string][])(
  "only drops an unknown $type from a windowed replay",
  (event, error) => {
    const full = makeTaskState(1);
    const window = { ...full, historyWindowStart: 5 };
    expect(() => reduceMessage(full, event, 6)).toThrow(error);
    expect(reduceMessage(window, event, 6)).toEqual(window);
  },
);

it("keeps root turns equivalent when a nested turn is open at a root stop", () => {
  const events: AgnosticEvent[] = [
    { type: "item/started", item_type: "tool_use", item_id: "launcher" },
    {
      type: "item/started",
      item_type: "text",
      item_id: "nested-first",
      parent_tool_use_id: "launcher",
    },
    { type: "turn/stop" },
    {
      type: "item/started",
      item_type: "user_message",
      item_id: "second-user",
      content: [{ type: "text", text: "second turn" }],
    },
    {
      type: "item/started",
      item_type: "text",
      item_id: "root-second",
      text: "root reply",
    },
    { type: "turn/stop", parent_tool_use_id: "launcher" },
    { type: "turn/stop" },
  ];
  const operations: HistoryOperation[] = events.map((event, seq) => ({
    kind: "event",
    event,
    seq,
    ts: seq + 1,
  }));
  const initial = makeTaskState(1, false);
  const full = replay(initial, operations, 0);
  const window = replay(initial, operations, 3);
  const loadedAll = replay(window, operations, 0);
  expect(transcript(loadedAll, 3)).toEqual(transcript(full, 3));
  expect(transcript(loadedAll, 3)).toEqual(transcript(window, 3));
});

it("keeps Copilot's next reply separate after scoped tool-completion stops", () => {
  const events: AgnosticEvent[] = [
    { type: "item/started", item_type: "tool_use", item_id: "parent" },
    {
      type: "item/started",
      item_type: "tool_use",
      item_id: "child",
      parent_tool_use_id: "parent",
    },
    { type: "item/completed", item_id: "child" },
    {
      type: "item/result",
      item_id: "child",
      content: [{ type: "text", text: "child result" }],
    },
    { type: "turn/stop", parent_tool_use_id: "parent" },
    { type: "turn/stop" },
    {
      type: "item/started",
      item_type: "user_message",
      item_id: "next-user",
      content: [{ type: "text", text: "next user" }],
    },
    {
      type: "item/started",
      item_type: "text",
      item_id: "next-reply",
      text: "next reply",
    },
    { type: "item/completed", item_id: "next-reply", text: "next reply" },
    { type: "turn/stop", uuid: "next-turn" },
  ];
  const operations: HistoryOperation[] = events.map((event, seq) => ({
    kind: "event",
    event,
    seq,
    ts: seq + 1,
  }));
  const initial = { ...makeTaskState(1), driver: "copilot" as const };
  const cutoff = 6;
  const history = operations.slice(0, cutoff + 1);
  const live = operations.slice(cutoff + 1);
  const full = append(replay(initial, history, 0), live);
  const window = append(replay(initial, history, cutoff), live);
  expect(transcript(full, cutoff)).toEqual(transcript(window, cutoff));
});

it("keeps a root turn delta on the visible root row while an older subagent is streaming", () => {
  const events: AgnosticEvent[] = [
    { type: "item/started", item_type: "tool_use", item_id: "launcher" },
    { type: "turn/stop", uuid: "first-root" },
    { type: "item/started", item_type: "text", item_id: "next-root" },
    {
      type: "item/started",
      item_type: "text",
      item_id: "older-subagent",
      parent_tool_use_id: "launcher",
    },
    { type: "turn/delta", uuid: "next-root-uuid", model: "root-model" },
    { type: "turn/stop" },
    { type: "turn/stop", parent_tool_use_id: "launcher" },
  ];
  const operations: HistoryOperation[] = events.map((event, seq) => ({
    kind: "event",
    event,
    seq,
    ts: seq + 1,
  }));
  const initial = makeTaskState(1);
  const history = operations.slice(0, 4);
  const live = operations.slice(4);
  const full = append(replay(initial, history, 0), live);
  const window = append(replay(initial, history, 2), live);
  expect(transcript(window, 2)).toEqual(transcript(full, 2));
  expect(
    window.messages.find((message) => !message.parentToolUseId)?.uuid,
  ).toBe("next-root-uuid");
});

it("keeps a root diagnostic reachable when its older subagent is outside the window", () => {
  const events: AgnosticEvent[] = [
    { type: "item/started", item_type: "tool_use", item_id: "launcher" },
    {
      type: "item/started",
      item_type: "text",
      item_id: "older-subagent",
      parent_tool_use_id: "launcher",
    },
    { type: "turn/stop", uuid: "first-root" },
    {
      type: "item/started",
      item_type: "user_message",
      item_id: "next-user",
      content: [{ type: "text", text: "next user" }],
    },
    { type: "agent/unrecognized", reason: "unrecognized top-level output" },
    { type: "item/started", item_type: "text", item_id: "next-root" },
    { type: "turn/stop" },
    { type: "turn/stop", parent_tool_use_id: "launcher" },
  ];
  const operations: HistoryOperation[] = events.map((event, seq) => ({
    kind: "event",
    event,
    seq,
    ts: seq + 1,
  }));
  const initial = makeTaskState(1);
  const history = operations.slice(0, 4);
  const live = operations.slice(4);
  const full = append(replay(initial, history, 0), live);
  const window = append(replay(initial, history, 3), live);
  expect(transcript(window, 3)).toEqual(transcript(full, 3));
});

it.each(["replayed", "live"] as const)(
  "shows the %s notification again after loading the standalone run start",
  (delivery) => {
    const initial = makeTaskState(1);
    const operations: HistoryOperation[] = [
      {
        kind: "event",
        seq: 0,
        ts: 1,
        event: {
          type: "task/started",
          task_id: "run",
          run_id: "1",
          description: "Background run",
        },
      },
      {
        kind: "event",
        seq: 1,
        ts: 2,
        event: {
          type: "item/started",
          item_type: "user_message",
          item_id: "next",
          text: "Next turn",
        },
      },
      {
        kind: "event",
        seq: 2,
        ts: 3,
        event: {
          type: "task/notification",
          task_id: "run",
          run_id: "1",
          status: "completed",
          summary: "Background run completed",
        },
      },
    ];
    const reduce = (start: number) =>
      delivery === "live"
        ? append(
            replay(initial, operations.slice(0, -1), start),
            operations.slice(-1),
          )
        : replay(initial, operations, start);
    const full = reduce(0);
    const window = reduce(1);
    expect(full.messages.find((row) => row.seq === 2)?.subtype).toBe(
      "task_lifecycle",
    );
    expect(window.messages.some((row) => row.seq === 2)).toBe(false);
    const expanded = replay(window, operations, 0);
    expect(transcript(expanded, 0)).toEqual(transcript(full, 0));
  },
);
