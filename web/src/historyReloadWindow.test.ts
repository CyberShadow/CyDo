import { fixtureEventStream } from "./testing/isolatedEventFixtures";
import {
  beginTaskHistoryReplay,
  reconcileInputDraft,
} from "./historyReplayReset";
import { expect, it } from "vitest";
import {
  reduceTaskEvent,
  appendRecoveredDraft,
  applyTaskControl,
  reduceUnconfirmedUserMessage,
  insertOptimisticUserInput,
} from "./taskFrames";
import { makeTaskState, type TaskState } from "./types";
import type { ItemStartedEvent } from "./protocol";

const text = "Please repeat exactly this prompt";
const prompt = (uuid: string, value = text): ItemStartedEvent => ({
  type: "item/started",
  item_type: "user_message",
  item_id: uuid,
  uuid,
  content: [{ type: "text", text: value }],
});
const confirm = (
  task: TaskState,
  start: number,
  events: ItemStartedEvent[],
) => {
  const started = beginTaskHistoryReplay(task, {
    type: "task_history_start",
    outline: [],
    tid: 1,
    total: events.length,
    window_start: start,
    history_length: start + events.length,
    user_before_window: start > 0,
    epoch: "test-epoch",
    generation: 1,
  });
  const stamp = fixtureEventStream(task.driver);
  const replayed = events.reduce(
    (state, event, i) => reduceTaskEvent(state, ...stamp(event, start + i)),
    started,
  );
  const loaded = { ...replayed, historyLoaded: true };
  const recovered = reconcileInputDraft(loaded);
  return recovered === undefined
    ? loaded
    : appendRecoveredDraft(loaded, recovered);
};
const reload = (task: TaskState) =>
  applyTaskControl(task, { type: "task_reload", tid: 1, reason: "exit" });

it.each(["codex", "copilot"])(
  "a wider %s replay cannot settle a held repeat by text",
  (driver) => {
    const recent = prompt("recent", "A different recent prompt");
    const task = confirm({ ...makeTaskState(1), driver }, 5, [recent]);
    const nonce = "browser-pending";
    const withPending = insertOptimisticUserInput(task, {
      id: "local",
      nonce,
      content: [{ type: "text", text }],
    });
    const held = withPending.messages.at(-1)!;
    const replayed = confirm(reload(withPending), 0, [prompt("older"), recent]);
    expect(replayed.messages).toContain(held);
    expect(replayed.recoveredDrafts).toEqual([]);
    const echo = { ...prompt("saved"), browser_nonce: nonce };
    const recorded = reduceUnconfirmedUserMessage(
      replayed,
      prompt("receipt"),
      nonce,
      undefined,
      false,
      2,
      undefined,
      null,
    );
    const settled = reduceTaskEvent(recorded, echo, 3, undefined, { base: 2 });
    const matching = settled.messages.filter((row) => row.nonce === nonce);
    expect(matching).toMatchObject([{ uuid: "saved" }]);
    expect(matching[0]?.id).not.toBe(held.id);
  },
);

it.each(["claude", "codex"])(
  "settles a %s echo by identity at the boundary with zero overlap",
  (driver) => {
    const task = confirm({ ...makeTaskState(1), driver }, 5, [prompt("old")]);
    const pending = reduceUnconfirmedUserMessage(
      task,
      prompt("pending"),
      "send",
      undefined,
      true,
      6,
      "send",
      null,
    );
    const reloading = reload(pending);
    expect(
      confirm(reloading, 7, [prompt("different")]).recoveredDrafts.map(
        ({ text }) => text,
      ),
    ).toEqual([text]);
    const echo =
      driver === "claude"
        ? prompt("send")
        : { ...prompt("persisted"), correlation_id: "send" };
    expect(confirm(reloading, 7, [echo]).recoveredDrafts).toEqual([]);
  },
);

it("does not restore a Copilot send without a durable reload identity", () => {
  const task = confirm({ ...makeTaskState(1), driver: "copilot" }, 5, [
    prompt("old"),
  ]);
  const pending = reduceUnconfirmedUserMessage(
    task,
    prompt("pending"),
    "browser-pending",
    undefined,
    true,
    6,
    undefined,
    null,
  );
  const reloading = reload(pending);
  expect(confirm(reloading, 7, []).recoveredDrafts).toEqual([]);
  const replayed = confirm(reloading, 7, [prompt("copilot-event-id")]);
  expect(replayed.recoveredDrafts).toEqual([]);
  expect(replayed.messages).toMatchObject([{ uuid: "copilot-event-id" }]);
});
