import { describe, expect, it } from "vitest";
import type { ItemStartedEvent } from "../generated/protocol";
import { TaskModel } from "./taskModel";

function userMessage(text: string): ItemStartedEvent {
  return {
    type: "item/started",
    item_type: "user_message",
    item_id: "user-1",
    content: [{ type: "text", text }],
  };
}

describe("TaskModel", () => {
  it("finds child IDs by both parent and relation", () => {
    const model = new TaskModel();
    model.create(1, undefined);
    model.create(2, 1, "subtask");
    model.create(3, 1, "continuation");
    model.create(4, 2, "subtask");

    expect(model.childTids(1, "subtask")).toEqual([2]);
    expect(model.childTids(1, "continuation")).toEqual([3]);
    expect(model.childTids(2, "subtask")).toEqual([4]);
    expect(model.childTids(3, "subtask")).toEqual([]);
  });

  it("reduces events into separate task transcripts even when sequence numbers coincide", () => {
    const model = new TaskModel();
    model.applyEvent(1, userMessage("Parent prompt"), 1, 1000);
    model.applyEvent(2, userMessage("Child prompt"), 1, 2000);

    expect(model.tasks.get(1)?.messages).toMatchObject([
      { type: "user", content: [{ text: "Parent prompt" }], seq: 1, ts: 1000 },
    ]);
    expect(model.tasks.get(2)?.messages).toMatchObject([
      { type: "user", content: [{ text: "Child prompt" }], seq: 1, ts: 2000 },
    ]);
  });

  it("rebuilds the transcript on replay while preserving task metadata", () => {
    const model = new TaskModel();
    model.snapshot({
      tid: 2,
      parent_tid: 1,
      child_count: 0,
      alive: false,
      resumable: true,
      isProcessing: false,
      driver: "claude",
      title: "Child task",
    });
    model.applyEvent(2, {
      type: "item/started",
      item_type: "text",
      item_id: "removed-block",
      text: "Removed output",
    });

    model.startHistory(2, 1);
    expect(model.tasks.get(2)).toMatchObject({
      historyLoaded: false,
      historyTotal: 1,
      historyReceived: 0,
    });
    model.applyEvent(2, userMessage("Stored prompt"), 1);
    model.endHistory(2);

    const task = model.tasks.get(2)!;
    expect(task).toMatchObject({
      parentTid: 1,
      driver: "claude",
      title: "Child task",
      historyLoaded: true,
      everLoaded: true,
      historyTotal: undefined,
      historyReceived: undefined,
      messages: [{ type: "user", content: [{ text: "Stored prompt" }] }],
    });
    expect(task.blocks.size).toBe(0);
  });

  it("reports boundary replacement extras without changing the displayed message", () => {
    const model = new TaskModel();
    const message = userMessage("Original prompt");
    model.applyEvent(1, message, 4);

    const displayed = [...model.tasks.get(1)!.messages];
    const replacement: ItemStartedEvent = {
      ...message,
      extras: { vendorBoundary: "replacement metadata" },
      history_boundary: { anchor: "line:12", kind: "user" },
    };
    model.replaceBoundary(1, replacement, 4);

    const task = model.tasks.get(1)!;
    expect(model.unknownAgentData()).toEqual([
      'Task 1: Unknown extra fields: {"vendorBoundary":"replacement metadata"}',
    ]);
    expect(task.messages).toEqual(displayed);
    expect(task.messages[0]!.extraFields).toBeUndefined();
    expect(task.replacementEvents.get(4)).toEqual(replacement);
  });

  it("retains a live unrecognized event omitted from replay", () => {
    const model = new TaskModel();
    model.applyEvent(1, {
      type: "agent/unrecognized",
      reason: "Unsupported event: vendor/live-only",
    });

    model.startHistory(1, 1);
    model.applyEvent(1, userMessage("Stored prompt"), 1);
    model.endHistory(1);

    expect(model.unknownAgentData()).toEqual([
      'Task 1: Unrecognized agent data: "Unsupported event: vendor/live-only"',
    ]);
  });

  it("reports identical live and replayed extras once", () => {
    const model = new TaskModel();
    const message: ItemStartedEvent = {
      ...userMessage("Stored prompt"),
      extras: { vendorReplay: "same metadata" },
    };
    model.applyEvent(1, message, 1);
    model.startHistory(1, 1);
    model.applyEvent(1, message, 1);
    model.endHistory(1);

    expect(model.unknownAgentData()).toEqual([
      'Task 1: Unknown extra fields: {"vendorReplay":"same metadata"}',
    ]);
  });

  it("records the boundary carried by a replayed message", () => {
    const model = new TaskModel();
    const message: ItemStartedEvent = {
      ...userMessage("Stored prompt"),
      history_boundary: { anchor: "line:12", kind: "user" },
    };
    model.startHistory(1, 1);
    model.applyEvent(1, message, 4);
    model.endHistory(1);

    expect(model.tasks.get(1)?.replacementEvents.get(4)).toEqual(message);
  });
});
