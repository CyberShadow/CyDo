import { describe, expect, it } from "vitest";
import {
  append,
  canonicalReplay,
  replay,
  stampHistoryOperations,
  transcript,
  type HistoryOperation,
} from "./historyWindowTestHelpers";
import type { AgnosticEvent } from "./protocol";
import { reduceMessage } from "./sessionReducer";
import { replayStream } from "./testing/replayStreams";
import { reduceTaskEvent } from "./taskFrames";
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

const strictEvents = [
  {
    type: "item/delta",
    item_id: "missing",
    delta_type: "text_delta",
    content: "delta",
  },
  { type: "item/completed", item_id: "missing" },
  { type: "item/result", item_id: "missing", content: "result" },
  { type: "item/denied", item_id: "missing", by: "settingsRule" },
  { type: "item/abandoned", item_id: "missing" },
  { type: "cydo/item_enriched", item_id: "missing", target_tid: 2 },
  { type: "user_message/merged", uuid: "missing", merged_uuids: ["member"] },
  {
    type: "agent/context",
    uuid: "context",
    category: "date",
    kind: "model_context",
    model_text: ["Today"],
    owner: { kind: "message", id: "missing" },
  },
] satisfies AgnosticEvent[];

describe.each([0, 5])("strict references at cut %i", (historyWindowStart) => {
  const state = { ...makeTaskState(1), historyWindowStart };
  it.each(strictEvents)("rejects an absent base for $type", (event) => {
    expect(() => reduceMessage(state, event, 7)).toThrow(
      `Missing history base on ${event.type}`,
    );
  });
  it.each(strictEvents)("rejects a null base for $type", (event) => {
    expect(() =>
      reduceMessage(state, event, 7, undefined, { base: null }),
    ).toThrow(`Null history base on ${event.type}`);
  });
  it.each(strictEvents)(
    "rejects an unresolved inside base for $type",
    (event) => {
      expect(() =>
        reduceMessage(state, event, 7, undefined, { base: 5 }),
      ).toThrow(
        event.type === "user_message/merged"
          ? "History base 5 does not match canonical user message for merge missing origin undefined"
          : event.type === "agent/context"
            ? "Missing context target message:missing"
            : "Missing item missing for history base 5",
      );
    },
  );
});

it("ignores an outside delta even when the visible row reuses its item ID", () => {
  const initial = { ...makeTaskState(1), historyWindowStart: 5 };
  const state = reduceMessage(
    initial,
    {
      type: "item/started",
      item_type: "text",
      item_id: "shared",
      text: "visible",
    },
    5,
  );
  const event = {
    type: "item/delta",
    item_id: "shared",
    delta_type: "text_delta",
    content: "outside",
  } as const;
  expect(reduceMessage(state, event, 7, undefined, { base: 4 })).toEqual(state);
});

it.each([0, 5])(
  "rejects a reference to a different visible start at cut %i",
  (historyWindowStart) => {
    const initial = { ...makeTaskState(1), historyWindowStart };
    const started = reduceMessage(
      initial,
      {
        type: "item/started",
        item_type: "text",
        item_id: "first",
        text: "first",
      },
      5,
    );
    const state = reduceMessage(
      started,
      {
        type: "item/started",
        item_type: "text",
        item_id: "second",
        text: "second",
      },
      6,
    );
    expect(() =>
      reduceMessage(
        state,
        {
          type: "item/delta",
          item_id: "first",
          delta_type: "text_delta",
          content: "delta",
        },
        7,
        undefined,
        { base: 6 },
      ),
    ).toThrow("History base 6 does not match item first origin 5");
  },
);

it.each([
  ["launcher_base", { base: 2, launcherBase: 0 }],
  ["anchor_base", { base: 2, anchorBase: null }],
] as const)("rejects an unexpected %s on a task update", (field, refs) => {
  expect(() =>
    reduceMessage(
      makeTaskState(1),
      { type: "task/updated", task_id: "run", status: "running" },
      3,
      undefined,
      refs,
    ),
  ).toThrow(`Unexpected ${field} on task/updated`);
});

it.each([
  [
    {
      type: "item/delta",
      item_id: "tool",
      delta_type: "text_delta",
      content: "delta",
    },
    5,
  ],
  [{ type: "item/completed", item_id: "tool" }, -1],
  [{ type: "item/permission", item_id: "tool", stage: "asked" }, -1],
  [{ type: "user_message/consumed", uuid: "user", consumed_as: "removed" }, 5],
] as const satisfies readonly (readonly [AgnosticEvent, number])[])(
  "rejects an invalid predecessor in direct reduction",
  (event, base) => {
    const state = reduceMessage(
      makeTaskState(1),
      { type: "item/started", item_type: "tool_use", item_id: "tool" },
      5,
    );
    expect(() => reduceMessage(state, event, 5, undefined, { base })).toThrow(
      "Invalid history base reference (base)",
    );
  },
);

it("validates a task event before skipping its pre-window sequence", () => {
  const state = {
    ...makeTaskState(1),
    historyWindowStart: 6,
    historyLoaded: true,
  };
  expect(() =>
    reduceTaskEvent(
      state,
      { type: "item/completed", item_id: "tool" },
      5,
      undefined,
      { base: 5 },
    ),
  ).toThrow("Invalid history base reference (base)");
  expect(() =>
    reduceTaskEvent(
      state,
      { type: "turn/result", subtype: "success" } as AgnosticEvent,
      5,
      undefined,
      { base: null },
    ),
  ).toThrow("Unexpected base on turn/result");
  expect(
    reduceTaskEvent(
      state,
      { type: "item/completed", item_id: "tool" },
      5,
      undefined,
      { base: 4 },
    ),
  ).toBe(state);
});

it.each(strictEvents)(
  "validates missing and null bases before skipping $type",
  (event) => {
    const state = {
      ...makeTaskState(1),
      historyWindowStart: 5,
      historyLoaded: true,
    };
    expect(() => reduceTaskEvent(state, event, 4)).toThrow(
      `Missing history base on ${event.type}`,
    );
    expect(() =>
      reduceTaskEvent(state, event, 4, undefined, { base: null }),
    ).toThrow(`Null history base on ${event.type}`);
  },
);

it("validates a named setup anchor even when its frame precedes the cut", () => {
  const state = {
    ...makeTaskState(1),
    historyWindowStart: 5,
    historyLoaded: true,
  };
  const event: AgnosticEvent = {
    type: "agent/context",
    uuid: "context",
    category: "date",
    kind: "model_context",
    owner: { kind: "message", id: "owner" },
    setup_anchor: "anchor",
  };
  expect(() =>
    reduceTaskEvent(state, event, 4, undefined, { base: 1 }),
  ).toThrow("Missing history anchor_base on agent/context");
  expect(() =>
    reduceTaskEvent(state, event, 4, undefined, { base: 1, anchorBase: null }),
  ).toThrow("Null history anchor_base on agent/context");
});

it("updates permission only when its base identifies the visible block", () => {
  const state = reduceMessage(
    { ...makeTaskState(1), historyWindowStart: 5 },
    { type: "item/started", item_type: "tool_use", item_id: "tool" },
    5,
  );
  const key = state.itemIdMap.get("tool")!;
  const permission = {
    type: "item/permission",
    item_id: "tool",
    stage: "asked",
  } as const;
  expect(state.blocks.get(key)?.permission).toBeUndefined();

  const updated = reduceMessage(state, permission, 6, undefined, { base: 5 });
  expect(updated.blocks.get(key)?.permission).toBe("asked");
  for (const base of [null, 4]) {
    const skipped = reduceMessage(
      updated,
      { ...permission, stage: "accepted" },
      7,
      undefined,
      { base },
    );
    expect(skipped.blocks.get(key)).toBe(updated.blocks.get(key));
    expect(skipped.blocks.get(key)?.permission).toBe("asked");
  }
});

it("rejects reducer-internal block keys as native item identities", () => {
  const state = reduceMessage(
    makeTaskState(1),
    { type: "item/started", item_type: "tool_use", item_id: "native" },
    0,
  );
  const key = state.itemIdMap.get("native")!;
  expect(key).not.toBe("native");
  const events: AgnosticEvent[] = [
    { type: "item/abandoned", item_id: key },
    { type: "cydo/item_enriched", item_id: key, target_tid: 2 },
    {
      type: "agent/context",
      uuid: "context",
      category: "date",
      kind: "model_context",
      model_text: ["Today"],
      owner: { kind: "tool", id: key },
    },
  ];
  for (const event of events)
    expect(() =>
      reduceMessage(state, event, 1, undefined, { base: 0 }),
    ).toThrow(`Missing item ${key} for history base 0`);
  expect(() =>
    reduceMessage(
      state,
      { type: "task/started", task_id: "task", tool_use_id: key },
      1,
      undefined,
      { base: 0 },
    ),
  ).toThrow(`Missing item ${key} for history base 0`);
});

it("rejects a setup anchor whose inside base does not resolve by identity", () => {
  const state = reduceMessage(
    makeTaskState(1),
    {
      type: "item/started",
      item_type: "user_message",
      item_id: "owner",
      uuid: "owner",
    },
    0,
    undefined,
    { base: null },
  );
  expect(() =>
    reduceMessage(
      state,
      {
        type: "agent/context",
        uuid: "context",
        category: "date",
        kind: "model_context",
        model_text: ["Today"],
        owner: { kind: "message", id: "owner" },
        setup_anchor: "missing",
      },
      1,
      undefined,
      { base: 0, anchorBase: 0 },
    ),
  ).toThrow("Missing context target message:missing");
});

it("prefers the launcher even when only the standalone start is visible", () => {
  const events: HistoryOperation[] = stampHistoryOperations([
    {
      kind: "event",
      seq: 0,
      ts: 1,
      event: {
        type: "item/started",
        item_type: "tool_use",
        item_id: "launcher",
        name: "Agent",
      },
    },
    { kind: "event", seq: 1, ts: 2, event: { type: "turn/stop" } },
    {
      kind: "event",
      seq: 2,
      ts: 3,
      event: { type: "task/started", task_id: "task" },
    },
    {
      kind: "event",
      seq: 3,
      ts: 4,
      event: { type: "task/started", task_id: "task", tool_use_id: "launcher" },
    },
    {
      kind: "event",
      seq: 4,
      ts: 5,
      event: {
        type: "task/notification",
        task_id: "task",
        tool_use_id: "launcher",
        status: "completed",
        summary: "finished",
      },
    },
  ]);
  const initial = makeTaskState(1);
  const full = replay(initial, events, 0);
  const window = replay(initial, events, 2);
  expect(
    [...full.blocks.values()].find((block) => block.itemId === "launcher")
      ?.nativeTask?.status,
  ).toBe("completed");
  for (const state of [full, window]) {
    expect(state.messages.find((row) => row.seq === 2)?.taskState?.status).toBe(
      "running",
    );
    expect(state.messages.some((row) => row.seq === 4)).toBe(false);
  }
  expect(transcript(window, 2)).toEqual(transcript(full, 2));
});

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
  const operations: HistoryOperation[] = stampHistoryOperations(
    events.map((event, seq) => ({
      kind: "event",
      event,
      seq,
      ts: seq + 1,
    })),
  );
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
  const operations: HistoryOperation[] = stampHistoryOperations(
    events.map((event, seq) => ({
      kind: "event",
      event,
      seq,
      ts: seq + 1,
    })),
  );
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
  const operations: HistoryOperation[] = stampHistoryOperations(
    events.map((event, seq) => ({
      kind: "event",
      event,
      seq,
      ts: seq + 1,
    })),
  );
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
  const operations: HistoryOperation[] = stampHistoryOperations(
    events.map((event, seq) => ({
      kind: "event",
      event,
      seq,
      ts: seq + 1,
    })),
  );
  const initial = makeTaskState(1);
  const history = operations.slice(0, 4);
  const live = operations.slice(4);
  const full = append(replay(initial, history, 0), live);
  const window = append(replay(initial, history, 3), live);
  expect(transcript(window, 3)).toEqual(transcript(full, 3));
});

it.each(["replayed", "live"] as const)(
  "keeps the %s notification when the standalone run start is outside the cut",
  (delivery) => {
    const initial = makeTaskState(1);
    const operations: HistoryOperation[] = stampHistoryOperations([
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
    ]);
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
    expect(transcript(window, 1)).toEqual(transcript(full, 1));
    const expanded = replay(window, operations, 0);
    expect(transcript(expanded, 0)).toEqual(transcript(full, 0));
  },
);
