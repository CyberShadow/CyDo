import { replayStream } from "./replayStreams";
import {
  compareWindowIds,
  generatedIdentityDifferences,
} from "./compareWindowIds";
import { describe, expect, it } from "vitest";
import {
  replay,
  reducerStarts,
  stampHistoryOperations,
  transcript,
  type HistoryOperation,
} from "../historyWindowTestHelpers";
import type { AgnosticEvent, TaskEventSeqEnvelope } from "../protocol";
import { makeTaskState } from "../types";
import fixture from "./window-reference-streams.json";

type Frame = Pick<
  TaskEventSeqEnvelope,
  "seq" | "base" | "anchor_base" | "row_base"
> &
  Record<Extract<keyof TaskEventSeqEnvelope, "event">, object>;

const streams = fixture.map(({ name, driver, frames, cuts }) => ({
  name,
  cuts,
  initial: { ...makeTaskState(1), driver },
  operations: (frames as Frame[]).map(
    ({ seq, event, base, anchor_base, row_base }): HistoryOperation => ({
      kind: "event",
      seq,
      ts: seq,
      event: event as AgnosticEvent,
      refs: { base, anchorBase: anchor_base, rowBase: row_base },
    }),
  ),
}));

describe.each(streams)("$name", ({ name, initial, operations, cuts }) => {
  it("preserves row identities", () => {
    compareWindowIds(name, initial, operations, cuts);
  });
  it.each(cuts)("matches the full transcript at cut %i", (cut) => {
    const full = replay(initial, operations, 0);
    const window = replay(initial, operations, cut);
    expect(transcript(window, cut)).toEqual(transcript(full, cut));
  });
});

const [s1, s2, s3, s4] = streams;

it("S1 keeps context on the full nested row and skips it after the opener is cut", () => {
  const { initial, operations } = s1!;
  const full = replay(initial, operations, 0);
  const window = replay(initial, operations, 3);
  expect(
    full.messages.find((row) => row.nativeId === "nested-message")
      ?.contextRecords,
  ).toEqual([operations.at(-1)!.event]);
  expect(window.messages.flatMap((row) => row.contextRecords ?? [])).toEqual(
    [],
  );
});

it("S2 preserves the owner's raw source when its nested setup anchor is cut", () => {
  const { initial, operations } = s2!;
  const setup = operations.at(-1)!.event;
  const full = replay(initial, operations, 0);
  const window = replay(initial, operations, 3);
  expect(
    full.messages.find((row) => row.nativeId === "nested-message")
      ?.setupContext,
  ).toEqual([setup]);
  expect(
    window.messages.find((row) => row.nativeId === "u")?.rawSource,
  ).toEqual([operations[3]!.event, setup]);
  expect(window.messages.flatMap((row) => row.setupContext ?? [])).toEqual([]);
});

it("S3 attaches context to a complete nested row whose launcher was cut", () => {
  const { initial, operations } = s3!;
  const window = replay(initial, operations, 2);
  expect(
    window.messages.find((row) => row.nativeId === "nested-message"),
  ).toMatchObject({
    parentToolUseId: "T",
    contextRecords: [operations.at(-1)!.event],
  });
});

it("S4 attaches context to the notice that shares a UUID with the rebuilt nested row", () => {
  const { initial, operations } = s4!;
  const window = replay(initial, operations, 3);
  const matching = window.messages.filter(
    (row) => row.nativeId === "nested-message",
  );
  expect(matching).toHaveLength(2);
  expect(matching.find((row) => !row.parentToolUseId)?.contextRecords).toEqual([
    operations.at(-1)!.event,
  ]);
  expect(
    matching.find((row) => row.parentToolUseId === "T")?.contextRecords,
  ).toBeUndefined();
});

it.each(["claude", "codex", "pi"] as const)(
  "preserves generated %s row identities",
  (driver) => {
    const initial = { ...makeTaskState(1), driver };
    const operations: HistoryOperation[] = [];
    for (const op of replayStream(driver, 42, { windowed: true })) {
      if (
        op.kind === "event" &&
        op.event.type === "item/started" &&
        op.event.item_id === "turn-3-user"
      )
        break;
      operations.push(op);
    }
    compareWindowIds(
      driver,
      initial,
      operations,
      reducerStarts(initial, operations),
      generatedIdentityDifferences,
    );
  },
);

it("settles a replay echo at every cut before assistant output", () => {
  const user = {
    type: "item/started",
    item_type: "user_message",
    item_id: "queued",
    uuid: "queued",
  } as const;
  const operations = stampHistoryOperations(
    [
      { kind: "event", seq: 0, ts: 0, event: { ...user, pending: true } },
      {
        kind: "event",
        seq: 1,
        ts: 1,
        event: {
          ...user,
          is_replay: true,
          native_submission_uuid: user.uuid,
        },
      },
    ],
    "claude",
  );
  const initial = { ...makeTaskState(1), driver: "claude" as const };
  const full = replay(initial, operations, 0);
  expect(full.messages).toMatchObject([{ originSeq: 1 }]);
  expect(full.messages[0]?.pending).toBeUndefined();
  expect(full.messages[0]?.ackState).toBeUndefined();
  for (const { seq: cut } of operations) {
    expect(
      transcript(replay(initial, operations, cut), cut),
      `cut ${cut}`,
    ).toEqual(transcript(full, cut));
  }
});
