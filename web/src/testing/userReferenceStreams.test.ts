import { expect, it } from "vitest";
import {
  append,
  reducerStarts,
  replay,
  type HistoryOperation,
} from "../historyWindowTestHelpers";
import type { AgnosticEvent } from "../protocol";
import { makeTaskState, type TaskState } from "../types";
import { replayReferenceRecorder } from "./replayReferences";
import streams from "./user-reference-streams.json";

interface FixtureFrame {
  seq: number;
  base?: number | null;
  merge_base?: number;
  event?: object;
  unconfirmedUserEvent?: object;
  browser_nonce?: string;
  native_uuid?: string;
  correlation_id?: string;
  agent_acked?: boolean;
}

const fixtures: {
  name: string;
  driver: string;
  frames: FixtureFrame[];
  origins: number[];
  allCuts?: boolean;
}[] = streams;

const invalid = fixtures.find(
  ({ name }) => name === "Merge with no confirmed echo",
)!;

it.each(fixtures.filter((stream) => stream !== invalid))(
  "$name has the expected bases and surviving rows",
  (stream) => {
    const recorder = replayReferenceRecorder(stream.driver);
    const operations = stream.frames.map((frame): HistoryOperation => {
      const { seq } = frame;
      if (frame.unconfirmedUserEvent) {
        expect(
          recorder.recordReceipt(seq, {
            event: frame.unconfirmedUserEvent as AgnosticEvent,
            agentAcked: frame.agent_acked,
            browserNonce: frame.browser_nonce,
            nativeUuid: frame.native_uuid,
            correlationId: frame.correlation_id,
          }),
        ).toBe(frame.base);
        return {
          kind: "unconfirmed",
          seq,
          event: frame.unconfirmedUserEvent as AgnosticEvent,
          browserNonce: frame.browser_nonce,
          correlationId: frame.correlation_id,
          nativeUuid: frame.native_uuid,
          agentAcked: frame.agent_acked,
          base: frame.base,
        };
      }
      const event = frame.event as AgnosticEvent;
      const refs =
        frame.base === undefined
          ? undefined
          : {
              base: frame.base,
              ...(frame.merge_base !== undefined && {
                mergeBase: frame.merge_base,
              }),
            };
      expect(recorder.emit(event, seq)).toEqual(refs);
      return {
        kind: "event",
        seq,
        ts: seq,
        event,
        refs,
      };
    });

    const initial = {
      ...makeTaskState(1),
      driver: stream.driver as TaskState["driver"],
    };
    const cuts = stream.allCuts
      ? operations.map(({ seq }) => seq)
      : [0, ...reducerStarts(initial, operations)];
    for (const cut of cuts) {
      const expected = stream.origins.filter((origin) => origin >= cut);
      const cutIndex = operations.findIndex((op) => op.seq >= cut);
      for (let split = cutIndex + 1; split <= operations.length; split++) {
        const prefix = replay(initial, operations.slice(0, split), cut);
        const state = append(prefix, operations.slice(split));
        expect(
          state.messages
            .filter((row) => row.type === "user")
            .map((row) => row.originSeq),
          `cut ${cut}, split ${split}`,
        ).toEqual(expected);
      }
    }
  },
);

it("rejects a null canonical base when only a receipt and pending start match", () => {
  const recorder = replayReferenceRecorder(invalid.driver);
  const [receipt, pending, merge] = invalid.frames;
  recorder.recordReceipt(receipt!.seq, {
    event: receipt!.unconfirmedUserEvent as AgnosticEvent,
    browserNonce: receipt!.browser_nonce,
    nativeUuid: receipt!.native_uuid,
  });
  recorder.emit(pending!.event as AgnosticEvent, pending!.seq);
  expect(() =>
    recorder.emit(merge!.event as AgnosticEvent, merge!.seq),
  ).toThrow(/null base/);
});

it("stamps a context owner and anchor after the user row is re-originated", () => {
  const recorder = replayReferenceRecorder("claude");
  const user = {
    type: "item/started",
    item_type: "user_message",
    item_id: "user",
    uuid: "user",
  } as const;
  recorder.emit(user, 0);
  recorder.emit({ ...user, native_submission_uuid: "user" }, 1);
  expect(
    recorder.emit(
      {
        type: "agent/context",
        uuid: "context",
        category: "date",
        kind: "model_context",
        owner: { kind: "message", id: "user" },
        setup_anchor: "user",
      },
      2,
    ),
  ).toEqual({ base: 1, anchorBase: 1 });
});

it("the recorder rejects a sidechain echo attempting to replace a root canonical", () => {
  const recorder = replayReferenceRecorder("claude");
  const canonical = {
    type: "item/started",
    item_type: "user_message",
    item_id: "canonical",
    uuid: "canonical",
  } as const;
  recorder.emit(canonical, 0);
  recorder.emit(
    {
      type: "user_message/merged",
      uuid: "canonical",
      merged_uuids: ["member"],
    },
    1,
  );
  expect(() =>
    recorder.emit(
      {
        ...canonical,
        uuid: "sidechain",
        is_sidechain: true,
        native_submission_uuid: "canonical",
      },
      2,
    ),
  ).toThrow(/Sidechain echo claims a root submission/);
});
