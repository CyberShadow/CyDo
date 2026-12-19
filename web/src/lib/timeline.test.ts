import { expect, it } from "vitest";
import type { AgnosticEvent } from "../protocol";
import { fixtureEventStream } from "../testing/isolatedEventFixtures";
import { reduceMessage } from "../sessionReducer";
import { timelineNesting } from "../taskProjections";
import { TaskStore } from "../taskStore";
import { makeTaskState, type Block, type DisplayMessage } from "../types";
import { noChildren, selectToolChildren } from "./timeline";

function makeTimeline() {
  const store = new TaskStore();
  let task = makeTaskState(1);
  const frame = fixtureEventStream();
  const publish = (...events: AgnosticEvent[]) => {
    for (const event of events) task = reduceMessage(task, ...frame(event));
    store.publish([[task.uuid, task]], "always");
    return task;
  };
  publish();
  return { publish, project: () => store.project(task.uuid, timelineNesting)! };
}

function agent(id: string): AgnosticEvent[] {
  return [
    { type: "item/started", item_type: "tool_use", item_id: id, name: "Agent" },
    { type: "item/completed", item_id: id },
    { type: "turn/stop" },
  ];
}

function textItem(id: string, parent?: string): AgnosticEvent {
  return {
    type: "item/started",
    item_type: "text",
    item_id: id,
    parent_tool_use_id: parent,
    text: id,
  };
}

function delta(id: string): AgnosticEvent {
  return {
    type: "item/delta",
    item_id: id,
    delta_type: "text_delta",
    content: " updated",
  };
}

it("selects children before the parent tool input completes", () => {
  const tool: Block = {
    type: "tool_use",
    itemId: "agent-a",
    name: "task",
    text: "",
    creationOrder: 0,
    completed: false,
  };
  const child: DisplayMessage = {
    id: "child",
    type: "assistant",
    content: [],
    blockIds: ["child-text"],
    parentToolUseId: tool.itemId,
  };
  const childrenByParent = new Map([[tool.itemId, [child]]]);

  expect(selectToolChildren([tool], childrenByParent, noChildren)).toEqual(
    childrenByParent,
  );
});

it("reuses the nesting projection on a nested body-only delta", () => {
  const { publish, project } = makeTimeline();
  const before = publish(...agent("agent-a"), textItem("child", "agent-a"));
  const nesting = project();

  const after = publish(delta("child"));

  expect(after.messages).toBe(before.messages);
  expect(after.blocks).not.toBe(before.blocks);
  expect(project()).toBe(nesting);
});

it("replaces only the changed nesting bucket on child completion", () => {
  const { publish, project } = makeTimeline();
  publish(
    ...agent("agent-a"),
    ...agent("agent-b"),
    textItem("child-a", "agent-a"),
    textItem("child-b", "agent-b"),
  );
  const before = project().childrenByParent;
  expect(before.get("agent-a")).toHaveLength(1);
  expect(before.get("agent-b")).toHaveLength(1);

  publish({ type: "item/completed", item_id: "child-a" });
  const after = project().childrenByParent;

  expect(after).not.toBe(before);
  expect(after.get("agent-a")).not.toBe(before.get("agent-a"));
  expect(after.get("agent-b")).toBe(before.get("agent-b"));
});

function reusedIdEvents(): AgnosticEvent[] {
  return [
    ...agent("cc-block-0"),
    textItem("cc-block-0", "cc-block-0"),
    { type: "item/completed", item_id: "cc-block-0" },
    { type: "turn/stop", parent_tool_use_id: "cc-block-0" },
    ...agent("cc-block-0"),
    textItem("second-child", "cc-block-0"),
    textItem("plain-text"),
  ];
}

it("groups children in message order across reused tool and text IDs", () => {
  const { publish, project } = makeTimeline();
  const task = publish(...reusedIdEvents());
  const [firstOwner, firstChild, secondOwner, secondChild, topLevelText] =
    task.messages;

  expect(firstOwner?.parentToolUseId).toBeUndefined();
  expect(secondOwner?.parentToolUseId).toBeUndefined();
  expect(topLevelText?.parentToolUseId).toBeUndefined();
  expect(firstChild?.parentToolUseId).toBe("cc-block-0");
  expect(secondChild?.parentToolUseId).toBe("cc-block-0");
  expect(project().childrenByParent).toEqual(
    new Map([["cc-block-0", [firstChild, secondChild]]]),
  );
});

it("keeps incremental nesting equal to a fresh projection after each update", () => {
  const { publish, project } = makeTimeline();
  const events: AgnosticEvent[] = [
    ...reusedIdEvents(),
    delta("second-child"),
    { type: "item/completed", item_id: "second-child", text: "Final child" },
    ...agent("agent-b"),
    textItem("child-b", "agent-b"),
    delta("child-b"),
    { type: "item/completed", item_id: "child-b" },
  ];

  for (const [index, event] of events.entries()) {
    const task = publish(event);
    expect(project(), `event ${index + 1} (${event.type})`).toEqual(
      timelineNesting(task),
    );
  }
});
