import { expect, it } from "vitest";
import type { AgnosticEvent } from "../protocol";
import { reduceMessage } from "../sessionReducer";
import { makeTaskState } from "../types";
import { replayReferenceRecorder } from "./replayReferences";

const tool = (id: string, parent?: string): AgnosticEvent => ({
  type: "item/started",
  item_type: "tool_use",
  item_id: id,
  parent_tool_use_id: parent,
});
const launch = (
  id: string,
): Extract<AgnosticEvent, { type: "task/started" }> => ({
  type: "task/started",
  task_id: "run",
  tool_use_id: id,
});

it.each([
  [
    "nested abandonment",
    [tool("nested", "parent"), { type: "item/abandoned", item_id: "nested" }],
  ],
  [
    "mutation of unknown item",
    [{ type: "item/result", item_id: "missing", content: [] }],
  ],
  [
    "enrichment of non-tool item",
    [
      { type: "item/started", item_type: "text", item_id: "text" },
      { type: "cydo/item_enriched", item_id: "text", target_tid: 2 },
    ],
  ],
] satisfies [string, AgnosticEvent[]][])(
  "rejects unmodelled %s",
  (message, events) => {
    const recorder = replayReferenceRecorder();
    expect(() => {
      events.forEach((event, seq) => {
        recorder.emit(event, seq);
      });
    }).toThrow(message);
  },
);

it("reselects the original item when a nested row repeats its start", () => {
  const recorder = replayReferenceRecorder();
  recorder.emit(tool("shared", "a"), 0);
  recorder.emit(tool("shared", "b"), 1);
  recorder.emit(tool("shared", "a"), 2);
  expect(
    recorder.emit({ type: "item/completed", item_id: "shared" }, 3),
  ).toEqual({ base: 0 });
});

it("names run owners independently of update fields", () => {
  const recorder = replayReferenceRecorder();
  recorder.emit({ type: "task/started", task_id: "standalone" }, 0);
  recorder.emit(tool("launcher"), 1);
  recorder.emit(launch("launcher"), 2);
  expect(
    recorder.emit(
      {
        type: "task/updated",
        task_id: "standalone",
        is_backgrounded: true,
      },
      3,
    ),
  ).toEqual({ base: 0 });
  expect(
    recorder.emit({ type: "task/updated", task_id: "run", extras: {} }, 4),
  ).toEqual({ base: 1 });
  expect(
    recorder.emit({ type: "task/updated", task_id: "missing" }, 5),
  ).toEqual({ base: null });
});

it("selects the earliest launcher and advances when it is reassigned or abandoned", () => {
  const recorder = replayReferenceRecorder();
  let state = makeTaskState(1);
  function emit(event: AgnosticEvent, seq: number) {
    const refs = recorder.emit(event, seq);
    state = reduceMessage(state, event, seq, undefined, refs);
    return refs;
  }

  emit(tool("first"), 0);
  emit(tool("second"), 1);
  emit(launch("second"), 2);
  emit(launch("first"), 3);
  const update = { type: "task/updated", task_id: "run" } as const;
  expect(emit(update, 4)).toEqual({ base: 0 });
  expect(emit({ ...launch("first"), task_id: "new" }, 5)).toEqual({ base: 0 });
  expect(emit(update, 6)).toEqual({ base: 1 });
  expect(emit({ ...update, task_id: "new" }, 7)).toEqual({ base: 0 });
  expect(() => reduceMessage(state, update, 8, undefined, { base: 7 })).toThrow(
    /Missing standalone start for run run/,
  );
  emit({ type: "item/abandoned", item_id: "second" }, 8);
  expect(emit(update, 9)).toEqual({ base: null });
});

it("starts a standalone run when the supplied launcher ID belongs to a non-tool", () => {
  const recorder = replayReferenceRecorder();
  recorder.emit(
    { type: "item/started", item_type: "text", item_id: "text" },
    0,
  );
  expect(recorder.emit(launch("text"), 1)).toEqual({ base: null });
  expect(recorder.emit({ type: "task/updated", task_id: "run" }, 2)).toEqual({
    base: 1,
  });
});

it("stamps a closed assistant context origin and drops it on complete abandonment", () => {
  const recorder = replayReferenceRecorder();
  const context = {
    type: "agent/context",
    uuid: "context",
    category: "date",
    kind: "model_context",
    owner: { kind: "message", id: "assistant" },
  } as const;
  recorder.emit(tool("tool"), 0);
  recorder.emit({ type: "turn/stop", uuid: "assistant" }, 1);
  expect(recorder.emit(context, 2)).toEqual({ base: 0 });
  recorder.emit({ type: "item/abandoned", item_id: "tool" }, 3);
  expect(() => recorder.emit(context, 4)).toThrow(/null base/);
});

it("stamps the last visible context owner and anchor for a repeated identity", () => {
  const recorder = replayReferenceRecorder();
  const notice = { type: "agent/notice", uuid: "repeat" } as AgnosticEvent;
  recorder.emit(notice, 0);
  recorder.emit(notice, 1);
  recorder.emit({ ...notice, uuid: "owner" } as AgnosticEvent, 2);
  const dependent = {
    type: "agent/context",
    uuid: "context",
    category: "date",
    kind: "model_context",
    owner: { kind: "message", id: "repeat" },
  } as const;
  expect(recorder.emit(dependent, 3)).toEqual({ base: 1 });
  expect(
    recorder.emit(
      {
        ...dependent,
        owner: { kind: "message", id: "owner" },
        setup_anchor: "repeat",
      },
      4,
    ),
  ).toEqual({ base: 2, anchorBase: 1 });
});
