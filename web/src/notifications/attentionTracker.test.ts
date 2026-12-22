import { expect, it } from "vitest";
import { PROTOCOL_FINGERPRINT } from "../generated/protocol";
import { AttentionTracker } from "./attentionTracker";

function entry(tid: number) {
  return { tid, title: "", notificationBody: "", project: null };
}

function snapshot(tids: number[], fingerprint: string = PROTOCOL_FINGERPRINT) {
  return {
    type: "attention_snapshot",
    protocol_fingerprint: fingerprint,
    tasks: tids.map(entry),
  };
}

function update(tid: number, needsAttention: boolean) {
  return { type: "task_attention", ...entry(tid), needsAttention };
}

it("ignores live attention before receiving a snapshot", () => {
  expect(new AttentionTracker().accept(update(1, true))).toEqual([]);
});

it("reconciles the initial snapshot and suppresses tasks already present", () => {
  const tracker = new AttentionTracker();
  expect(tracker.accept(snapshot([1, 2]))).toEqual([
    { type: "reconcile", tids: [1, 2] },
  ]);
  expect(tracker.accept(update(1, true))).toEqual([]);
});

it("stops on an incompatible fingerprint", () => {
  expect(new AttentionTracker().accept(snapshot([1], "incompatible"))).toBe(
    "stop",
  );
});

it("shows new attention with fallback text and null project, then dismisses it once", () => {
  const tracker = new AttentionTracker();
  tracker.accept(snapshot([]));
  expect(tracker.accept(update(4, false))).toEqual([]);
  expect(tracker.accept(update(4, true))).toEqual([
    {
      type: "show",
      task: { tid: 4, title: "Task 4", body: "Awaiting input", project: null },
    },
  ]);
  expect(tracker.accept(update(4, true))).toEqual([]);
  expect(tracker.accept(update(4, false))).toEqual([
    { type: "dismiss", tid: 4 },
  ]);
  expect(tracker.accept(update(4, false))).toEqual([]);
});

it.each([
  { workspace: "", name: "project" },
  { workspace: "local", name: "" },
  { workspace: "local" },
  undefined,
])("rejects malformed project %j", (project) => {
  const tracker = new AttentionTracker();
  tracker.accept(snapshot([]));
  expect(() => tracker.accept({ ...update(4, true), project })).toThrow();
  expect(tracker.accept(update(4, true))).toMatchObject([{ type: "show" }]);
});
