import { describe, expect, it } from "vitest";
import { resetTaskForReload } from "../historyReplayReset";
import { applyRecoveredInputDraft } from "../ordinaryDraftStore";
import { applyTaskControl, enqueueHistoryRequest } from "../taskFrames";
import { makeTaskState } from "../types";

describe("applyRecoveredInputDraft", () => {
  it("does not coalesce a post-reload submission with removed messages", () => {
    expect(
      applyRecoveredInputDraft(
        'Please reply with "second-reply"\n\nstall session',
        'Please reply with "third-reply"',
        false,
      ),
    ).toBe('Please reply with "third-reply"');
  });

  it("restores a removed submitted message into an empty input", () => {
    expect(applyRecoveredInputDraft("restored", "", false)).toBe("restored");
  });

  it("keeps a prompt recovered at replay end after consuming Unsend recovery", () => {
    const unsent = "Unsent follow-up";
    const omitted = "Prompt missing from replay";
    const task = resetTaskForReload({ ...makeTaskState(1), driver: "claude" }, [
      { text: omitted, identities: ["omitted-prompt"] },
    ]);
    const replaying = applyTaskControl(enqueueHistoryRequest(task, "replace"), {
      type: "task_history_start",
      tid: 1,
      total: 0,
      window_start: 0,
      history_length: 0,
      user_before_window: false,
    });

    const confirmedUnsend = { ...replaying, inputDraft: unsent };
    const composer = applyRecoveredInputDraft(
      confirmedUnsend.inputDraft,
      "",
      false,
    );
    expect(composer).toBe(unsent);
    const replayed = applyTaskControl(
      { ...confirmedUnsend, inputDraft: undefined },
      { type: "task_history_end", tid: 1 },
    );
    expect(replayed.inputDraft).toBe(omitted);
    expect(applyRecoveredInputDraft(replayed.inputDraft!, composer, true)).toBe(
      `${unsent}\n\n${omitted}`,
    );
  });

  it("appends an Unsend recovery after a prompt recovered by replay", () => {
    const omitted = "Prompt missing from replay";
    const unsent = "Unsent follow-up";
    const composer = applyRecoveredInputDraft(omitted, "", false);

    expect(applyRecoveredInputDraft(unsent, composer, true)).toBe(
      `${omitted}\n\n${unsent}`,
    );
  });

  it("keeps an identical recovery only once", () => {
    const recovered = "Restored prompt";

    expect(applyRecoveredInputDraft(recovered, recovered, true)).toBe(
      recovered,
    );
  });
});
