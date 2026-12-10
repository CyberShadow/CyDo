import { describe, expect, it, vi } from "vitest";
import { resetTaskForReload } from "../historyReplayReset";
import {
  applyRecoveredInputDraft,
  createOrdinaryDraftStore,
} from "../ordinaryDraftStore";
import {
  acknowledgeRecoveredDrafts,
  appendRecoveredDraft,
  applyTaskControl,
  enqueueHistoryRequest,
} from "../taskFrames";
import { makeTaskState } from "../types";

describe("applyRecoveredInputDraft", () => {
  it.each(["", " \n\t "])(
    "restores a prompt into a blank composer (%j)",
    (current) => {
      expect(applyRecoveredInputDraft("Restored prompt\n", current)).toBe(
        "Restored prompt\n",
      );
    },
  );

  it.each([
    ["Recovered prompt", "User draft", "Recovered prompt\n\nUser draft"],
    ["First\r\nsecond", "\r\nUser\rdraft", "First\nsecond\n\nUser\ndraft"],
    [
      " Recovered prompt\n\t ",
      "\n\t User draft ",
      " Recovered prompt\n\nUser draft ",
    ],
  ])("prepends %j to the current draft %j", (recovered, current, expected) => {
    expect(applyRecoveredInputDraft(recovered, current)).toBe(expected);
  });

  it("prepends a prompt recovered at replay end after consuming Unsend recovery", () => {
    const unsent = "Unsent follow-up";
    const omitted = "Prompt missing from replay";
    const task = resetTaskForReload({ ...makeTaskState(1), driver: "claude" }, [
      { text: omitted, identities: ["omitted-prompt"] },
    ]);
    const replaying = applyTaskControl(enqueueHistoryRequest(task, "replace"), {
      type: "task_history_start",
      outline: [],
      tid: 1,
      total: 0,
      window_start: 0,
      history_length: 0,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });

    const confirmedUnsend = appendRecoveredDraft(replaying, unsent);
    const store = createOrdinaryDraftStore();
    store.ensure(confirmedUnsend.uuid, "");
    store.recover(confirmedUnsend.uuid, confirmedUnsend.recoveredDrafts);
    expect(store.read(confirmedUnsend.uuid)).toBe(unsent);
    const replayed = applyTaskControl(
      acknowledgeRecoveredDrafts(confirmedUnsend, 1),
      { type: "task_history_end", tid: 1 },
    );
    expect(replayed.recoveredDrafts).toEqual([{ seq: 2, text: omitted }]);
    store.recover(replayed.uuid, replayed.recoveredDrafts);
    expect(store.read(replayed.uuid)).toBe(`${omitted}\n\n${unsent}`);
  });

  it("compares normalized line endings before deduplicating", () => {
    expect(applyRecoveredInputDraft("First\r\nsecond", " First\rsecond ")).toBe(
      " First\nsecond ",
    );
  });

  it.each(["Restored prompt", " \nRestored prompt\t "])(
    "keeps the existing draft %j when it matches the recovery",
    (current) => {
      expect(applyRecoveredInputDraft("Restored prompt", current)).toBe(
        current,
      );
    },
  );
});

it("applies sequenced recoveries once for the lifetime of a draft entry", () => {
  const store = createOrdinaryDraftStore();
  const taskUuid = "task";
  const listener = vi.fn();
  const first = { seq: 1, text: "First" };
  const second = { seq: 2, text: "Second" };
  store.ensure(taskUuid, "");
  store.register(taskUuid, listener);
  listener.mockClear();

  expect(store.recover(taskUuid, [first, second])).toBe(true);
  expect(store.recover(taskUuid, [first, second])).toBe(false);
  expect(store.read(taskUuid)).toBe("Second\n\nFirst");
  expect(listener).toHaveBeenCalledExactlyOnceWith("Second\n\nFirst");

  store.retire(taskUuid);
  store.ensure(taskUuid, "");
  store.recover(taskUuid, [first]);
  expect(store.read(taskUuid)).toBe("First");
});
