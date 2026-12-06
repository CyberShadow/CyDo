import {
  stampHistoryOperations,
  type HistoryOperation,
} from "../historyWindowTestHelpers";
import type { AgnosticEvent } from "../protocol";
import type { TaskState } from "../types";
import { replayStream } from "./replayStreams";

function start(
  item_id: string,
  item_type: "text" | "tool_use" = "text",
  parent_tool_use_id?: string,
): AgnosticEvent {
  return { type: "item/started", item_type, item_id, parent_tool_use_id };
}

function user(
  item_id: string,
  parent_tool_use_id?: string,
): Extract<AgnosticEvent, { type: "item/started" }> {
  return {
    type: "item/started",
    item_type: "user_message",
    item_id,
    parent_tool_use_id,
    content: [{ type: "text", text: item_id }],
  };
}

function complete(item_id: string): AgnosticEvent {
  return { type: "item/completed", item_id };
}

function stop(parent_tool_use_id?: string, uuid?: string): AgnosticEvent {
  return { type: "turn/stop", parent_tool_use_id, uuid };
}

function finishTool(item_id: string, parent?: string): AgnosticEvent[] {
  return [
    complete(item_id),
    { type: "item/result", item_id, content: [{ type: "text", text: "done" }] },
    stop(parent),
  ];
}

function abandon(item_id: string): AgnosticEvent {
  return { type: "item/abandoned", item_id };
}

function stderr(text: string): AgnosticEvent {
  return { type: "process/stderr", text };
}

const result: AgnosticEvent = {
  type: "turn/result",
  subtype: "success",
  is_error: false,
  duration_ms: 1,
  num_turns: 1,
  total_cost_usd: 0,
  usage: { input_tokens: 1, output_tokens: 1 },
};
const notice = {
  type: "agent/notice",
  severity: "warning",
  subject: "Notice",
  body: "Notice from agent",
} as const;
const diagnostic = { ...notice, type: "cydo/task_diagnostic" } as const;
const unknown = { type: "agent/unrecognized", reason: "unknown" } as const;
const delta = { type: "turn/delta", model: "root-model" } as const;
const secondReply = [user("next-user"), start("next-reply"), stop()];

function fixture(
  name: string,
  driver: TaskState["driver"],
  events: AgnosticEvent[],
  options: { allSplits?: boolean } = {},
) {
  const operations = stampHistoryOperations(
    events.map((event, seq) => ({ kind: "event", event, seq, ts: seq + 1 })),
    driver,
  );
  return { name, driver, ...options, operations };
}

// replayStream is unbounded. Keep four complete turns, including its
// fourth-turn retraction, and all initial queue and background events.
function seededOperations(driver: "claude" | "codex", seed: number) {
  const operations: HistoryOperation[] = [];
  for (const op of replayStream(driver, seed, { windowed: true })) {
    if (op.kind !== "event" && op.kind !== "boundary") continue;
    if (op.event.type === "item/started" && op.event.item_id === "turn-4-user")
      break;
    operations.push(op);
  }
  return operations;
}

const seeded = (["claude", "codex"] as const).flatMap((driver) =>
  [0, 42, 673].map((seed) => ({
    name: `${driver} seed ${seed}`,
    driver,
    operations: seededOperations(driver, seed),
    allSplits: false,
  })),
);

// Vary the ordering and kinds of root output while an earlier child stays
// open. Each variant closes both scopes explicitly.
function composedStream(seed: number) {
  const initialSeed = seed;
  const events: AgnosticEvent[] = [
    start("persistent-launcher", "tool_use"),
    stop(),
    start("persistent-child", "text", "persistent-launcher"),
  ];
  const output = [notice, diagnostic, unknown, delta];
  for (let turn = 0; turn < 4; turn++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    const turnId = `composed-${turn}`;
    const decoration = output[(seed >>> 24) % output.length]!;
    events.push(
      user(turnId + "-user"),
      start(turnId + "-reply"),
      decoration,
      seed & 1 ? stop() : result,
      stderr(turnId + "-stderr-first"),
      user(turnId + "-nested-user", "persistent-launcher"),
      stderr(turnId + "-stderr-second"),
      output[(seed >>> 16) % output.length]!,
    );
  }
  events.push(stop("persistent-launcher"));
  return fixture(`composed seed ${initialSeed}`, "claude", events);
}

const unconfirmedUserStream = fixture(
  "stderr across a persisted unconfirmed user envelope",
  "claude",
  [
    user("previous-user"),
    user("window-user"),
    stderr("first warning"),
    user("pending-user"),
    stderr("second warning"),
    start("reply"),
    stop(),
  ],
  { allSplits: true },
);

export const unconfirmedStderrStream = {
  ...unconfirmedUserStream,
  operations: stampHistoryOperations(
    unconfirmedUserStream.operations.map(
      (op): HistoryOperation =>
        op.event.type === "item/started" && op.event.item_id === "pending-user"
          ? {
              ...op,
              kind: "unconfirmed",
              browserNonce: "persisted-submission",
              correlationId: "persisted-submission",
            }
          : op,
    ),
  ),
};

const confirmedEcho = fixture(
  "confirmed native user echo after an unconfirmed envelope",
  "codex",
  [
    start("previous-reply"),
    stop(),
    user("pending-echo"),
    {
      ...user("confirmed-echo"),
      correlation_id: "submission-nonce",
      browser_nonce: "submission-nonce",
      uuid: "native-uuid",
    },
    start("next-reply"),
    stop(),
  ],
  { allSplits: true },
);

export const confirmedEchoStream = {
  ...confirmedEcho,
  operations: stampHistoryOperations(
    confirmedEcho.operations.map(
      (op): HistoryOperation =>
        op.event.type === "item/started" && op.event.item_id === "pending-echo"
          ? {
              ...op,
              kind: "unconfirmed",
              browserNonce: "submission-nonce",
              correlationId: "submission-nonce",
              nativeUuid: "native-uuid",
            }
          : op,
    ),
    "codex",
  ),
};

const enqueueStreams = (["steering", "removed", "turn_start"] as const).map(
  (consumed_as) => {
    const queued = { ...user("queued"), uuid: "enqueue-1", pending: true };
    const echo = { ...user("confirmed"), uuid: "native-1" };
    return fixture(
      `queued user consumed as ${consumed_as}`,
      "codex",
      [
        queued,
        user("window-start"),
        {
          type: "user_message/consumed",
          uuid: queued.uuid,
          native_uuid: echo.uuid,
          consumed_as,
        },
        ...(consumed_as === "turn_start" ? [echo] : []),
        ...secondReply,
      ],
      { allSplits: true },
    );
  },
);

// Stored merge batches from task 57920's hold-repeat and hold-delayed traces.
// Preserve the original seqs for the batch, then extend it with a second turn.
function claudeMergeStream(
  name: string,
  uuids: [string, string, string],
  sessionId: string,
  mergeSeq: 30 | 35,
  turnDeltaUuid: string,
  replyText: string,
) {
  const [first, second, canonical] = uuids;
  const prompts = [
    "reply with text 1",
    "reply with text 2",
    "reply with text 3",
  ];
  const userMessage = (text: string) => ({
    ...user("cc-user-msg"),
    content: [{ type: "text" as const, text }],
  });
  const receipts = uuids.map(
    (nativeUuid, i): HistoryOperation => ({
      kind: "unconfirmed",
      seq: 18 + i,
      event: { ...userMessage(prompts[i]!), pending: true },
      browserNonce: nativeUuid,
      correlationId: nativeUuid,
      nativeUuid,
    }),
  );
  const echo = (uuid: string, text: string) => ({
    ...userMessage(text),
    uuid,
    browser_nonce: uuid,
    correlation_id: uuid,
    is_replay: true,
  });
  const event = (seq: number, event: AgnosticEvent): HistoryOperation => ({
    kind: "event",
    seq,
    ts: seq + 1,
    event,
  });
  const replyId = "cc-block-0";
  const replySeq = mergeSeq === 30 ? 31 : 30;
  const merge = event(mergeSeq, {
    type: "user_message/merged",
    uuid: canonical,
    merged_uuids: [first, second],
  });
  const reply = [
    event(replySeq, start(replyId)),
    event(replySeq + 1, {
      type: "item/delta",
      item_id: replyId,
      delta_type: "text_delta",
      content: replyText,
    }),
    event(replySeq + 2, {
      type: "turn/delta",
      uuid: turnDeltaUuid,
      model: "claude-opus-5-5",
    }),
    event(replySeq + 3, complete(replyId)),
    event(replySeq + 4, stop(undefined, "msg_mock_00003")),
  ];
  return {
    name,
    driver: "claude" as const,
    allSplits: true,
    operations: stampHistoryOperations(
      [
        ...receipts,
        event(26, echo(first, prompts[0]!)),
        event(27, echo(second, prompts[1]!)),
        event(28, {
          type: "session/init",
          session_id: sessionId,
          model: "claude-opus-5-5",
          cwd: "/tmp/cydo-test-workspace",
          tools: [],
          agent_version: "2.1.330",
          permission_mode: "default",
          supports_file_revert: true,
        }),
        event(29, echo(canonical, prompts.join("\n"))),
        ...(mergeSeq === 30 ? [merge, ...reply] : [...reply, merge]),
        event(36, result),
        ...secondReply.map((next, i) => event(38 + i, next)),
      ],
      "claude",
    ),
  };
}

export const lateClaudeMergeStream = claudeMergeStream(
  "Claude merge after the reply starts",
  [
    "6e0912f6-48e8-4d87-9772-658b519675a8",
    "f05df6d5-1b0e-4296-9bc0-87cafd7ae142",
    "0bdae875-7470-4309-92b3-a46a7c0b9415",
  ],
  "c1046b3c-05a6-41ba-94ca-99927c2da16e",
  35,
  "6ee3e669-8be7-481c-8a92-19a126fda7b8",
  "[Request interrupted by user for tool use]\n",
);

const heldClaudeMergeStream = claudeMergeStream(
  "Claude merge held for its canonical echo",
  [
    "ea88d427-a0ca-4346-bd7f-937057d443b6",
    "28e78673-8dfa-4a8b-bf41-d8237e7dd3eb",
    "368a7388-4166-4f69-8798-9640af2c17bd",
  ],
  "045d6105-791f-4dad-91f1-4249aa5e6ac9",
  30,
  "f7045d66-7c7a-48ae-8fbb-48e0b9d77b60",
  "[Request interrupted by user for tool use]\n",
);

const echoBeforeReceiptStream = {
  name: "matched receipt after echo",
  driver: "codex" as const,
  allSplits: true,
  operations: stampHistoryOperations(
    [
      {
        kind: "event",
        seq: 10,
        ts: 11,
        event: {
          ...user("echo"),
          uuid: "native-echo",
          correlation_id: "receipt-submission",
        },
      },
      { kind: "event", seq: 11, ts: 12, event: start("reply") },
      {
        kind: "unconfirmed",
        seq: 12,
        browserNonce: "receipt-submission",
        correlationId: "receipt-submission",
        event: { ...user("receipt"), pending: true },
        agentAcked: true,
      },
      {
        kind: "event",
        seq: 14,
        ts: 15,
        event: {
          type: "user_message/consumed",
          uuid: "native-echo",
          consumed_as: "steering",
        },
      },
      { kind: "event", seq: 15, ts: 16, event: stop() },
    ],
    "codex",
  ),
};

const claudeMergeIdentityStreams = [
  {
    name: "Claude merge names the member echo UUID",
    memberEchoUuid: "00000000-0000-4000-8000-000000000001",
    userOrigins: [3],
  },
  {
    name: "Claude merge names only the replaced receipt's native UUID",
    memberEchoUuid: "member-echo",
    userOrigins: [2, 3],
  },
].map(({ name, memberEchoUuid, userOrigins }) => {
  // The Claude 2.1.330 interrupt capture uses the member echo UUID in
  // mergedSendUuids. The verifier's variant changes only that echo UUID.
  const nativeUuid = "00000000-0000-4000-8000-000000000001";
  const canonicalUuid = "00000000-0000-4000-8000-000000000002";
  const nonce =
    memberEchoUuid === nativeUuid ? nativeUuid : "member-browser-nonce";
  const operations = stampHistoryOperations(
    [
      {
        kind: "unconfirmed",
        seq: 1,
        event: { ...user("member"), pending: true },
        browserNonce: nonce,
        correlationId: nonce,
        nativeUuid,
      },
      {
        kind: "event",
        seq: 2,
        ts: 2,
        event: {
          ...user("member"),
          uuid: memberEchoUuid,
          browser_nonce: nonce,
          is_replay: true,
        },
      },
      {
        kind: "event",
        seq: 3,
        ts: 3,
        event: {
          ...user("member\ncanonical"),
          uuid: canonicalUuid,
          is_replay: true,
        },
      },
      {
        kind: "event",
        seq: 4,
        ts: 4,
        event: {
          type: "user_message/merged",
          uuid: canonicalUuid,
          merged_uuids: [nativeUuid],
        },
      },
      {
        kind: "event",
        seq: 5,
        ts: 5,
        event: { ...user("late member"), uuid: nativeUuid },
      },
    ],
    "claude",
  );
  return {
    name,
    driver: "claude" as const,
    allSplits: true,
    operations,
    userOrigins,
  };
});

export const rowBoundaryStreams: {
  name: string;
  driver: TaskState["driver"];
  allSplits?: boolean;
  operations: HistoryOperation[];
  userOrigins?: number[];
}[] = [
  fixture("standalone run owner for a backgrounding-only update", "claude", [
    { type: "task/started", task_id: "standalone" },
    user("window-start"),
    { type: "task/updated", task_id: "standalone", is_backgrounded: true },
  ]),
  fixture("launcher owner for an empty update", "codex", [
    start("launcher", "tool_use"),
    { type: "task/started", task_id: "run", tool_use_id: "launcher" },
    stop(),
    user("window-start"),
    { type: "task/updated", task_id: "run", extras: {} },
  ]),
  ...seeded,
  echoBeforeReceiptStream,
  unconfirmedStderrStream,
  confirmedEchoStream,
  ...enqueueStreams,
  lateClaudeMergeStream,
  heldClaudeMergeStream,
  ...claudeMergeIdentityStreams,
  fixture(
    "Claude retraction names a pre-window reply",
    "claude",
    [
      user("first-user"),
      start("withdrawn-reply"),
      stop(undefined, "withdrawn"),
      user("next-user"),
      { type: "turn/retracted", uuids: ["withdrawn"], notice: diagnostic },
      start("next-reply"),
      stop(),
    ],
    { allSplits: true },
  ),
  ...[0, 42, 673].map(composedStream),
  fixture("split nested row with a repeated start", "copilot", [
    start("launcher", "tool_use"),
    stop(),
    start("child", "text", "launcher"),
    user("root-user"),
    start("root-reply"),
    start("child", "text", "launcher"),
    {
      type: "item/delta",
      item_id: "child",
      delta_type: "text_delta",
      content: "child delta",
    },
    start("child-tool", "tool_use", "launcher"),
    ...finishTool("child-tool", "launcher"),
    stop(),
  ]),
  fixture("Copilot live turn end", "copilot", [
    user("first-user"),
    start("launcher", "tool_use"),
    start("nested", "text", "launcher"),
    complete("nested"),
    stop("launcher"),
    stop(undefined, "root-uuid"),
    result,
    ...secondReply,
  ]),
  fixture("Claude interrupt", "claude", [
    user("first-user"),
    start("partial-reply"),
    complete("partial-reply"),
    stop(),
    { ...result, subtype: "error_during_execution", is_error: true },
    ...secondReply,
  ]),
  fixture("Copilot live ID-less idle", "copilot", [
    user("first-user"),
    start("launcher", "tool_use"),
    stop(),
    start("first-reply"),
    start("nested", "text", "launcher"),
    complete("first-reply"),
    stop("launcher"),
    result,
    ...secondReply,
  ]),
  fixture("root result with an unrelated nested stream", "copilot", [
    user("first-user"),
    start("launcher", "tool_use"),
    stop(),
    start("first-reply"),
    start("nested", "text", "launcher"),
    result,
    ...secondReply,
    stop("launcher"),
  ]),
  fixture("Copilot history with an outstanding nested tool", "copilot", [
    user("first-user"),
    start("launcher", "tool_use"),
    start("unfinished-tool", "tool_use", "launcher"),
    complete("unfinished-tool"),
    stop("launcher"),
    result,
    ...secondReply,
  ]),
  fixture("Copilot history with unscoped child text", "copilot", [
    user("first-user"),
    start("first-reply"),
    complete("first-reply"),
    stop(undefined, "first-reply"),
    start("launcher", "tool_use"),
    start("nested-tool", "tool_use", "launcher"),
    ...finishTool("nested-tool", "launcher"),
    start("unscoped-child-text"),
    complete("unscoped-child-text"),
    stop(undefined, "child-uuid"),
    ...finishTool("launcher"),
    result,
    ...secondReply,
  ]),
  fixture(
    "stderr across a fully abandoned assistant row",
    "claude",
    [
      stderr("before cut"),
      start("abandoned"),
      abandon("abandoned"),
      stop(),
      stderr("inside window"),
      start("survivor"),
      stop(),
    ],
    { allSplits: true },
  ),
  fixture(
    "stderr across a standalone task notification",
    "claude",
    [
      { type: "task/started", task_id: "background" },
      user("visible-user"),
      stderr("first warning"),
      { type: "task/notification", task_id: "background", status: "completed" },
      stderr("second warning"),
    ],
    { allSplits: true },
  ),
  fixture("Claude complete abandonment", "claude", [
    user("first-user"),
    start("abandoned-one"),
    start("abandoned-two"),
    abandon("abandoned-one"),
    abandon("abandoned-two"),
    stop(),
    ...secondReply,
  ]),
  fixture("Claude partial abandonment", "claude", [
    user("first-user"),
    start("kept-one"),
    complete("kept-one"),
    start("abandoned-two"),
    abandon("abandoned-two"),
    stop(),
    ...secondReply,
  ]),
  fixture("system rows across a nested stream", "codex", [
    start("old-launcher", "tool_use"),
    start("second-old-launcher", "tool_use"),
    start("prefix-nested", "text", "old-launcher"),
    stop(),
    user("open-root-user"),
    start("open-root"),
    stderr("open first"),
    start("suffix-nested", "text", "second-old-launcher"),
    stderr("open second"),
    { type: "turn/delta", parent_tool_use_id: "old-launcher", uuid: "child" },
    delta,
    unknown,
    notice,
    diagnostic,
    { type: "turn/retracted", uuids: ["child"], notice: diagnostic },
    stop(),
    stop("second-old-launcher"),
    stderr("closed first"),
    user("nested-user", "old-launcher"),
    stderr("closed second"),
    delta,
    unknown,
    notice,
    diagnostic,
    { type: "turn/retracted", uuids: ["child"], notice: diagnostic },
    ...secondReply,
    stop("old-launcher"),
  ]),
  fixture("nested user while root streams", "codex", [
    start("old-launcher", "tool_use"),
    stop(),
    start("orphaned-prefix-child", "text", "old-launcher"),
    user("root-user"),
    start("root-reply"),
    user("prefix-child-user", "old-launcher"),
    start("new-launcher", "tool_use"),
    user("new-child-user", "new-launcher"),
    start("new-child", "text", "new-launcher"),
    user("late-new-child-user", "new-launcher"),
    stop("old-launcher"),
    stop("new-launcher"),
    stop(),
  ]),
];
