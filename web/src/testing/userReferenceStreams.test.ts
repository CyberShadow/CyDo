import {
  compareWindowIds,
  expectUniqueMessageIds,
  userReferenceIdentityDifferences,
} from "./compareWindowIds";
import type { WireReferenceFrame } from "./wireReferenceChecker";
import type { SequencedUserReceipt } from "../protocol";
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

type FixtureFrame = Omit<
  WireReferenceFrame,
  "event" | "unconfirmedUserEvent" | "echo_pending"
> &
  Partial<
    Record<
      Extract<keyof WireReferenceFrame, "event" | "unconfirmedUserEvent">,
      object
    >
  > &
  Pick<SequencedUserReceipt, "agent_acked"> & { echo_pending?: boolean };

const fixtures: {
  name: string;
  driver: string;
  frames: FixtureFrame[];
  origins: number[];
  allCuts?: boolean;
}[] = streams;

it("runs each pinned identity exception against its stream", () => {
  expect(fixtures.map(({ name }) => name)).toEqual(
    expect.arrayContaining(Object.keys(userReferenceIdentityDifferences)),
  );
});

it.each(fixtures)(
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
      const refs = recorder.emit(event, seq);
      expect(refs?.base).toBe(frame.base);
      expect(refs?.rowBase).toBe(frame.row_base);
      expect(refs?.echoPending).toBe(frame.echo_pending);
      expect(refs?.confirmedBases).toEqual(frame.confirmed_bases);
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
    compareWindowIds(
      stream.name,
      initial,
      operations,
      cuts,
      userReferenceIdentityDifferences[stream.name],
    );
    for (const cut of cuts) {
      const expected = stream.origins.filter((origin) => origin >= cut);
      const cutIndex = operations.findIndex((op) => op.seq >= cut);
      for (let split = cutIndex + 1; split <= operations.length; split++) {
        const prefix = replay(initial, operations.slice(0, split), cut);
        expectUniqueMessageIds(
          prefix,
          `${stream.name}, cut ${cut}, split ${split}`,
        );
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
  expect(() =>
    recorder.emit(
      {
        ...canonical,
        uuid: "sidechain",
        is_sidechain: true,
        native_submission_uuid: "canonical",
      },
      1,
    ),
  ).toThrow(/Sidechain echo claims a root submission/);
});
