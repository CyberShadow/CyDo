import { expect, it } from "vitest";
import {
  applyTaskControl,
  reduceTaskEvent,
  reduceUnconfirmedUserMessageIn,
  insertOptimisticUserInput,
} from "./taskFrames";
import { makeTaskState } from "./types";
import { WriteBatch } from "./writeBatch";

it.each([1000, 2000])(
  "does not search %i stored rows for an observer's optimistic nonce",
  (count) => {
    const batch = new WriteBatch();
    let task = makeTaskState(1);
    let visits = 0;
    for (let seq = 0; seq < count; seq++) {
      const row = {
        type: "item/started",
        item_type: "user_message",
        item_id: String(seq),
      } as const;
      task = reduceUnconfirmedUserMessageIn(
        batch,
        task,
        row,
        String(seq),
        undefined,
        true,
        seq,
        undefined,
        null,
      );
      const stored = task.messages.at(-1)!;
      Object.defineProperty(stored, "ackState", {
        get() {
          visits++;
          return 2;
        },
      });
    }
    batch.close();
    expect(task.messages).toHaveLength(count);
    expect(visits).toBe(0);
    task = reduceTaskEvent(
      task,
      {
        type: "item/started",
        item_type: "user_message",
        item_id: "echo",
        browser_nonce: "echo",
      },
      count,
      undefined,
      { base: null },
    );
    expect(task.messages).toHaveLength(count + 1);
    expect(visits).toBe(0);
    expect(
      applyTaskControl(task, {
        type: "cydo/submission_duplicate",
        tid: 1,
        browser_nonce: "duplicate",
        correlation_id: "duplicate",
      }),
    ).toBe(task);
    expect(
      applyTaskControl(task, {
        type: "cydo/submission_rejected",
        tid: 1,
        correlation_id: "rejected",
        kind: "session_ended",
        reason: "Rejected",
      }),
    ).toBe(task);
    expect(visits).toBe(0);
  },
);

it("measures settlement when the initiating browser owns a matching row", () => {
  function countVisits(count: number) {
    const batch = new WriteBatch();
    let task = makeTaskState(1);
    let visits = 0;
    for (let seq = 0; seq < count; seq++) {
      const nonce = String(seq);
      task = insertOptimisticUserInput(task, {
        id: `opt-${nonce}`,
        nonce,
        content: [],
      });
      task = reduceUnconfirmedUserMessageIn(
        batch,
        task,
        { type: "item/started", item_type: "user_message", item_id: nonce },
        nonce,
        undefined,
        true,
        seq,
        undefined,
        null,
      );
      const stored = task.messages.at(-1)!;
      Object.defineProperty(stored, "ackState", {
        get() {
          visits++;
          return 2;
        },
      });
      expect(task.optimisticNonces?.size).toBe(0);
    }
    batch.close();
    expect(task.messages).toHaveLength(count);
    return visits;
  }
  const small = countVisits(1000);
  const large = countVisits(2000);
  expect(small).toBe(0);
  expect(large).toBe(small);
});
