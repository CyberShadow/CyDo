import { describe, expect, it } from "vitest";
import type { HistoryReferences } from "./frameDispatch";
import { historyReferenceTargets } from "./historyReferenceTargets";
import type { AgnosticEvent } from "./protocol";
import { reduceMessage } from "./sessionReducer";
import { reduceUnconfirmedUserMessage } from "./taskFrames";
import { makeTaskState, type TaskState } from "./types";

const event = (fields: object) => fields as AgnosticEvent;
const initial = () => ({ ...makeTaskState(1), historyWindowStart: 5 });
const apply = (
  state: TaskState,
  target: AgnosticEvent,
  seq: number,
  refs?: HistoryReferences,
) => reduceMessage(state, target, seq, undefined, refs);
const tool = event({
  type: "item/started",
  item_type: "tool_use",
  item_id: "tool",
});
const text = event({ ...tool, item_type: "text" });
const run = { task_id: "task", run_id: "run" };
const start = event({ type: "task/started", ...run, tool_use_id: "tool" });
const notification = event({
  type: "task/notification",
  ...run,
  status: "completed",
});
const update = event({ type: "task/updated", ...run, is_backgrounded: true });
const toolContext = event({
  type: "agent/context",
  owner: { kind: "tool", id: "tool" },
});
const notice = event({
  type: "agent/notice",
  uuid: "notice",
  subject: "Notice",
  body: "",
});
const context = event({
  type: "agent/context",
  owner: { kind: "message", id: "notice" },
  kind: "model_context",
});
const anchor = event({
  ...context,
  setup_anchor: "notice",
  owner: { kind: "message", id: "before" },
});

interface Case {
  name: string;
  event: AgnosticEvent;
  good: (state: TaskState) => TaskState;
  wrong: (state: TaskState) => TaskState;
  field?: "base" | "launcherBase" | "anchorBase";
  other?: HistoryReferences;
  outsideAddsRow?: boolean;
  nullAddsRow?: boolean;
}

const toolAtOrigin = (state: TaskState) =>
  apply(state, tool, 5, { rowBase: 5 });
const textAtOrigin = (state: TaskState) =>
  apply(state, text, 5, { rowBase: 5 });
const launch = (state: TaskState) =>
  apply(toolAtOrigin(state), start, 6, { base: 5 });
const standalone = (state: TaskState) => apply(state, start, 5, { base: null });
const noticeAtOrigin = (state: TaskState) =>
  apply(state, notice, 5, { rowBase: null });

const kinds: Case[] = [
  ...["delta", "completed", "result", "denied", "abandoned", "permission"].map(
    (kind) => ({
      name: `item/${kind}`,
      event: event({
        type: `item/${kind}`,
        item_id: "tool",
        content: kind === "delta" ? "delta" : [],
        stage: "asked",
      }),
      good: toolAtOrigin,
      wrong: noticeAtOrigin,
    }),
  ),
  {
    name: "enrichment",
    event: event({
      type: "cydo/item_enriched",
      item_id: "tool",
      target_tid: 2,
    }),
    good: toolAtOrigin,
    wrong: textAtOrigin,
  },
  {
    name: "task launcher start",
    event: start,
    good: toolAtOrigin,
    wrong: textAtOrigin,
    nullAddsRow: true,
  },
  {
    name: "notification standalone",
    event: notification,
    good: standalone,
    wrong: launch,
    other: { launcherBase: null },
    outsideAddsRow: true,
    nullAddsRow: true,
  },
  {
    name: "notification launcher",
    event: notification,
    good: launch,
    wrong: standalone,
    field: "launcherBase",
    other: { base: null },
    nullAddsRow: true,
  },
  {
    name: "update standalone",
    event: event({ ...update, status: "completed" }),
    good: standalone,
    wrong: textAtOrigin,
  },
  { name: "update launcher", event: update, good: launch, wrong: textAtOrigin },
  {
    name: "tool context",
    event: toolContext,
    good: toolAtOrigin,
    wrong: textAtOrigin,
  },
  {
    name: "message context",
    event: context,
    good: noticeAtOrigin,
    wrong: toolAtOrigin,
  },
  {
    name: "context anchor",
    event: anchor,
    good: noticeAtOrigin,
    wrong: textAtOrigin,
    field: "anchorBase",
    other: { base: 4 },
  },
];

describe.each(kinds)("$name history target", (test) => {
  const field = test.field ?? "base";
  const wireField = {
    base: "base",
    launcherBase: "launcher_base",
    anchorBase: "anchor_base",
  }[field] as "base" | "launcher_base" | "anchor_base";
  const target = historyReferenceTargets(test.event)[wireField]!;
  const reduce = (state: TaskState, base: number | null) =>
    apply(state, test.event, 9, { ...test.other, [field]: base });
  it("applies with a valid origin", () => {
    const before = test.good(initial());
    const after = reduce(before, 5);
    expect([after.messages, after.blocks, after.itemEnrichments]).not.toEqual([
      before.messages,
      before.blocks,
      before.itemEnrichments,
    ]);
  });
  it("rejects a wrong kind", () => {
    expect(() => reduce(test.wrong(initial()), 5)).toThrow();
  });
  it("rejects a missing origin", () => {
    expect(() => reduce(initial(), 5)).toThrow();
  });
  it("projects a pre-cut target", () => {
    expect(reduce(initial(), 4).messages).toHaveLength(
      test.outsideAddsRow ? 1 : 0,
    );
  });
  it("applies the target's null rule", () => {
    if (target.nullable)
      expect(reduce(initial(), null).messages).toHaveLength(
        test.nullAddsRow ? 1 : 0,
      );
    else expect(() => reduce(initial(), null)).toThrow(/Null history/);
  });
});

it("rejects the old origin of an abandoned and restarted block", () => {
  let state = toolAtOrigin(initial());
  state = apply(state, event({ type: "item/abandoned", item_id: "tool" }), 6, {
    base: 5,
  });
  state = apply(state, tool, 7, { rowBase: 7 });
  expect(() =>
    apply(state, event({ type: "item/completed", item_id: "tool" }), 8, {
      base: 5,
    }),
  ).toThrow(/History base/);
});

it.each([
  ["standalone", standalone],
  ["launcher-backed", launch],
] as const)("ignores a null update for a visible %s run", (_, setup) => {
  const state = setup(initial());
  expect(apply(state, update, 8, { base: null })).toBe(state);
});

it("keeps an immutable standalone origin and validates a backgrounding-only update", () => {
  const state = standalone(initial());
  expect(apply(state, update, 6, { base: 5 })).toBe(state);
  expect(
    apply(state, event({ ...update, is_backgrounded: false, extras: {} }), 7, {
      base: 5,
    }),
  ).toBe(state);
});

const user = (uuid: string, fields: object = {}) =>
  event({
    type: "item/started",
    item_type: "user_message",
    item_id: uuid,
    uuid,
    ...fields,
  });
const member = user("member");
const receipt = (
  state: TaskState,
  seq: number,
  base: number | null,
  nonce = "member",
) =>
  reduceUnconfirmedUserMessage(
    state,
    member,
    nonce,
    undefined,
    true,
    seq,
    undefined,
    base,
  );

const userCases: Case[] = [
  {
    name: "echo",
    event: member,
    good: (state) => receipt(state, 5, null),
    wrong: toolAtOrigin,
    outsideAddsRow: true,
    nullAddsRow: true,
  },
  ...["cancelled", "removed", "steering", "turn_start"].map((kind) => ({
    name: `${kind} consumption`,
    event: event({
      type: "user_message/consumed",
      uuid: kind === "turn_start" ? "enqueue-1" : "member",
      native_uuid: "confirmed",
      consumed_as: kind,
    }),
    good: (state: TaskState) =>
      apply(
        state,
        user(kind === "turn_start" ? "enqueue-1" : "member", { pending: true }),
        5,
      ),
    wrong: toolAtOrigin,
  })),
];

describe.each(userCases)("$name user history target", (test) => {
  const reduce = (state: TaskState, base: number | null) =>
    apply(state, test.event, 9, { base });
  it("applies with a valid origin", () => {
    const before = test.good(initial());
    const after = reduce(before, 5);
    expect(after.messages).not.toEqual(before.messages);
  });
  it("rejects a wrong kind and missing origin", () => {
    expect(() => reduce(test.wrong(initial()), 5)).toThrow();
    expect(() => reduce(initial(), 5)).toThrow();
  });
  it("projects a pre-cut origin", () => {
    expect(reduce(initial(), 4).messages).toHaveLength(
      test.outsideAddsRow ? 1 : 0,
    );
  });
  it("applies the target's null rule", () => {
    if (historyReferenceTargets(test.event).base?.nullable)
      expect(reduce(initial(), null).messages).toHaveLength(
        test.nullAddsRow ? 1 : 0,
      );
    else expect(() => reduce(initial(), null)).toThrow(/Null history/);
  });
});

it("validates receipt identity and root scope", () => {
  const stored = receipt(initial(), 5, null);
  expect(
    reduceUnconfirmedUserMessage(
      stored,
      member,
      undefined,
      undefined,
      true,
      7,
      undefined,
      undefined,
    ),
  ).toBe(stored);
  const root = apply(initial(), user("canonical"), 5, { base: null });
  for (const state of [root, toolAtOrigin(initial()), initial()])
    expect(() => receipt(state, 7, 5, "different")).toThrow(/receipt user row/);

  const matchByNativeUuid = (state: TaskState) =>
    reduceUnconfirmedUserMessage(
      state,
      member,
      undefined,
      "canonical",
      true,
      7,
      undefined,
      5,
    );
  expect(matchByNativeUuid(root).messages).toBe(root.messages);
  for (const scope of [
    { parent_tool_use_id: "tool" },
    { is_sidechain: true },
  ]) {
    const nonRoot = apply(initial(), user("canonical", scope), 5, {
      base: null,
    });
    expect(() => matchByNativeUuid(nonRoot)).toThrow(/receipt user row/);
  }
  expect(receipt(initial(), 7, 4).messages).toEqual([]);
});

it.each(["cancelled", "turn_start"])(
  "rejects a second reference to a %s user entity",
  (kind) => {
    const enqueue = kind === "turn_start";
    const uuid = enqueue ? "enqueue-1" : "member";
    let state = enqueue
      ? apply(initial(), user(uuid, { pending: true }), 5)
      : receipt(initial(), 5, null);
    state = apply(
      state,
      event({
        type: "user_message/consumed",
        uuid,
        native_uuid: "native",
        correlation_id: "member",
        consumed_as: kind,
      }),
      6,
      { base: 5 },
    );
    expect(state.messages).toEqual([]);
    expect(() => receipt(state, 8, 5, "new")).toThrow(/receipt user row/);
  },
);

it.each(["base", "anchorBase"] as const)(
  "uses the stamped context origin for repeated identities in %s",
  (field) => {
    const initial = makeTaskState(1);
    let state = apply(initial, notice, 0, { rowBase: null });
    state = apply(state, notice, 1, { rowBase: null });
    state = apply(state, event({ ...notice, uuid: "owner" }), 2, {
      rowBase: null,
    });
    const dependent =
      field === "base"
        ? context
        : event({
            ...context,
            owner: { kind: "message", id: "owner" },
            setup_anchor: "notice",
          });
    const good = field === "base" ? { base: 1 } : { base: 2, anchorBase: 1 };
    const property = field === "base" ? "contextRecords" : "setupContext";
    for (const index of [0, 1]) {
      const next = apply(state, dependent, 3, { ...good, [field]: index });
      expect(next.messages[index]?.[property]).toEqual([dependent]);
      expect(next.messages[1 - index]?.[property]).toBeUndefined();
    }
  },
);
