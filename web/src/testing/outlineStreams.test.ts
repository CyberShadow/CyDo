import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect, it } from "vitest";
import { readAskUserQuestion } from "../askUserQuestion";
import {
  conversationOutline,
  outlineAnswerText,
  outlineTextPrefix,
  outlineUserBody,
} from "../conversationOutline";
import {
  replay,
  stampHistoryOperations,
  type HistoryOperation,
} from "../historyWindowTestHelpers";
import type { AgnosticEvent } from "../protocol";
import type { AskData } from "../generated/protocol";
import { makeTaskState, type TaskState } from "../types";
import askVectors from "./ask-user-question-vectors.json";
import askComments from "./ask-comment-vectors.json";
import users from "./user-reference-streams.json";
import windows from "./window-reference-streams.json";
import { replayReferenceRecorder } from "./replayReferences";
import { rowBoundaryStreams } from "./rowBoundaryStreams";

type Driver = NonNullable<TaskState["driver"]>;
type Stream = {
  name: string;
  driver: Driver;
  operations: HistoryOperation[];
  stored?: ReadonlyMap<number, { event: object }>;
};
type Frame = {
  seq: number;
  event?: object;
  unconfirmedUserEvent?: object;
  browser_nonce?: string;
  native_uuid?: string;
  correlation_id?: string;
  agent_acked?: boolean;
};

function fixtureOperations(frames: Frame[], driver: Driver) {
  return stampHistoryOperations(
    frames.map(
      (frame): HistoryOperation =>
        frame.unconfirmedUserEvent
          ? {
              kind: "unconfirmed",
              seq: frame.seq,
              event: frame.unconfirmedUserEvent as AgnosticEvent,
              browserNonce: frame.browser_nonce,
              nativeUuid: frame.native_uuid,
              correlationId: frame.correlation_id,
              agentAcked: frame.agent_acked,
            }
          : {
              kind: "event",
              seq: frame.seq,
              ts: frame.seq,
              event: frame.event as AgnosticEvent,
            },
    ),
    driver,
  );
}

function captureStream({ name, driver, operations, stored }: Stream) {
  const state = replay(
    { ...makeTaskState(1), driver, configuredDriver: driver },
    operations,
    0,
  );
  const rows = new Map(state.messages.map((row) => [row.id, row]));
  const entries = conversationOutline(state).flatMap((entry) => {
    const row = rows.get(entry.messageKey!)!;
    const block = entry.blockKey
      ? state.blocks.get(entry.blockKey)!
      : undefined;
    const origin = (block ?? row).originSeq;
    expect(origin, name).toBeDefined();
    if (block?.type === "tool_use" && !block.ask?.questions?.length) return [];
    const kind = !block
      ? "user"
      : block.type === "text"
        ? "agent"
        : entry.questionCount
          ? "question"
          : "answer";
    const ask = block && readAskUserQuestion(block);
    const label = entry.cydoLabel ?? "";
    const userBody = outlineUserBody(row);
    const text = !block
      ? entry.cydoLabelIsPreview
        ? label
        : userBody.text
      : block.type === "text"
        ? block.text
        : entry.questionCount
          ? ask!.questions[0]!.question
          : outlineAnswerText(ask!);
    if (block) expect(row.originSeq, name).toBeDefined();
    return [
      {
        origin,
        kind,
        text: outlineTextPrefix(text),
        label,
        label_is_preview: entry.cydoLabelIsPreview ?? false,
        markdown:
          kind === "agent" ||
          kind === "question" ||
          (kind === "user" && !entry.cydoLabelIsPreview && userBody.markdown),
        steering: kind === "user" && !!row.isSteering,
        synthetic: kind === "user" && !!row.isSynthetic,
        native_origin: kind === "user" ? row.nativeOrigin : undefined,
        question_count: entry.questionCount ?? 0,
        row: block ? row.originSeq : undefined,
      },
    ];
  });
  const envelopes = operations.flatMap((op) => {
    if (op.kind === "boundary") return [];
    const envelope =
      op.kind === "event"
        ? { event: op.event }
        : {
            unconfirmedUserEvent: op.event,
            browser_nonce: op.browserNonce,
            native_uuid: op.nativeUuid,
            correlation_id: op.correlationId,
            agent_acked: op.agentAcked,
          };
    return [{ seq: op.seq, envelope, stored: stored?.get(op.seq) }];
  });
  return { name, driver, envelopes, entries };
}

function textStart(item_id: string, text: string): AgnosticEvent {
  return { type: "item/started", item_type: "text", item_id, text };
}

const textEvents: AgnosticEvent[] = [
  textStart("kept", "  leading\t"),
  textStart("kept", "duplicate"),
  {
    type: "item/delta",
    item_id: "kept",
    delta_type: "output_delta",
    content: "output",
  },
  {
    type: "item/delta",
    item_id: "kept",
    delta_type: "stdin_delta",
    content: "stdin",
  },
  {
    type: "item/delta",
    item_id: "kept",
    delta_type: "text_delta",
    content: "x".repeat(501),
  },
  {
    type: "item/delta",
    item_id: "kept",
    delta_type: "text_delta",
    content: "🦊 tail",
  },
  textStart("suggestion", "Try <suggestion>next</suggestion>."),
  textStart("whitespace", " \uFEFF\n"),
  textStart("replaced", "old"),
  { type: "item/completed", item_id: "replaced", text: "new\ntext" },
  textStart("emptied", "old"),
  { type: "item/completed", item_id: "emptied", text: "" },
  textStart("abandoned", "started"),
  { type: "item/abandoned", item_id: "abandoned" },
  { type: "turn/stop" },
  { type: "item/started", item_type: "text", item_id: "textless" },
  {
    type: "item/delta",
    item_id: "textless",
    delta_type: "text_delta",
    content: "started by delta",
  },
  { type: "turn/stop" },
  textStart("late-sidechain", "hidden"),
  { type: "turn/stop", is_sidechain: true },
];

const textStream: Stream = {
  name: "text deltas, duplicate starts, completion, abandonment and row scope",
  driver: "claude",
  operations: fixtureOperations(
    textEvents.map((event, seq) => ({ seq, event })),
    "claude",
  ),
};

const receiptEvent = {
  type: "item/started",
  item_type: "user_message",
  item_id: "receipt",
  pending: true,
  text: "submitted body",
} satisfies AgnosticEvent;
const receipt = {
  seq: 0,
  browser_nonce: "submission",
  unconfirmedUserEvent: receiptEvent,
};
const steering = {
  seq: 1,
  event: {
    type: "user_message/consumed",
    uuid: "agent-message",
    correlation_id: receipt.browser_nonce,
    consumed_as: "steering",
  } satisfies AgnosticEvent,
};

const reminderLabel = "Post-compaction task mode reminder";
const reminderText = `[SYSTEM: ${reminderLabel}]\n\nPrivate fixture\n\n[/SYSTEM]`;
const reminderBlocks = [{ type: "text", text: reminderText }];
const reminderMeta = [{ label: reminderLabel }];

// The D replay parity test uses the fixture template Context: {{ message }}.
const followUpLabel = "Follow-up from parent task";
const followUpBody = "Follow-up details";
const followUpText = `[SYSTEM: Follow-up question from parent task (qid=1)]\n\nContext: ${followUpBody}\n\n[/SYSTEM]`;
const followUpMeta = [
  {
    label: followUpLabel,
    vars: { message: followUpBody },
    bodyVar: "message",
    bodyMarkdown: true,
    tid: 5,
  },
];

const plainOutline = { text: "", label: "", label_is_preview: false };
const reminderOutline = {
  text: reminderLabel,
  label: reminderLabel,
  label_is_preview: true,
};
const normalizationCases = [
  ...[
    { name: "text", fields: { text: reminderText } },
    { name: "result", fields: { result: reminderText } },
    {
      name: "string content with text_delta",
      fields: { delta_type: "text_delta", content: reminderText },
    },
    {
      name: "wrapped string content",
      fields: { message: { content: reminderText } },
    },
    { name: "content blocks", fields: { content: reminderBlocks } },
    {
      name: "wrapped content blocks",
      fields: { message: { content: reminderBlocks } },
    },
  ].map(({ name, fields }) => ({
    name: `normalizes system text from ${name}`,
    fields,
    appendedMeta: reminderMeta,
    expected: reminderOutline,
  })),
  {
    name: "extracts follow-up body from params.item.text",
    fields: { params: { item: { text: followUpText } } },
    appendedMeta: [
      { ...followUpMeta[0]!, source_event: { qid: 1, event: "question_sent" } },
    ],
    expected: {
      text: followUpBody,
      label: `${followUpLabel} 5`,
      label_is_preview: false,
    },
  },
  {
    name: "ignores pending system text",
    fields: { pending: true, text: reminderText },
    expected: null,
  },
  {
    name: "prefers plain text over system content blocks",
    fields: { text: "Plain text", content: reminderBlocks },
    expected: { ...plainOutline, text: reminderText },
  },
  {
    name: "preserves explicit null meta on a post-compaction reminder",
    fields: { meta: null, content: reminderBlocks },
    expected: { ...plainOutline, text: reminderText },
  },
  {
    name: "preserves legacy meta on a post-compaction reminder",
    fields: { meta: [{ codex: true }], content: reminderBlocks },
    expected: plainOutline,
  },
  {
    name: "preserves existing CyDo meta on a post-compaction reminder",
    fields: { meta: followUpMeta, content: reminderBlocks },
    expected: {
      text: followUpBody,
      label: `${followUpLabel} 5`,
      label_is_preview: false,
    },
  },
].map(({ name, fields, appendedMeta, expected }) => {
  const event = { type: "item/started", item_type: "user_message", ...fields };
  const framed = appendedMeta ? { ...event, meta: appendedMeta } : event;
  const stream: Stream = {
    name,
    driver: "claude",
    operations: fixtureOperations([{ seq: 0, event: framed }], "claude"),
    stored: new Map([[0, { event }]]),
  };
  return { stream, expected };
});

it.each(normalizationCases)("$stream.name", ({ stream, expected }) => {
  expect(captureStream(stream).entries).toMatchObject([
    ...(expected ? [{ kind: "user", origin: 0, ...expected }] : []),
  ]);
});

const receiptCases = [
  {
    name: "receipt preserves system-framed text without a label",
    frames: [
      {
        ...receipt,
        unconfirmedUserEvent: { ...receiptEvent, text: reminderText },
      },
      steering,
    ],
    expected: {
      ...plainOutline,
      origin: 0,
      text: reminderText,
      steering: true,
    },
  },
  {
    name: "steering by receipt nonce without an echo",
    frames: [receipt, steering],
    expected: { origin: 0, text: "submitted body", label: "", steering: true },
  },
  {
    name: "matched echo inherits receipt label and body",
    frames: [
      {
        ...receipt,
        unconfirmedUserEvent: {
          ...receiptEvent,
          meta: [
            {
              label: "Submitted command",
              bodyVar: "body",
              vars: { body: "submitted details" },
            },
          ],
        },
      },
      {
        seq: 1,
        event: {
          type: "item/started",
          item_type: "user_message",
          item_id: "echo",
          uuid: "echo",
          browser_nonce: receipt.browser_nonce,
          content: [{ type: "text", text: "agent echo body" }],
        } satisfies AgnosticEvent,
      },
    ],
    expected: {
      origin: 1,
      text: "submitted details",
      label: "Submitted command",
      label_is_preview: false,
      steering: false,
    },
  },
  {
    name: "label-only receipt metadata survives steering promotion",
    frames: [
      {
        ...receipt,
        unconfirmedUserEvent: {
          ...receiptEvent,
          meta: [{ label: "Steering command" }],
        },
      },
      steering,
    ],
    expected: {
      origin: 0,
      text: "Steering command",
      label: "Steering command",
      label_is_preview: true,
      steering: true,
    },
  },
].map(({ name, frames, expected }) => ({
  stream: {
    name,
    driver: "claude" as const,
    operations: fixtureOperations(frames, "claude"),
  },
  expected,
}));

it.each(receiptCases)("$stream.name", ({ stream, expected }) => {
  expect(captureStream(stream).entries).toMatchObject([
    { kind: "user", ...expected },
  ]);
});

const nativeOriginCases = (
  [
    ["start", "peer"],
    ["consumption", "coordinator"],
    ["late update", "task-notification"],
  ] as const
).map(([source, nativeOrigin]) => {
  const events: AgnosticEvent[] = [
    {
      type: "item/started",
      item_type: "user_message",
      item_id: "queued-42",
      uuid: "enqueue-42",
      text: "Native user message",
      ...(source === "start"
        ? { native_origin: nativeOrigin }
        : { pending: true }),
    },
  ];
  if (source === "consumption") {
    events.push({
      type: "user_message/consumed",
      uuid: "enqueue-42",
      native_uuid: "native-42",
      consumed_as: "steering",
      native_origin: nativeOrigin,
    });
  }
  if (source === "late update") {
    events.push(
      {
        type: "item/started",
        item_type: "user_message",
        item_id: "echo-42",
        uuid: "echo-42",
        native_submission_uuid: "enqueue-42",
        text: "Native user message",
      },
      {
        type: "user_message/origin",
        uuid: "echo-42",
        native_uuid: "enqueue-42",
        native_origin: nativeOrigin,
      },
    );
  }
  return {
    stream: {
      name: `native origin from ${source}`,
      driver: "claude" as const,
      operations: fixtureOperations(
        events.map((event, seq) => ({ seq, event })),
        "claude",
      ),
    },
    nativeOrigin,
    origin: source === "late update" ? 1 : 0,
  };
});

it.each(nativeOriginCases)(
  "$stream.name",
  ({ stream, nativeOrigin, origin }) => {
    expect(captureStream(stream).entries).toMatchObject([
      { kind: "user", origin, native_origin: nativeOrigin },
    ]);
  },
);

it("adds an outline entry when a textless start receives its first delta", () => {
  expect(captureStream(textStream).entries).toContainEqual(
    expect.objectContaining({ kind: "agent", text: "started by delta" }),
  );
});

const userTextEvents: AgnosticEvent[] = [
  {
    type: "item/started",
    item_type: "user_message",
    item_id: "body",
    content: [{ type: "text", text: "internal template" }],
    meta: [
      {
        label: "With body",
        bodyVar: "body",
        vars: { body: "  input\ntext " },
      },
    ],
    is_synthetic: true,
  },
  {
    type: "item/started",
    item_type: "user_message",
    item_id: "label",
    content: [{ type: "text", text: "internal template" }],
    meta: [
      {
        label: "  Label only\n",
        bodyVar: "body",
        vars: { body: "\uFEFF\t" },
      },
    ],
    is_steering: true,
    is_synthetic: true,
  },
  {
    type: "item/started",
    item_type: "user_message",
    item_id: "plain",
    content: [
      { type: "text", text: "first\n" },
      { type: "text", text: " second" },
    ],
  },
  {
    type: "item/started",
    item_type: "user_message",
    item_id: "meta",
    content: [{ type: "text", text: "hidden meta" }],
    is_meta: true,
  },
  {
    type: "item/started",
    item_type: "user_message",
    item_id: "compact",
    content: [{ type: "text", text: "hidden summary" }],
    isCompactSummary: true,
  },
];

function askStream(
  name: string,
  vector: { driver: Driver; events: object[]; expected: unknown },
): Stream {
  const { driver } = vector;
  const recorder = replayReferenceRecorder(driver);
  const { questions, answers, comment } = vector.expected as AskData;
  return {
    name,
    driver,
    operations: vector.events.map((raw, seq): HistoryOperation => {
      const event = raw as AgnosticEvent;
      const ask =
        (event.type === "item/started" || event.type === "item/completed") &&
        event.input
          ? { questions }
          : event.type === "item/result" && answers
            ? { answers, comment }
            : undefined;
      return {
        kind: "event",
        event,
        seq,
        ts: seq,
        refs: recorder.emit(event, seq, ask),
      };
    }),
  };
}

const structuredAsk = askVectors.find(({ name }) => name === "structured")!;
const openAskEvents = structuredAsk.events.filter(
  ({ type }) => type !== "item/completed",
);
const stop: AgnosticEvent = { type: "turn/stop" };
const result: AgnosticEvent = {
  type: "turn/result",
  subtype: "success",
  is_error: false,
  num_turns: 1,
  duration_ms: 1,
  usage: { input_tokens: 1, output_tokens: 1 },
};
const denied: AgnosticEvent = {
  type: "item/denied",
  item_id: openAskEvents[0]!.item_id,
  by: "settingsRule",
};
const askBoundaryCases = [
  { name: "before the turn boundary", tail: [], showAnswer: true },
  { name: "after turn/stop", tail: [stop], showAnswer: true },
  { name: "after turn/result", tail: [result], showAnswer: true },
  { name: "denied before turn/stop", tail: [denied, stop], showAnswer: false },
].map(({ name, tail, showAnswer }) => ({
  name,
  stream: askStream(`AskUserQuestion without item/completed ${name}`, {
    ...structuredAsk,
    events: [...openAskEvents, ...tail],
  }),
  showAnswer,
}));

it.each(askBoundaryCases)("$name", ({ stream, showAnswer }) => {
  const { entries } = captureStream(stream);
  expect(
    entries.map(({ kind, text, question_count }) => ({
      kind,
      text,
      question_count,
    })),
  ).toEqual([
    { kind: "question", text: "Which regions?", question_count: 2 },
    ...(showAnswer
      ? [
          {
            kind: "answer",
            text: "East, Central · West · After\nreview",
            question_count: 0,
          },
        ]
      : []),
  ]);
});

it("captures raw outline entries from full reference-stream replays", () => {
  const streams: Stream[] = [
    ...[...windows, ...users].map(({ name, driver, frames }) => ({
      name,
      driver,
      operations: fixtureOperations(frames, driver),
    })),
    ...rowBoundaryStreams.map((stream) => ({
      ...stream,
      driver: stream.driver!,
    })),
    ...[...askVectors, ...askComments].map((vector) =>
      askStream(`AskUserQuestion ${vector.name}`, vector),
    ),
    ...askBoundaryCases.map(({ stream }) => stream),
    {
      name: "canonical user bodies and label fallback",
      driver: "claude",
      operations: fixtureOperations(
        userTextEvents.map((event, seq) => ({ seq, event })),
        "claude",
      ),
    },
    ...normalizationCases.map(({ stream }) => stream),
    ...receiptCases.map(({ stream }) => stream),
    ...nativeOriginCases.map(({ stream }) => stream),
    textStream,
  ];
  const captured = streams.map(captureStream);
  expect(
    new Set(captured.flatMap(({ entries }) => entries.map(({ kind }) => kind))),
  ).toEqual(new Set(["user", "agent", "question", "answer"]));
  const directory = process.env.CYDO_REFERENCE_STREAMS_OUT;
  if (directory) {
    writeFileSync(
      join(directory, "outline-streams.jsonl"),
      captured.map((stream) => JSON.stringify(stream) + "\n").join(""),
    );
  }
});
