import { describe, expect, it } from "vitest";
import { resetTaskForReload } from "../historyReplayReset";
import { prepend } from "../composerModel";
import {
  acknowledgeRecoveredDrafts,
  appendRecoveredDraft,
  applyTaskControl,
  enqueueHistoryRequest,
} from "../taskFrames";
import { makeTaskState } from "../types";

describe("prepend", () => {
  it.each(["", " \n\t "])(
    "restores a prompt into a blank composer (%j)",
    (current) => {
      expect(prepend("Restored prompt\n", current)).toBe("Restored prompt\n");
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
    expect(prepend(recovered, current)).toBe(expected);
  });

  it("keeps a replay omission available after acknowledging Unsend recovery", () => {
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
    expect(confirmedUnsend.recoveredDrafts).toEqual([{ seq: 1, text: unsent }]);
    const replayed = applyTaskControl(
      acknowledgeRecoveredDrafts(confirmedUnsend, 1),
      { type: "task_history_end", tid: 1 },
    );
    expect(replayed.recoveredDrafts).toEqual([{ seq: 2, text: omitted }]);
  });

  it("normalizes line endings on both sides and retains identical text", () => {
    expect(prepend("First\r\nsecond", " First\rsecond ")).toBe(
      "First\nsecond\n\nFirst\nsecond ",
    );
  });
});
