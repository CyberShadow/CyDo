import { expect, it } from "vitest";
import {
  createWireReferenceChecker,
  type WireReferenceFrame,
} from "./wireReferenceChecker";

function check(frames: readonly WireReferenceFrame[]) {
  const checker = createWireReferenceChecker();
  for (const frame of frames) checker.check(frame);
}

it("rejects null and wrong-kind bases for strict block mutations", () => {
  const assistantNotice: WireReferenceFrame = {
    seq: 0,
    row_base: null,
    event: {
      type: "agent/notice",
      uuid: "notice",
    } as WireReferenceFrame["event"],
  };
  const mutation = {
    type: "item/completed",
    item_id: "item",
  } as const;
  expect(() => {
    check([assistantNotice, { seq: 1, event: mutation, base: null }]);
  }).toThrow(/null base/);
  expect(() => {
    check([assistantNotice, { seq: 1, event: mutation, base: 0 }]);
  }).toThrow(/invalid block target/);
});

it("rejects a user reference to a superseded row origin", () => {
  const echo = {
    type: "item/started",
    item_type: "user_message",
    item_id: "original",
    uuid: "original",
  } as const;
  const frames: WireReferenceFrame[] = [
    { seq: 0, event: echo, base: null },
    {
      seq: 1,
      event: {
        ...echo,
        uuid: "replacement",
        native_submission_uuid: "original",
      },
      base: 0,
    },
  ];
  expect(() => {
    check([
      ...frames,
      {
        seq: 2,
        event: {
          type: "user_message/consumed",
          uuid: "replacement",
          consumed_as: "cancelled",
        },
        base: 0,
      },
    ]);
  }).toThrow(/invalid user target/);
});

it("requires the standalone owner for a backgrounding-only run update", () => {
  const frames: WireReferenceFrame[] = [
    { seq: 0, event: { type: "task/started", task_id: "run" }, base: null },
    {
      seq: 1,
      event: { type: "task/updated", task_id: "run", is_backgrounded: true },
      base: 0,
    },
  ];
  expect(() => {
    check(frames);
  }).not.toThrow();
  expect(() => {
    check([frames[0]!, { ...frames[1]!, base: null }]);
  }).toThrow(/known run has null base/);
});

it("requires a matching receipt identity on a root user target", () => {
  const prior: WireReferenceFrame = {
    seq: 0,
    base: null,
    unconfirmedUserEvent: {} as WireReferenceFrame["event"],
    browser_nonce: "prior",
    native_uuid: "prior-native",
    correlation_id: "prior-correlation",
  };
  const unrelated = {
    ...prior,
    seq: 1,
    base: 0,
    browser_nonce: "other",
    native_uuid: "other-native",
    correlation_id: "other-correlation",
  };
  expect(() => {
    check([prior, unrelated]);
  }).toThrow(/invalid user target/);
  check([
    prior,
    { ...unrelated, base: null },
    { ...unrelated, seq: 2, base: 1, browser_nonce: "third" },
  ]);
});

it("ends an enqueue row targeted by the turn-start correlation nonce", () => {
  const frames: WireReferenceFrame[] = [
    {
      seq: 0,
      event: {
        type: "item/started",
        item_type: "user_message",
        item_id: "enqueue-1",
        uuid: "enqueue-1",
        browser_nonce: "queued",
      },
    },
    {
      seq: 1,
      base: 0,
      event: {
        type: "user_message/consumed",
        consumed_as: "turn_start",
        uuid: "different",
        correlation_id: "queued",
        native_uuid: "confirmed",
      },
    },
  ];
  const echo = {
    type: "item/started",
    item_type: "user_message",
    item_id: "confirmed",
    uuid: "confirmed",
  } as const;
  expect(() => {
    check([...frames, { seq: 2, base: 0, event: echo }]);
  }).toThrow(/invalid user target/);
  check([...frames, { seq: 2, base: null, event: echo }]);
});

it("ends the context origin when the closed assistant row loses its last block", () => {
  const start = {
    type: "item/started",
    item_type: "text",
    item_id: "reply",
  } as const;
  const context = {
    type: "agent/context",
    uuid: "context",
    category: "date",
    kind: "model_context",
    owner: { kind: "message", id: "assistant" },
  } as const;
  const frames: WireReferenceFrame[] = [
    { seq: 0, event: start, row_base: 0 },
    { seq: 1, event: { type: "turn/stop", uuid: "assistant" }, row_base: 0 },
    { seq: 2, base: 0, event: context },
    { seq: 3, base: 0, event: { type: "item/abandoned", item_id: "reply" } },
  ];
  check(frames);
  expect(() => {
    check([...frames, { seq: 4, base: 0, event: context }]);
  }).toThrow(/invalid context target/);
});

it("rejects nested abandonment", () => {
  expect(() => {
    check([
      {
        seq: 0,
        row_base: 0,
        event: {
          type: "item/started",
          item_type: "text",
          item_id: "nested",
          parent_tool_use_id: "tool",
        },
      },
      { seq: 1, base: 0, event: { type: "item/abandoned", item_id: "nested" } },
    ]);
  }).toThrow(/invalid block target/);
});

it("requires an ordinary echo to name the matching live user origin", () => {
  const receipt: WireReferenceFrame = {
    seq: 0,
    base: null,
    unconfirmedUserEvent: {} as WireReferenceFrame["event"],
    browser_nonce: "nonce",
  };
  const unrelated = {
    type: "item/started",
    item_type: "user_message",
    item_id: "other",
    uuid: "other",
  } as const;
  const matching = { ...unrelated, browser_nonce: "nonce" };
  expect(() => {
    check([receipt, { seq: 1, event: unrelated, base: 0 }]);
  }).toThrow(/invalid user target/);
  expect(() => {
    check([receipt, { seq: 1, event: matching, base: null }]);
  }).toThrow(/known user row has null base/);
  check([receipt, { seq: 1, event: unrelated, base: null }]);
  check([receipt, { seq: 1, event: matching, base: 0 }]);
});

it("rejects a sidechain echo claiming a root canonical even with a null base", () => {
  const canonical = {
    type: "item/started",
    item_type: "user_message",
    item_id: "canonical",
    uuid: "canonical",
  } as const;
  const sidechain = {
    ...canonical,
    uuid: "sidechain",
    is_sidechain: true,
    native_submission_uuid: "canonical",
  };
  expect(() => {
    check([
      { seq: 0, event: canonical, base: null },
      { seq: 1, event: sidechain, base: null },
    ]);
  }).toThrow(/Sidechain echo claims a root submission/);
});

it.each(["base", "anchor_base"] as const)(
  "rejects an older matching context origin in %s",
  (field) => {
    const notice = {
      type: "agent/notice",
      uuid: "repeat",
      severity: "info",
      subject: "Notice",
      body: "Same identity",
    } as const;
    const owner = {
      kind: "message",
      id: field === "base" ? "repeat" : "owner",
    } as const;
    const prefix: WireReferenceFrame[] = [
      { seq: 0, event: notice, row_base: null },
      { seq: 1, event: notice, row_base: null },
      { seq: 2, event: { ...notice, uuid: "owner" }, row_base: null },
    ];
    const ctx: WireReferenceFrame = {
      seq: 3,
      event: {
        type: "agent/context",
        uuid: "ctx",
        category: "date",
        kind: "model_context",
        owner,
        ...(field === "anchor_base" && { setup_anchor: "repeat" }),
      },
      ...(field === "base" ? { base: 1 } : { base: 2, anchor_base: 1 }),
    };
    check([...prefix, ctx]);
    expect(() => {
      check([...prefix, { ...ctx, [field]: 0 }]);
    }).toThrow(/invalid context target/);
  },
);

it("rejects a receipt targeting a sidechain row with the same native identity", () => {
  const opening: WireReferenceFrame = {
    seq: 0,
    base: null,
    event: {
      type: "item/started",
      item_type: "user_message",
      item_id: "child",
      uuid: "child",
      is_sidechain: true,
    },
  };
  const receipt: WireReferenceFrame = {
    seq: 1,
    base: 0,
    unconfirmedUserEvent: opening.event,
    native_uuid: "child",
  };
  expect(() => {
    check([opening, receipt]);
  }).toThrow(/invalid user target/);
  check([opening, { ...receipt, base: null }]);
});

it.each([
  ["echo_pending", 1],
  ["confirmed_bases", 2],
] as const)("requires the simulated %s value", (field, origin) => {
  const member = {
    type: "item/started",
    item_type: "user_message",
    item_id: "member",
    uuid: "member",
  } as const;
  const frames: WireReferenceFrame[] = [
    { seq: 0, event: { ...member, pending: true } },
    {
      seq: 1,
      event: { ...member, native_submission_uuid: "member", is_replay: true },
      base: 0,
      echo_pending: true,
    },
    {
      seq: 2,
      event: { type: "item/started", item_type: "text", item_id: "answer" },
      row_base: 2,
      confirmed_bases: [1],
    },
  ];
  expect(() => {
    check(frames);
  }).not.toThrow();
  expect(() => {
    check(
      frames.map((frame) =>
        frame.seq === origin ? { ...frame, [field]: undefined } : frame,
      ),
    );
  }).toThrow(field);
});
