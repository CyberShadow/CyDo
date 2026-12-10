import { expect, it } from "vitest";
import type { ItemStartedEvent } from "./protocol";
import {
  reduceTaskEvent,
  applyTaskControl,
  enqueueHistoryRequest,
  historyBusy,
  settleHistoryRequestError,
  stagesHistoryReplay,
} from "./taskFrames";
import { makeTaskState, type TaskState } from "./types";

const tid = 1;
const end = { type: "task_history_end", tid } as const;
const reload = { type: "task_reload", tid, reason: "exit" } as const;
const prompt = "Check replay";
const existingDraft = "Keep composing";
const userEvent: ItemStartedEvent = {
  type: "item/started",
  item_type: "user_message",
  item_id: "user-1",
  correlation_id: "submission-1",
  content: [{ type: "text", text: prompt }],
};
const removedPrompt = "Undo this prompt";
const anchoredUser: ItemStartedEvent = {
  ...userEvent,
  item_id: "removed-user",
  correlation_id: "removed-submission",
  content: [{ type: "text", text: removedPrompt }],
  history_boundary: { kind: "user", anchor: "undo-here" },
};
const undo = {
  type: "task_reload",
  tid,
  reason: "undo",
  undo_anchor: "undo-here",
} as const;

function start(task: TaskState, windowStart = 0, total = 0): TaskState {
  return applyTaskControl(task, {
    type: "task_history_start",
    outline: [],
    tid,
    total,
    window_start: windowStart,
    history_length: windowStart + total,
    user_before_window: windowStart > 0,
    epoch: "test-epoch",
    generation: 1,
  });
}

function preview(): TaskState {
  const task = enqueueHistoryRequest(makeTaskState(tid), "replace");
  return applyTaskControl(start(task, 4), end);
}

function beforeReload(): TaskState {
  return reduceTaskEvent(
    {
      ...preview(),
      driver: "codex",
      recoveredDrafts: [{ seq: 1, text: existingDraft }],
      recoveredDraftSeq: 1,
    },
    { ...userEvent, pending: true },
  );
}

it("keeps history busy after the earlier workspace error and stages a later expansion", () => {
  const loaded = preview();
  const outstanding = enqueueHistoryRequest(
    enqueueHistoryRequest(loaded, "replace"),
    "replace",
  );
  expect(historyBusy(outstanding)).toBe(true);

  const firstError = settleHistoryRequestError(outstanding);
  expect(historyBusy(firstError)).toBe(true);
  expect(firstError.historyWindowStart).toBe(4);

  const replacement = start(firstError, 3);
  expect(stagesHistoryReplay(replacement)).toBe(false);
  const replaced = applyTaskControl(replacement, end);
  expect(replaced.historyWindowStart).toBe(3);
  expect(historyBusy(replaced)).toBe(false);

  const expansion = enqueueHistoryRequest(replaced, "expand");
  expect(historyBusy(expansion)).toBe(true);
  expect(stagesHistoryReplay(expansion)).toBe(false);

  const replay = reduceTaskEvent(
    start(expansion, 0, 1),
    userEvent,
    0,
    undefined,
    { base: null },
  );
  expect(stagesHistoryReplay(replay)).toBe(true);
  expect(historyBusy(replay)).toBe(true);

  const expanded = applyTaskControl(replay, end);
  expect(expanded.historyWindowStart).toBe(0);
  expect(expanded.messages).toMatchObject([{ type: "user" }]);
  expect(stagesHistoryReplay(expanded)).toBe(false);
  expect(historyBusy(expanded)).toBe(false);
});

it("stages an expansion ahead of a workspace error and keeps the expanded view after the error", () => {
  const outstanding = enqueueHistoryRequest(
    enqueueHistoryRequest(preview(), "expand"),
    "replace",
  );
  const replay = reduceTaskEvent(
    start(outstanding, 0, 1),
    userEvent,
    0,
    undefined,
    { base: null },
  );
  expect(stagesHistoryReplay(replay)).toBe(true);

  const expanded = applyTaskControl(replay, end);
  expect(historyBusy(expanded)).toBe(true);
  expect(stagesHistoryReplay(expanded)).toBe(false);

  const settled = settleHistoryRequestError(expanded);
  expect(historyBusy(settled)).toBe(false);
  expect(stagesHistoryReplay(settled)).toBe(false);
  expect(settled.historyWindowStart).toBe(0);
  expect(settled.messages).toEqual(expanded.messages);
});

it("preserves an earlier expansion across reload and settles drafts after its replacement", () => {
  const expansion = enqueueHistoryRequest(beforeReload(), "expand");
  const pending = enqueueHistoryRequest(
    applyTaskControl(expansion, reload),
    "replace",
  );
  const replay = start(pending);
  expect(stagesHistoryReplay(replay)).toBe(true);

  const expanded = applyTaskControl(replay, end);
  expect(historyBusy(expanded)).toBe(true);
  expect(expanded.recoveredDrafts.map(({ text }) => text)).toEqual([
    existingDraft,
  ]);

  const replacement = start(expanded, 0, 1);
  expect(stagesHistoryReplay(replacement)).toBe(false);
  const settled = applyTaskControl(
    reduceTaskEvent(replacement, userEvent, 0, undefined, { base: null }),
    end,
  );
  expect(historyBusy(settled)).toBe(false);
  expect(settled.recoveredDrafts.map(({ text }) => text)).toEqual([
    existingDraft,
  ]);
  expect(settled.preReloadDrafts).toBeUndefined();
});

it.each(["echo", "error"] as const)(
  "waits for the second reload reply when it ends with an %s",
  (reply) => {
    const first = enqueueHistoryRequest(
      applyTaskControl(beforeReload(), reload),
      "replace",
    );
    const second = enqueueHistoryRequest(
      applyTaskControl(first, reload),
      "replace",
    );

    const intermediate = applyTaskControl(start(second), end);
    expect(historyBusy(intermediate)).toBe(true);
    expect(intermediate.recoveredDrafts.map(({ text }) => text)).toEqual([
      existingDraft,
    ]);
    expect(intermediate.preReloadDrafts).toMatchObject([{ text: prompt }]);

    const settled =
      reply === "error"
        ? settleHistoryRequestError(intermediate)
        : applyTaskControl(
            reduceTaskEvent(
              start(intermediate, 0, 1),
              userEvent,
              0,
              undefined,
              { base: null },
            ),
            end,
          );
    expect(historyBusy(settled)).toBe(false);
    expect(settled.preReloadDrafts).toBeUndefined();
    expect(settled.recoveredDrafts.map(({ text }) => text)).toEqual(
      reply === "error" ? [existingDraft, prompt] : [existingDraft],
    );
  },
);

it("preserves the reload snapshot when the only reply is an error", () => {
  const pending = enqueueHistoryRequest(
    applyTaskControl(beforeReload(), reload),
    "replace",
  );
  const failed = settleHistoryRequestError(pending);
  expect(historyBusy(failed)).toBe(false);
  expect(failed.recoveredDrafts.map(({ text }) => text)).toEqual([
    existingDraft,
  ]);
  expect(failed.preReloadDrafts).toMatchObject([{ text: prompt }]);

  const retry = enqueueHistoryRequest(failed, "replace");
  const settled = applyTaskControl(start(retry), end);
  expect(settled.recoveredDrafts.map(({ text }) => text)).toEqual([
    existingDraft,
    prompt,
  ]);
  expect(settled.preReloadDrafts).toBeUndefined();
});

it("recovers a confirmed undo suffix shown by a replay during an exit reload", () => {
  const expansion = enqueueHistoryRequest(beforeReload(), "expand");
  const first = enqueueHistoryRequest(
    applyTaskControl(expansion, reload),
    "replace",
  );
  const expanded = applyTaskControl(
    reduceTaskEvent(start(first, 0, 1), anchoredUser, 0, undefined, {
      base: null,
    }),
    end,
  );
  expect(expanded.messages).toMatchObject([
    { type: "user", content: anchoredUser.content },
  ]);
  expect(expanded.recoveredDrafts.map(({ text }) => text)).toEqual([
    existingDraft,
  ]);

  const second = enqueueHistoryRequest(
    applyTaskControl(expanded, undo),
    "replace",
  );
  const intermediate = applyTaskControl(start(second), end);
  expect(historyBusy(intermediate)).toBe(true);
  expect(intermediate.recoveredDrafts.map(({ text }) => text)).toEqual([
    existingDraft,
  ]);

  const settled = applyTaskControl(start(intermediate), end);
  expect(historyBusy(settled)).toBe(false);
  expect(settled.recoveredDrafts).toEqual([
    { seq: 1, text: existingDraft },
    { seq: 2, text: `${prompt}\n\n${removedPrompt}` },
  ]);
  const refreshed = enqueueHistoryRequest(
    applyTaskControl(settled, reload),
    "replace",
  );
  expect(applyTaskControl(start(refreshed), end).recoveredDrafts).toEqual(
    settled.recoveredDrafts,
  );
});

it("recovers a later pending prompt when an exit reload overlaps an undo", () => {
  const loaded = reduceTaskEvent(
    {
      ...preview(),
      driver: "codex",
      recoveredDrafts: [{ seq: 1, text: existingDraft }],
      recoveredDraftSeq: 1,
    },
    anchoredUser,
    4,
    undefined,
    { base: null },
  );
  const expansion = enqueueHistoryRequest(loaded, "expand");
  const first = enqueueHistoryRequest(
    applyTaskControl(expansion, undo),
    "replace",
  );
  const expanded = applyTaskControl(start(first), end);
  const later = reduceTaskEvent(expanded, { ...userEvent, pending: true });
  expect(later.messages).toMatchObject([
    { type: "user", pending: true, content: userEvent.content },
  ]);

  const second = enqueueHistoryRequest(
    applyTaskControl(later, reload),
    "replace",
  );
  const intermediate = applyTaskControl(start(second), end);
  expect(historyBusy(intermediate)).toBe(true);
  expect(intermediate.recoveredDrafts.map(({ text }) => text)).toEqual([
    existingDraft,
  ]);

  const settled = applyTaskControl(start(intermediate), end);
  expect(historyBusy(settled)).toBe(false);
  expect(settled.recoveredDrafts.map(({ text }) => text)).toEqual([
    existingDraft,
    `${removedPrompt}\n\n${prompt}`,
  ]);
  const refreshed = enqueueHistoryRequest(
    applyTaskControl(settled, reload),
    "replace",
  );
  expect(applyTaskControl(start(refreshed), end).recoveredDrafts).toEqual(
    settled.recoveredDrafts,
  );
});

it.each(["unconfirmed", "recaptured"] as const)(
  "reconciles the %s submission across overlapping undo and exit reloads",
  (candidate) => {
    const saved: ItemStartedEvent = {
      ...userEvent,
      uuid: "submission-1",
      correlation_id: "submission-1",
    };
    const submission =
      candidate === "unconfirmed" ? saved : { ...saved, ...anchoredUser };
    const base = {
      ...preview(),
      driver: "codex" as const,
      recoveredDrafts: [{ seq: 1, text: existingDraft }],
      recoveredDraftSeq: 1,
    };
    const loaded =
      candidate === "unconfirmed"
        ? reduceTaskEvent(
            reduceTaskEvent(base, { ...submission, pending: true }),
            anchoredUser,
            4,
            undefined,
            { base: null },
          )
        : reduceTaskEvent(base, submission, 4, undefined, { base: null });
    const first = enqueueHistoryRequest(
      applyTaskControl(loaded, undo),
      "replace",
    );
    const later =
      candidate === "recaptured"
        ? reduceTaskEvent(first, { ...submission, pending: true })
        : first;
    const second = enqueueHistoryRequest(
      applyTaskControl(later, reload),
      "replace",
    );

    const intermediate = applyTaskControl(start(second), end);
    expect(historyBusy(intermediate)).toBe(true);
    expect(intermediate.recoveredDrafts.map(({ text }) => text)).toEqual([
      existingDraft,
    ]);

    const settled = applyTaskControl(
      reduceTaskEvent(
        start(intermediate, 0, 1),
        { ...submission, is_replay: true },
        0,
        undefined,
        { base: null },
      ),
      end,
    );
    expect(historyBusy(settled)).toBe(false);
    expect(settled.messages).toMatchObject([
      { type: "user", content: submission.content },
    ]);
    expect(settled.recoveredDrafts.map(({ text }) => text)).toEqual([
      existingDraft,
      removedPrompt,
    ]);
  },
);

it.each(["empty", "echo"] as const)(
  "recovers a recaptured submission once when the older reply is %s",
  (reply) => {
    const submitted: ItemStartedEvent = {
      ...anchoredUser,
      uuid: "submission-1",
      correlation_id: "submission-1",
    };
    const loaded = reduceTaskEvent(
      {
        ...preview(),
        driver: "codex",
        recoveredDrafts: [{ seq: 1, text: existingDraft }],
        recoveredDraftSeq: 1,
      },
      { ...submitted, pending: true },
    );
    const expansion = enqueueHistoryRequest(loaded, "expand");
    const first = enqueueHistoryRequest(
      applyTaskControl(expansion, reload),
      "replace",
    );
    const replayPrompt = (task: TaskState) =>
      applyTaskControl(
        reduceTaskEvent(start(task, 0, 1), submitted, 0, undefined, {
          base: null,
        }),
        end,
      );
    const expanded = replayPrompt(first);
    const second = enqueueHistoryRequest(
      applyTaskControl(expanded, undo),
      "replace",
    );
    const olderReply =
      reply === "echo"
        ? replayPrompt(second)
        : applyTaskControl(start(second), end);
    expect(historyBusy(olderReply)).toBe(true);
    expect(olderReply.recoveredDrafts.map(({ text }) => text)).toEqual([
      existingDraft,
    ]);

    const settled = settleHistoryRequestError(olderReply);
    expect(historyBusy(settled)).toBe(false);
    expect(settled.recoveredDrafts.map(({ text }) => text)).toEqual([
      existingDraft,
      removedPrompt,
    ]);
  },
);

it.each([
  ["start", start],
  ["end", (task: TaskState) => applyTaskControl(task, end)],
  ["error", settleHistoryRequestError],
] as const)("rejects an unsolicited history %s", (reply, apply) => {
  expect(() => apply(makeTaskState(tid))).toThrow(
    `Unexpected history ${reply}`,
  );
});

it.each([
  ["start", start],
  ["error", settleHistoryRequestError],
] as const)(
  "rejects an unexpected history %s during a replay",
  (reply, apply) => {
    const pending = enqueueHistoryRequest(preview(), "replace");
    const replay = start(pending, 0, 1);
    expect(() => apply(replay)).toThrow(`Unexpected history ${reply}`);
  },
);

it("rejects a duplicate history end while the next request awaits its start", () => {
  const pending = enqueueHistoryRequest(
    enqueueHistoryRequest(preview(), "expand"),
    "replace",
  );
  const expanded = applyTaskControl(start(pending), end);
  expect(historyBusy(expanded)).toBe(true);
  expect(() => applyTaskControl(expanded, end)).toThrow(
    "Unexpected history end",
  );
});
