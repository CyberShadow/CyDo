import { describe, expect, it, vi } from "vitest";
import { dispatchServerFrame, ServerFrameGate } from "./frameDispatch";
import { PROTOCOL_FINGERPRINT } from "./generated/protocol";

const user = {
  type: "item/started",
  item_type: "user_message",
  item_id: "user",
  uuid: "user",
};
const context = {
  type: "agent/context",
  category: "date",
  kind: "model_context",
  owner: { kind: "message", id: "user" },
};

function handlers() {
  return {
    onTaskMessage: vi.fn(),
    onUnconfirmedUserMessage: vi.fn(),
    onControlMessage: vi.fn(),
    reportClientError: vi.fn(),
  };
}

describe("task state snapshots", () => {
  const snapshot = {
    type: "task_state",
    mcp_status: null,
    tid: 1,
    session_status: null,
    session_status_ts: null,
    permission_mode: null,
    turn_working_ts: null,
    ask_user_question: null,
    permission_prompt: null,
    agent_dialog: null,
    history_operations: null,
    status_file: null,
  };

  const statusFile = {
    path: "/task/STATUS.md",
    text: "# In progress",
    problem: null,
  };

  it.each([
    { ...snapshot, status_file: statusFile },
    { type: "task_status_file", tid: 1, status_file: statusFile },
    { type: "task_status_file", tid: 1, status_file: null },
  ])("dispatches $type with status_file $status_file", (frame) => {
    const callbacks = handlers();
    dispatchServerFrame(frame, callbacks);
    expect(callbacks.onControlMessage).toHaveBeenCalledExactlyOnceWith(frame);
  });

  it.each([
    [snapshot, "Invalid task state message"],
    [{ type: "task_status_file", tid: 1 }, "Invalid task status file message"],
  ] as const)("rejects an invalid status_file on %j", (frame, error) => {
    const callbacks = handlers();
    expect(() => {
      dispatchServerFrame(
        { ...frame, status_file: { ...statusFile, text: 42 } },
        callbacks,
      );
    }).toThrow(error);
    expect(callbacks.onControlMessage).not.toHaveBeenCalled();
  });

  it("rejects missing history operations", () => {
    const callbacks = handlers();
    expect(() => {
      dispatchServerFrame(
        { ...snapshot, history_operations: undefined },
        callbacks,
      );
    }).toThrow("Invalid task state message");
    expect(callbacks.onControlMessage).not.toHaveBeenCalled();
  });

  const kinds = {
    user: "jsonl",
    first_user: "codex_native",
    provisional_user: "copilot_native",
    agent_turn: "claude_native",
  };

  it.each([
    null,
    { fork: {}, undo: {} },
    ...["claude_command", "codex_native", "pi_native"].map((mechanism) => ({
      fork: kinds,
      undo: kinds,
      compact: { mechanism, instructions: true, ready: false },
    })),
    {
      fork: {
        user: "agy_native",
        first_user: "agy_native",
        provisional_user: "agy_native",
        agent_turn: "agy_native",
      },
      undo: {},
    },
  ])("dispatches valid history operations %j", (historyOperations) => {
    const callbacks = handlers();
    const frame = { ...snapshot, history_operations: historyOperations };
    dispatchServerFrame(frame, callbacks);
    expect(callbacks.onControlMessage).toHaveBeenCalledWith(frame);
  });

  describe.each([
    [
      "compact mechanism",
      (value: unknown) => ({ compact: { mechanism: value } }),
    ],
    ["fork mechanism", (value: unknown) => ({ fork: { user: value } })],
    ["undo mechanism", (value: unknown) => ({ undo: { user: value } })],
  ] as const)("%s", (_, operation) => {
    it.each(
      [
        "unsupported",
        "none",
        "constructor",
        "toString",
        "__proto__",
        null,
        ["codex_native"],
      ].map((value) => ({ value })),
    )("rejects $value before delivery", ({ value }) => {
      const callbacks = handlers();
      const frame = {
        ...snapshot,
        history_operations: { fork: {}, undo: {}, ...operation(value) },
      };
      expect(() => {
        dispatchServerFrame(frame, callbacks);
      }).toThrow("Invalid task state message");
      expect(callbacks.onControlMessage).not.toHaveBeenCalled();
    });
  });

  describe.each(["fork", "undo"])("%s boundary kind", (operation) => {
    it.each(["unsupported", "constructor", "toString", "__proto__"])(
      "rejects %j before delivery",
      (kind) => {
        const callbacks = handlers();
        const frame = {
          ...snapshot,
          history_operations: {
            fork: {},
            undo: {},
            [operation]: { [kind]: "jsonl" },
          },
        };
        expect(() => {
          dispatchServerFrame(frame, callbacks);
        }).toThrow("Invalid task state message");
        expect(callbacks.onControlMessage).not.toHaveBeenCalled();
      },
    );
  });

  it.each([
    null,
    { fork: { user: "jsonl" }, undo: {} },
    {
      fork: { user: "opencode_native" },
      undo: { agent_turn: "opencode_native" },
    },
  ])("dispatches valid history operations %j", (historyOperations) => {
    const callbacks = handlers();
    const frame = { ...snapshot, history_operations: historyOperations };
    dispatchServerFrame(frame, callbacks);
    expect(callbacks.onControlMessage).toHaveBeenCalledWith(frame);
  });
});

describe.each([
  ["receipt", { tid: 1, seq: 3, unconfirmedUserEvent: user }],
  ["control message", { type: "task_history_end", tid: 1 }],
] as const)("%s references", (_, frame) => {
  it.each(["base", "anchor_base", "launcher_base", "row_base"])(
    "rejects %s before invoking a handler",
    (field) => {
      const callbacks = handlers();
      expect(() => {
        dispatchServerFrame({ ...frame, [field]: null }, callbacks);
      }).toThrow(
        `Unexpected ${field} on ${
          "type" in frame ? frame.type : "unconfirmed user event"
        }`,
      );
      for (const callback of Object.values(callbacks))
        expect(callback).not.toHaveBeenCalled();
    },
  );
});

it.each([
  { type: "session/init", session_id: "session" },
  { ...user, pending: true },
  { ...user, uuid: "enqueue-1" },
])("rejects base on a non-dependent $type frame", (event) => {
  expect(() => {
    dispatchServerFrame({ tid: 1, seq: 3, event, base: null }, handlers());
  }).toThrow(`Unexpected base on ${event.type}`);
});

const assistant = {
  type: "item/started",
  item_type: "text",
  item_id: "assistant",
};

it.each([
  ["an opener marked as a duplicate", { row_base: 5, base: 0 }, "precedes"],
  ["a block before its row", { row_base: 1, base: 0 }, "precedes"],
  ["a self duplicate base", { row_base: 4, base: 5 }, "(base)"],
  ["a future duplicate base", { row_base: 4, base: 6 }, "(base)"],
  ["a future row", { row_base: 6 }, "(row_base)"],
  ["a missing row", { base: 0 }, "Missing history row_base"],
  ["a null row", { row_base: null }, "Null history row_base"],
  ["a null duplicate base", { row_base: 0, base: null }, "Null history base"],
] as const)("rejects an assistant start with %s", (_, refs, error) => {
  const callbacks = handlers();
  expect(() => {
    dispatchServerFrame(
      { tid: 1, seq: 5, event: assistant, ...refs },
      callbacks,
    );
  }).toThrow(error);
  expect(callbacks.onTaskMessage).not.toHaveBeenCalled();
});

it.each([
  [user, { base: null }],
  [{ ...user, pending: true }, {}],
  [{ ...user, uuid: "enqueue-1" }, {}],
  [{ type: "turn/delta" }, {}],
  [{ type: "turn/stop" }, {}],
  [{ type: "turn/result" }, {}],
  [{ type: "agent/notice" }, {}],
  [{ type: "turn/retracted" }, {}],
  [{ type: "agent/unrecognized" }, {}],
  [{ type: "cydo/task_diagnostic" }, {}],
] as const)("rejects self and future rows on $type", (event, refs) => {
  const callbacks = handlers();
  for (const row_base of [5, 6]) {
    expect(() => {
      dispatchServerFrame(
        { tid: 1, seq: 5, event, ...refs, row_base },
        callbacks,
      );
    }).toThrow("Invalid history base reference (row_base)");
  }
  expect(callbacks.onTaskMessage).not.toHaveBeenCalled();
});

it.each([
  [
    { ...user, is_meta: true },
    { base: null, row_base: 1 },
    "Unexpected row_base",
  ],
  [user, { base: null, row_base: null }, "Null history row_base"],
  [{ type: "turn/stop" }, {}, "Missing history row_base"],
] as const)(
  "validates row_base applicability on $type",
  (event, refs, error) => {
    const callbacks = handlers();
    expect(() => {
      dispatchServerFrame({ tid: 1, seq: 5, event, ...refs }, callbacks);
    }).toThrow(error);
    expect(callbacks.onTaskMessage).not.toHaveBeenCalled();
  },
);

it("rejects row_base on item abandonment", () => {
  const event = { type: "item/abandoned", item_id: "assistant" };
  expect(() => {
    dispatchServerFrame(
      { tid: 1, seq: 3, event, base: 1, row_base: 1 },
      handlers(),
    );
  }).toThrow("Unexpected row_base on item/abandoned");
});

it.each([
  [undefined, "Missing history base on cydo/event_patch"],
  [null, "Null history base on cydo/event_patch"],
  [3, "Invalid history base reference (base)"],
])("rejects an invalid event patch base %s", (base, message) => {
  const callbacks = handlers();
  expect(() => {
    dispatchServerFrame(
      {
        tid: 1,
        seq: 3,
        ...(base === undefined ? {} : { base }),
        event: {
          type: "cydo/event_patch",
          boundary: null,
          native_uuid_ambiguous: true,
        },
      },
      callbacks,
    );
  }).toThrow(message);
  expect(callbacks.onTaskMessage).not.toHaveBeenCalled();
});

it("rejects anchor_base on a context frame without a setup anchor", () => {
  expect(() => {
    dispatchServerFrame(
      { tid: 1, seq: 3, event: context, base: 1, anchor_base: null },
      handlers(),
    );
  }).toThrow("Unexpected anchor_base on agent/context");
});

it.each([
  [assistant, { row_base: 1, base: 2 }, { rowBase: 1, base: 2 }],
  [assistant, { row_base: 3 }, { rowBase: 3 }],
  [assistant, { row_base: 1, base: 1 }, { rowBase: 1, base: 1 }],
  [{ type: "turn/stop" }, { row_base: null }, { rowBase: null }],
  [user, { base: 1 }, { base: 1 }],
  [
    { type: "user_message/consumed", uuid: "user" },
    { base: null },
    { base: null },
  ],
  [
    { ...context, setup_anchor: "earlier" },
    { base: 1, anchor_base: 0 },
    { base: 1, anchorBase: 0 },
  ],
  [
    { type: "task/notification", task_id: "task" },
    { base: null, launcher_base: 1 },
    { base: null, launcherBase: 1 },
  ],
] as const)(
  "forwards applicable references on $type",
  (event, wire, expected) => {
    const callbacks = handlers();
    dispatchServerFrame({ tid: 1, seq: 3, event, ...wire }, callbacks);
    expect(callbacks.onTaskMessage).toHaveBeenCalledWith(
      1,
      event,
      3,
      undefined,
      expect.objectContaining(expected),
      undefined,
    );
  },
);

it("validates the first status frame before opening the protocol gate", () => {
  const onOpen = vi.fn();
  const onMismatch = vi.fn();
  const gate = new ServerFrameGate(onMismatch, onOpen);
  const callbacks = handlers();
  const status = {
    type: "server_status",
    protocol_fingerprint: PROTOCOL_FINGERPRINT,
  };

  expect(() => {
    dispatchServerFrame({ ...status, launcher_base: null }, callbacks, gate);
  }).toThrow("Unexpected launcher_base on server_status");
  expect(gate.isOpen).toBe(false);
  expect(onOpen).not.toHaveBeenCalled();
  expect(onMismatch).not.toHaveBeenCalled();
  expect(callbacks.onControlMessage).not.toHaveBeenCalled();

  dispatchServerFrame(status, callbacks, gate);
  expect(gate.isOpen).toBe(true);
  expect(onOpen).toHaveBeenCalledOnce();
  expect(callbacks.onControlMessage).toHaveBeenCalledExactlyOnceWith(status);
});

it("validates a recognized envelope before offering it to the gate", () => {
  const onMismatch = vi.fn();
  const gate = new ServerFrameGate(onMismatch);
  expect(() => {
    dispatchServerFrame(
      { type: "tasks_list", complete: true },
      handlers(),
      gate,
    );
  }).toThrow("Invalid tasks list message");
  expect(onMismatch).not.toHaveBeenCalled();
});

describe.each([
  ["base", user, {}],
  ["anchor_base", { ...context, setup_anchor: "earlier" }, { base: 0 }],
  [
    "launcher_base",
    { type: "task/notification", task_id: "task" },
    { base: null },
  ],
] as const)("%s predecessor validation", (field, event, refs) => {
  it.each([
    { seq: 3, value: -1 },
    { seq: 3, value: 0.5 },
    { seq: 3, value: 3 },
    { seq: 3, value: 4 },
    { seq: 3, value: 2 ** 53 },
    { seq: 3, value: "1" },
    { seq: 3, value: Number.NaN },
    { seq: undefined, value: 0 },
    { seq: 1.5, value: 0 },
    { seq: 2 ** 53, value: 0 },
  ])("rejects $value at seq $seq", ({ seq, value }) => {
    const callbacks = handlers();
    expect(() => {
      dispatchServerFrame(
        { tid: 1, seq, event, ...refs, [field]: value },
        callbacks,
      );
    }).toThrow(
      `Invalid history base reference (${
        field === "anchor_base" &&
        (seq === undefined || !Number.isSafeInteger(seq))
          ? "base"
          : field
      })`,
    );
    expect(callbacks.onTaskMessage).not.toHaveBeenCalled();
  });
});

it("allows a null reference on an applicable frame without a sequence", () => {
  const callbacks = handlers();
  dispatchServerFrame({ tid: 1, event: user, base: null }, callbacks);
  expect(callbacks.onTaskMessage).toHaveBeenCalledExactlyOnceWith(
    1,
    user,
    undefined,
    undefined,
    expect.objectContaining({ base: null }),
    undefined,
  );
});

it.each([
  [
    { type: "item/completed", item_id: "tool" },
    {},
    "Missing history base on item/completed",
  ],
  [
    { type: "item/completed", item_id: "tool" },
    { base: null },
    "Null history base on item/completed",
  ],
  [user, {}, "Missing history base on item/started"],
  [
    { type: "task/notification", task_id: "task" },
    { base: null },
    "Missing history launcher_base on task/notification",
  ],
  [
    { ...context, setup_anchor: "anchor" },
    { base: 1 },
    "Missing history anchor_base on agent/context",
  ],
  [
    { ...context, setup_anchor: "anchor" },
    { base: 1, anchor_base: null },
    "Null history anchor_base on agent/context",
  ],
] as const)(
  "rejects an incomplete or illegal reference before delivery",
  (event, refs, error) => {
    const callbacks = handlers();
    const onMismatch = vi.fn();
    const gate = new ServerFrameGate(onMismatch);
    expect(() => {
      dispatchServerFrame({ tid: 1, seq: 4, event, ...refs }, callbacks, gate);
    }).toThrow(error);
    expect(onMismatch).not.toHaveBeenCalled();
    expect(callbacks.onTaskMessage).not.toHaveBeenCalled();
  },
);

it("does not deliver an unknown typed envelope as an ordinary task event", () => {
  const callbacks = handlers();
  dispatchServerFrame(
    { type: "future_protocol", tid: 1, seq: 4, event: user },
    callbacks,
  );
  expect(callbacks.onTaskMessage).not.toHaveBeenCalled();
  expect(callbacks.reportClientError).toHaveBeenCalledOnce();
});

describe.each([
  [
    "receipt",
    (nonce: unknown) => ({
      tid: 1,
      seq: 2,
      base: null,
      unconfirmedUserEvent: user,
      browser_nonce: nonce,
    }),
  ],
  [
    "echo",
    (nonce: unknown) => ({
      tid: 1,
      seq: 2,
      base: null,
      event: { ...user, browser_nonce: nonce },
    }),
  ],
] as const)("%s browser nonce validation", (_, frame) => {
  it.each(["", 42, null, false, {}])("rejects %j before delivery", (nonce) => {
    const callbacks = handlers();
    expect(() => {
      dispatchServerFrame(frame(nonce), callbacks);
    }).toThrow("Invalid browser_nonce");
    for (const callback of Object.values(callbacks))
      expect(callback).not.toHaveBeenCalled();
  });
});

const askStart = {
  type: "item/started",
  item_type: "tool_use",
  item_id: "ask",
  name: "AskUserQuestion",
  tool_server: "other",
  input: { questions: [] },
};
const questionData = { questions: [] };
const answerData = { answers: [] };

it.each([
  { seq: undefined, event: askStart, ask: questionData },
  { event: askStart, ask: {} },
  { event: askStart, ask: { ...questionData, ...answerData } },
  { event: askStart, ask: answerData },
  {
    event: { ...askStart, item_type: "user_message" },
    ask: questionData,
    base: null,
    row_base: undefined,
  },
  { event: { ...askStart, input: undefined }, ask: questionData },
  { event: { ...askStart, input: null }, ask: questionData },
  {
    event: { type: "item/completed", item_id: "ask", input: {} },
    base: 0,
    row_base: undefined,
    ask: answerData,
  },
  ...[
    { type: "item/completed", item_id: "ask" },
    { type: "item/completed", item_id: "ask", input: null },
  ].map((event) => ({
    event,
    base: 0,
    row_base: undefined,
    ask: questionData,
  })),
  ...["item/result", "item/delta", "item/denied"].map((type) => ({
    event: { type, item_id: "ask" },
    base: 0,
    row_base: undefined,
    ask: questionData,
  })),
  {
    event: { type: "item/result", item_id: "ask", is_error: true },
    base: 0,
    row_base: undefined,
    ask: answerData,
  },
])("rejects invalid ask applicability %j", (frame) => {
  expect(() => {
    dispatchServerFrame({ tid: 1, seq: 1, row_base: 1, ...frame }, handlers());
  }).toThrow(`Unexpected ask on ${frame.event.type}`);
});

it.each([
  { server: undefined, repeatedName: "AskUserQuestion" },
  { server: "cydo", repeatedName: "AskUserQuestion" },
  { server: "other", repeatedName: "Read" },
])(
  "defers ask identity to the reducer for starts from $server",
  ({ server, repeatedName }) => {
    const callbacks = handlers();
    const { tool_server: _server, ...bareStart } = askStart;
    const start =
      server === undefined ? bareStart : { ...bareStart, tool_server: server };
    const duplicate = {
      ...start,
      item_type: server === "other" ? "text" : start.item_type,
      name: repeatedName,
    };
    dispatchServerFrame(
      { tid: 1, seq: 1, row_base: 1, event: start, ask: questionData },
      callbacks,
    );
    dispatchServerFrame(
      {
        tid: 1,
        seq: 2,
        base: 1,
        row_base: 1,
        event: duplicate,
        ask: questionData,
      },
      callbacks,
    );
    expect(callbacks.onTaskMessage).toHaveBeenNthCalledWith(
      1,
      1,
      start,
      1,
      undefined,
      expect.objectContaining({ rowBase: 1, ask: questionData }),
      undefined,
    );
    expect(callbacks.onTaskMessage).toHaveBeenNthCalledWith(
      2,
      1,
      duplicate,
      2,
      undefined,
      expect.objectContaining({ base: 1, rowBase: 1, ask: questionData }),
      undefined,
    );
    dispatchServerFrame(
      {
        tid: 1,
        seq: 3,
        base: 1,
        event: { type: "item/completed", item_id: "ask", input: {} },
        ask: questionData,
      },
      callbacks,
    );
    dispatchServerFrame(
      {
        tid: 1,
        seq: 4,
        base: 1,
        event: { type: "item/result", item_id: "ask", content: "" },
        ask: answerData,
      },
      callbacks,
    );
    expect(callbacks.onTaskMessage).toHaveBeenCalledTimes(4);
    expect(callbacks.onTaskMessage).toHaveBeenNthCalledWith(
      3,
      1,
      { type: "item/completed", item_id: "ask", input: {} },
      3,
      undefined,
      expect.objectContaining({ base: 1, ask: questionData }),
      undefined,
    );
    expect(callbacks.onTaskMessage).toHaveBeenLastCalledWith(
      1,
      { type: "item/result", item_id: "ask", content: "" },
      4,
      undefined,
      expect.objectContaining({ base: 1, ask: answerData }),
      undefined,
    );
  },
);

const delta = {
  type: "item/delta",
  item_id: "x",
  delta_type: "text_delta",
  content: "abc",
};

it.each([
  {
    type: "task_history_start",
    total: 1,
    window_start: 2,
    user_before_window: true,
  },
  { type: "task_history_resume", from_length: 2 },
])("dispatches the $type header with its epoch and generation", (header) => {
  const callbacks = handlers();
  const frame = {
    ...header,
    outline: [],
    tid: 1,
    epoch: "0123456789abcdef0123456789abcdef",
    generation: 42,
    history_length: 3,
  };
  dispatchServerFrame(frame, callbacks);
  expect(callbacks.onControlMessage).toHaveBeenCalledExactlyOnceWith(frame);
  expect(callbacks.onTaskMessage).not.toHaveBeenCalled();
});

it("forwards the byte cursor independently of history references", () => {
  const callbacks = handlers();
  dispatchServerFrame(
    { tid: 1, seq: 3, ts: 8, event: delta, base: 1, cursor: 23 },
    callbacks,
  );
  expect(callbacks.onTaskMessage).toHaveBeenCalledExactlyOnceWith(
    1,
    delta,
    3,
    8,
    { base: 1 },
    23,
  );
});

it.each([
  { seq: 3, event: delta, cursor: -1 },
  { seq: 3, event: delta, cursor: 0.5 },
  { seq: 3, event: delta, cursor: 2 ** 53 },
  { seq: 3, event: delta, cursor: "3" },
  { seq: 3, event: delta, cursor: null },
  { seq: 3, event: user, cursor: 0 },
])("rejects an invalid cursor before dispatching %j", (frame) => {
  const callbacks = handlers();
  expect(() => {
    dispatchServerFrame({ tid: 1, base: 0, ...frame }, callbacks);
  }).toThrow("Invalid history cursor");
  expect(callbacks.onTaskMessage).not.toHaveBeenCalled();
});
