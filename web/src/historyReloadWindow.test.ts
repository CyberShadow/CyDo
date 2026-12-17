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
