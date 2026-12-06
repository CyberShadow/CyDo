import { reduceFixtureTaskEvent as reduceTaskEvent } from "./testing/isolatedEventFixtures";
import {
  beginTaskHistoryReplay,
  reconcileInputDraft,
} from "./historyReplayReset";
import { expect, it } from "vitest";
import {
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
    tid: 1,
    total: events.length,
    window_start: start,
    history_length: start + events.length,
    user_before_window: start > 0,
  });
  const replayed = events.reduce(
    (state, event, i) => reduceTaskEvent(state, event, start + i),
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
    const held = {
      id: "local",
      type: "user" as const,
      nonce: "browser-pending",
      ackState: 4 as const,
      pending: true,
      isProvisional: true,
      content: [{ type: "text" as const, text }],
    };
    const replayed = confirm(
      reload({ ...task, messages: [...task.messages, held] }),
      0,
      [prompt("older"), recent],
    );
    expect(replayed.messages).toContain(held);
    expect(replayed.recoveredDrafts).toEqual([]);
    const echo = { ...prompt("saved"), browser_nonce: held.nonce };
    const settled = reduceTaskEvent(replayed, echo, 2);
    expect(
      settled.messages.filter((row) => row.nonce === held.nonce),
    ).toMatchObject([{ id: held.id, uuid: "saved" }]);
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
  );
  const reloading = reload(pending);
  expect(confirm(reloading, 7, []).recoveredDrafts).toEqual([]);
  const replayed = confirm(reloading, 7, [prompt("copilot-event-id")]);
  expect(replayed.recoveredDrafts).toEqual([]);
  expect(replayed.messages).toMatchObject([{ uuid: "copilot-event-id" }]);
});
