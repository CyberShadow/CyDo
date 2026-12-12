import { fixtureEventStream } from "./testing/isolatedEventFixtures";
import { describe, expect, it } from "vitest";
import {
  reduceMessage,
  reduceMessageIn,
  replaceHistoryBoundary,
  replaceHistoryBoundaryIn,
} from "./sessionReducer";
import { deepFreeze } from "./testing/deepFreeze";
import { receiptAndCancellation } from "./test-support/receiptCopyWorkload";
import {
  replayInitialState,
  replayStream,
  type ReplayOperation,
} from "./testing/replayStreams";
import { makeTaskState, type TaskState } from "./types";
import {
  applyTaskControl,
  reduceTaskEventIn,
  reduceUnconfirmedUserMessageIn,
} from "./taskFrames";
import { WriteBatch } from "./writeBatch";

type Driver = Parameters<typeof replayStream>[0];

function apply(state: TaskState, op: ReplayOperation, batch?: WriteBatch) {
  switch (op.kind) {
    case "event":
      return batch
        ? reduceMessageIn(batch, state, op.event, op.seq, op.ts, op.refs)
        : reduceMessage(state, op.event, op.seq, op.ts, op.refs);
    case "boundary":
      return batch
        ? replaceHistoryBoundaryIn(batch, state, op.event, op.seq)
        : replaceHistoryBoundary(state, op.event, op.seq);
    case "reject":
      return applyTaskControl(state, {
        type: "cydo/submission_rejected",
        correlation_id: op.nonce,
        kind: "validation",
        reason: "Invalid submission",
      });
  }
}

function prefix(driver: Driver, seed: number, count: number) {
  const stream = replayStream(driver, seed);
  return Array.from(
    { length: count },
    () => stream.next().value as ReplayOperation,
  );
}

function serialize(state: TaskState) {
  return JSON.stringify(state, (_key, value: unknown) =>
    value instanceof Map ? [...value] : value,
  );
}

function checkStateInvariants(state: TaskState, context: string) {
  expect(state.streamingMessageCount, context).toBe(
    state.messages.filter(
      (message) => message.type === "assistant" && message.streaming === true,
    ).length,
  );
  if (!state.mayHaveEchoPending) {
    expect(
      state.messages.some((message) => message.echoPending),
      `${context}: echoPending message with a cleared flag`,
    ).toBe(false);
  }

  const expectedPaths = new Map<string, Map<string, true>>();
  for (const [path, file] of state.trackedFiles) {
    for (const { toolUseId } of file.edits) {
      const paths = expectedPaths.get(toolUseId) ?? new Map<string, true>();
      paths.set(path, true);
      expectedPaths.set(toolUseId, paths);
    }
  }

  expect(
    state.trackedEditPathsByToolUseId,
    `${context}: tracked edit index`,
  ).toEqual(expectedPaths);
}

function checkSeqOwnership(state: TaskState, operation: number) {
  const owners = new Map<number, number>();
  for (const [index, message] of state.messages.entries()) {
    if (message.seq === undefined) continue;
    const seqs = Array.isArray(message.seq) ? message.seq : [message.seq];
    for (const seq of seqs) {
      const owner = owners.get(seq);
      if (owner !== undefined && owner !== index) {
        throw new Error(
          `After operation ${operation}, seq ${seq} belongs to messages at indices ${owner} and ${index}`,
        );
      }
      owners.set(seq, index);
    }
  }
}

function checkIdentity(
  before: unknown,
  reference: unknown,
  actual: unknown,
  path: string,
): void {
  if (typeof before !== "object" || before === null) return;

  const kept = reference === before;
  const actualKept = actual === before;
  if (kept !== actualKept) expect(actualKept, path).toBe(kept);
  if (kept) return;

  if (
    before instanceof Map &&
    reference instanceof Map &&
    actual instanceof Map
  ) {
    expect([...actual.keys()], path).toEqual([...reference.keys()]);
    for (const key of before.keys() as MapIterator<unknown>) {
      if (reference.has(key)) {
        checkIdentity(
          before.get(key),
          reference.get(key),
          actual.get(key),
          `${path}[${String(key)}]`,
        );
      }
    }
  } else if (
    reference !== null &&
    typeof reference === "object" &&
    actual !== null &&
    typeof actual === "object"
  ) {
    const previous = before as Record<string, unknown>;
    const next = actual as Record<string, unknown>;
    const expected = reference as Record<string, unknown>;
    for (const key of Object.keys(previous)) {
      if (key === "messages" && path === "state") continue;
      checkIdentity(previous[key], expected[key], next[key], `${path}.${key}`);
    }
  }
}

function checkStateIdentity(
  before: TaskState,
  reference: TaskState,
  actual: TaskState,
) {
  checkIdentity(before, reference, actual, "state");
  expect(actual.messages === before.messages, "state.messages").toBe(
    reference.messages === before.messages,
  );
  const referenceById = new Map(
    reference.messages.map((message) => [message.id, message]),
  );
  const actualById = new Map(
    actual.messages.map((message) => [message.id, message]),
  );
  expect([...actualById.keys()], "state.messages IDs").toEqual([
    ...referenceById.keys(),
  ]);
  for (const message of before.messages) {
    if (referenceById.has(message.id)) {
      checkIdentity(
        message,
        referenceById.get(message.id),
        actualById.get(message.id),
        `state.messages[${message.id}]`,
      );
    }
  }
}

function randomSize(seed: number) {
  return () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return 1 + ((seed >>> 16) % 35);
  };
}

const splittings = [
  { name: "one batch", size: () => () => Infinity },
  ...[2, 3, 7, 35].map((size) => ({
    name: `batches of ${size}`,
    size: () => () => size,
  })),
  ...[11, 23, 47].map((seed) => ({
    name: `random batches (seed ${seed})`,
    size: () => randomSize(seed),
  })),
];

function checkBatches(
  initial: TaskState,
  operations: ReplayOperation[],
  size: () => number,
) {
  deepFreeze(operations);
  const expected = operations.reduce((state, op, i) => {
    const next = apply(state, op);
    checkStateInvariants(next, `Unbatched operation ${i + 1}`);
    return next;
  }, initial);
  let state = initial;
  for (let start = 0; start < operations.length; ) {
    const end = Math.min(start + size(), operations.length);
    const input = deepFreeze(state);
    const serializedInput = serialize(input);
    const batch = new WriteBatch();
    let reference = input;
    for (let i = start; i < end; i++) {
      reference = apply(reference, operations[i]!);
      state = apply(state, operations[i]!, batch);
      checkSeqOwnership(reference, i + 1);
      checkSeqOwnership(state, i + 1);
      checkStateInvariants(reference, `Reference operation ${i + 1}`);
      checkStateInvariants(state, `Batched operation ${i + 1}`);
    }
    batch.close();
    expect(serialize(input), `input to operations ${start + 1}–${end}`).toBe(
      serializedInput,
    );
    checkStateIdentity(input, reference, state);
    expect(serialize(state), `output of operations ${start + 1}–${end}`).toBe(
      serialize(reference),
    );
    start = end;
  }
  expect(serialize(state)).toBe(serialize(expected));
}

it("indexes a path once when a tool records multiple edits to it", () => {
  const path = "/tmp/project/repeated.md";
  const state = reduceMessage(
    { ...makeTaskState(1), driver: "codex" },
    {
      type: "item/started",
      item_type: "tool_use",
      item_id: "multi-edit",
      name: "fileChange",
      input: {
        changes: [
          { path, kind: { type: "add" }, diff: "first" },
          { path, kind: { type: "add" }, diff: "second" },
        ],
      },
    },
    1,
    undefined,
    { rowBase: 1 },
  );

  expect(state.trackedFiles.get(path)?.edits).toHaveLength(2);
  expect(state.trackedEditPathsByToolUseId.get("multi-edit")).toEqual(
    new Map([[path, true]]),
  );
});

it("indexes every distinct path from a single file change event", () => {
  const paths = Array.from(
    { length: 128 },
    (_, i) => `/tmp/project/file-${i}.md`,
  );
  const state = reduceMessage(
    { ...makeTaskState(1), driver: "codex" },
    {
      type: "item/started",
      item_type: "tool_use",
      item_id: "many-paths",
      name: "fileChange",
      input: {
        changes: paths.map((path) => ({
          path,
          kind: { type: "add" },
          diff: "new content",
        })),
      },
    },
    1,
    undefined,
    { rowBase: 1 },
  );

  expect(state.trackedEditPathsByToolUseId).toEqual(
    new Map([["many-paths", new Map(paths.map((path) => [path, true]))]]),
  );
});

const readA = {
  type: "item/started",
  item_type: "tool_use",
  item_id: "read-a",
  name: "Read",
} as const;
const readB = { ...readA, item_id: "read-b" };

it("promotes every replayed pending user message on assistant output", () => {
  const initial: TaskState = {
    ...makeTaskState(1),
    messages: ["first", "second"].map((prompt, originSeq) => ({
      id: prompt,
      seq: originSeq,
      originSeq,
      storedUser: true,
      type: "user",
      content: [{ type: "text", text: prompt }],
      nonce: prompt,
      ackState: 3,
      pending: true,
      isProvisional: true,
    })),
  };
  const echoes = initial.messages.reduce(
    (state, message, index) =>
      reduceMessage(
        state,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "cc-user-msg",
          uuid: `replayed-${message.id}`,
          browser_nonce: message.nonce,
          content: [{ type: "text", text: message.id }],
          is_replay: true,
        },
        index + 2,
        undefined,
        { base: index },
      ),
    initial,
  );

  expect(echoes.mayHaveEchoPending).toBe(true);
  expect(echoes.messages.map((message) => message.echoPending)).toEqual([
    true,
    true,
  ]);

  const promoted = reduceMessage(deepFreeze(echoes), readA, 4, undefined, {
    rowBase: 4,
  });
  const users = promoted.messages.filter((message) => message.type === "user");
  expect(users.map((message) => message.uuid)).toEqual([
    "replayed-first",
    "replayed-second",
  ]);
  for (const message of users) {
    expect(message.echoPending).toBeUndefined();
    expect(message.pending).toBeUndefined();
    expect(message.ackState).toBeUndefined();
  }
  expect(promoted.mayHaveEchoPending).toBe(false);
});

const resultA = {
  type: "item/result",
  item_id: "read-a",
  content: [{ type: "text", text: "image result" }],
} satisfies Parameters<typeof reduceMessage>[1];
const companion = {
  type: "item/started",
  item_type: "user_message",
  item_id: "cc-user-msg",
  uuid: "image-companion",
  is_meta: true,
  content: [{ type: "text", text: "[Image: original 2400x2400]" }],
} satisfies Parameters<typeof reduceMessage>[1];
const stop = {
  type: "turn/stop",
  uuid: "X",
  history_boundary: { kind: "agent_turn", anchor: "X" },
} satisfies Parameters<typeof reduceMessage>[1];
const turnResult = {
  type: "turn/result",
  subtype: "success",
  is_error: false,
  num_turns: 1,
  duration_ms: 10,
  total_cost_usd: 0.03,
  usage: { input_tokens: 10, output_tokens: 5 },
} satisfies Parameters<typeof reduceMessage>[1];

function completedTurn() {
  const stamp = fixtureEventStream("claude");
  const streaming = reduceMessage(makeTaskState(1), ...stamp(readA, 1));
  return deepFreeze(reduceMessage(streaming, ...stamp(stop, 2)));
}

it("leaves a completed turn unchanged when another turn stop arrives", () => {
  const state = completedTurn();

  expect(state.streamingMessageCount).toBe(0);
  expect(reduceMessage(state, stop, 3, undefined, { rowBase: null })).toBe(
    state,
  );
});

it("appends the result after an already completed turn", () => {
  const state = completedTurn();
  const output = reduceMessage(state, turnResult, 3, undefined, {
    rowBase: null,
  });

  expect(output.streamingMessageCount).toBe(0);
  expect(output.messages).toHaveLength(2);
  expect(output.messages[0]).toBe(state.messages[0]);
  expect(output.messages[1]).toMatchObject({
    type: "result",
    seq: 3,
    resultData: { subtype: "success", isError: false },
  });
});

it("rejects a stop that names a missing in-window assistant row", () => {
  const state = completedTurn();
  const batch = new WriteBatch();
  expect(() =>
    reduceMessageIn(batch, state, stop, 4, undefined, { rowBase: 3 }),
  ).toThrow("Missing assistant row for row_base 3");
  batch.close();
  expect(state.streamingMessageCount).toBe(0);
});

it("leaves a streaming assistant alone when a different subagent stops", () => {
  const state = deepFreeze(
    reduceMessage(
      makeTaskState(1),
      { ...readA, parent_tool_use_id: "streaming-subagent" },
      1,
      undefined,
      { rowBase: 1 },
    ),
  );

  expect(state.streamingMessageCount).toBe(1);
  expect(
    reduceMessage(
      state,
      { ...stop, parent_tool_use_id: "other-subagent" },
      2,
      undefined,
      { rowBase: null },
    ),
  ).toBe(state);
});

const imageCompanionStreams = [
  {
    name: "interleaved image companion",
    events: [
      readA,
      { type: "item/completed", item_id: "read-a" },
      resultA,
      companion,
      readB,
      { type: "item/completed", item_id: "read-b" },
      stop,
    ],
  },
  {
    name: "image companion before a prompt",
    events: [
      readA,
      companion,
      stop,
      {
        type: "item/started",
        item_type: "user_message",
        item_id: "cc-user-msg",
        uuid: "next-prompt",
      },
    ],
  },
  {
    name: "image companion before a refusal",
    events: [
      readA,
      companion,
      stop,
      {
        type: "turn/retracted",
        uuids: ["other-message"],
        notice: {
          type: "cydo/task_diagnostic",
          severity: "warning",
          subject: "Model refused; switched",
          body: "Using fallback",
        },
      },
    ],
  },
] satisfies { name: string; events: Parameters<typeof reduceMessage>[1][] }[];

function copiedEntries(
  driver: Driver,
  operations: ReplayOperation[],
  size: number,
) {
  let state = replayInitialState(driver);
  let copied = 0;
  for (let start = 0; start < operations.length; start += size) {
    const batch = new WriteBatch();
    for (let i = start; i < Math.min(start + size, operations.length); i++) {
      state = apply(state, operations[i]!, batch);
    }
    copied += batch.copiedEntries;
    batch.close();
  }
  return copied;
}

describe.each(["claude", "codex"] as const)("%s reducer replay", (driver) => {
  describe.each([1, 17, 983])("stream seed %i", (seed) => {
    it.each(splittings)(
      "preserves state and identity with $name",
      ({ size }) => {
        checkBatches(
          replayInitialState(driver),
          prefix(driver, seed, 256),
          size(),
        );
      },
    );
  });

  it("copies linearly across a whole replay", () => {
    const n = 1_000;
    const large = prefix(driver, 17, 10 * n);
    const small = large.slice(0, n);

    expect(copiedEntries(driver, large, large.length)).toBeLessThanOrEqual(
      12 * Math.max(copiedEntries(driver, small, small.length), n),
    );
    expect(copiedEntries(driver, large, 1)).toBeGreaterThan(
      50 * copiedEntries(driver, small, 1),
    );
  });
});

describe.each(imageCompanionStreams)("$name", ({ events }) => {
  it.each(splittings)("preserves state and identity with $name", ({ size }) => {
    const initial = {
      ...makeTaskState(1),
      sessionInfo: {
        model: "claude-sonnet",
        version: "1.0.0",
        sessionId: "sid-1",
        cwd: "/tmp/project",
        tools: [],
        permission_mode: "default",
      },
    };
    const stamp = fixtureEventStream("claude");
    const operations: ReplayOperation[] = events.map((event, i) => ({
      kind: "event",
      event,
      seq: i + 1,
      ts: 1_700_000_000_000 + i,
      refs: stamp(event, i + 1)[3],
    }));
    checkBatches(initial, operations, size());
  });
});

const unknownItemDelta = {
  type: "item/delta",
  item_id: "unknown-item",
  delta_type: "text_delta",
  content: "ignored",
} as const;

it("throws for a delta targeting an unknown item in full replay", () => {
  const input = deepFreeze(replayInitialState("claude"));

  expect(() =>
    reduceMessage(input, unknownItemDelta, 1, undefined, { base: 0 }),
  ).toThrow("Missing item unknown-item for history base 0");
});

it("returns the original state for a batch of no-ops", () => {
  const input = deepFreeze({
    ...replayInitialState("claude"),
    historyWindowStart: 1,
  });
  const batch = new WriteBatch();
  const output = reduceMessageIn(batch, input, unknownItemDelta, 1, undefined, {
    base: 0,
  });
  const afterReject = applyTaskControl(output, {
    type: "cydo/submission_rejected",
    correlation_id: "unknown-nonce",
    kind: "validation",
    reason: "Invalid submission",
  });
  batch.close();
  expect(output).toBe(input);
  expect(afterReject).toBe(input);
});

it.each([
  { count: 16_000, size: 16_000, copiesPerBatch: 100 },
  { count: 4_000, size: 100, copiesPerBatch: 100 },
  { count: 4_000, size: 1, copiesPerBatch: 100 },
])(
  "bounds copies for $count browser receipts published in batches of $size",
  ({ count, size, copiesPerBatch }) => {
    let batch = new WriteBatch();
    let copies = 0;
    let state = makeTaskState(1);
    for (let i = 0; i < count; i++) {
      const [receipt, cancellation] = receiptAndCancellation(1, i);
      state = reduceUnconfirmedUserMessageIn(
        batch,
        state,
        receipt.unconfirmedUserEvent,
        receipt.browser_nonce,
        undefined,
        false,
        receipt.seq,
        receipt.correlation_id,
        receipt.base,
      );
      state = reduceTaskEventIn(
        batch,
        state,
        cancellation.event,
        cancellation.seq,
        cancellation.ts,
        { base: cancellation.base },
      );
      if ((i + 1) % size === 0) {
        copies += batch.copiedEntries;
        batch.close();
        batch = new WriteBatch();
      }
    }
    batch.close();
    expect(copies).toBeLessThan((copiesPerBatch * count) / size);
    expect(state.messages).toEqual([]);
  },
);

it("uses the stored sequence for the message ID without mutating the wrapper input", () => {
  const input = deepFreeze(makeTaskState(1));
  const counter = input.msgIdCounter;
  const output = reduceMessage(input, readA, 1, undefined, { rowBase: 1 });
  expect(output.msgIdCounter).toBe(counter);
  expect(output.messages[0]?.id).toBe("streaming-0-1");
  expect(output.messages).toHaveLength(1);
  expect(input.msgIdCounter).toBe(counter);
});

it("keys stored diagnostics by sequence without using the local counter", () => {
  const input = deepFreeze(makeTaskState(1));
  const notice = {
    type: "agent/notice",
    severity: "warning",
    subject: "Notice",
    body: "Generated notice",
  } as const;
  const first = reduceMessage(input, notice, 1, undefined, { rowBase: null });
  const second = reduceMessage(deepFreeze(first), notice, 2, undefined, {
    rowBase: null,
  });

  expect(second.messages.map((message) => message.id)).toEqual([
    "task-diagnostic-0-1",
    "task-diagnostic-0-2",
  ]);
  expect(second.msgIdCounter).toBe(input.msgIdCounter);
});

it("parses the streamed tool input before replacing the completed text", () => {
  const input = deepFreeze(makeTaskState(1));
  const batch = new WriteBatch();
  const events = [
    readA,
    {
      type: "item/delta",
      item_id: readA.item_id,
      delta_type: "text_delta",
      content: '{"file_path":"original"}',
    },
    {
      type: "item/completed",
      item_id: readA.item_id,
      text: '{"file_path":"replacement"}',
    },
  ] satisfies Parameters<typeof reduceMessage>[1][];
  const stamp = fixtureEventStream("claude");
  const output = events.reduce(
    (state, event) => reduceMessageIn(batch, state, ...stamp(event)),
    input,
  );
  batch.close();
  const id = output.itemIdMap.get(readA.item_id)!;

  expect(output.blocks.get(id)).toMatchObject({
    completed: true,
    input: { file_path: "original" },
    text: '{"file_path":"replacement"}',
  });
});
