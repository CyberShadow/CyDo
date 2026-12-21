import { inspect, isDeepStrictEqual } from "node:util";
import type { HarnessClient } from "../../web/src/headless/client";
import { fieldsOfClass } from "../../web/src/taskStateFields";
import type { TaskState } from "../../web/src/types";

const historyFields = fieldsOfClass("history");
const liveStateFields = [
  ...fieldsOfClass("snapshot"),
  "alive",
  "isProcessing",
  "ending",
  "canKill",
  "killScope",
] as const;

export function alignedCapture<T>(
  a: HarnessClient,
  b: HarnessClient,
  tid: number,
  capture: (client: HarnessClient, task: TaskState) => T,
): Promise<{ a: T; b: T }> {
  return a.waitFor(
    () => {
      const first = a.tasks.get(tid);
      const second = b.tasks.get(tid);
      const differences = liveStateFields.flatMap((field) => {
        const a = first?.[field];
        const b = second?.[field];
        return isDeepStrictEqual(a, b) ? [] : [{ field, a, b }];
      });
      return `task ${tid} reload parity alignment
${inspect(
        {
          checkpoints: [first?.historyCheckpoint, second?.historyCheckpoint],
          liveStateDifferences: differences,
        },
        { depth: null },
      )}`;
    },
    () => {
      const first = a.tasks.get(tid);
      const second = b.tasks.get(tid);
      const from = first?.historyCheckpoint;
      const to = second?.historyCheckpoint;
      if (
        !first ||
        !second ||
        !from ||
        !to ||
        from.epoch !== to.epoch ||
        from.generation !== to.generation ||
        from.length !== to.length ||
        from.cursor !== to.cursor ||
        !liveStateFields.every((field) =>
          isDeepStrictEqual(first[field], second[field]),
        )
      )
        return false;
      return { a: capture(a, first), b: capture(b, second) };
    },
  );
}

export function projection(task: TaskState) {
  const blockIds = [...task.blocks.keys()];
  return {
    ...Object.fromEntries(historyFields.map((field) => [field, task[field]])),
    ...Object.fromEntries(liveStateFields.map((field) => [field, task[field]])),
    messages: task.messages.map(({ id: _id, blockIds: ids, ...row }) => {
      const sequences = Array.isArray(row.seq) ? row.seq : [row.seq];
      const effectiveEvent = (raw: unknown, index: number) => {
        const seq = sequences[index];
        return seq === undefined
          ? raw
          : (task.replacementEvents.get(seq) ?? raw);
      };
      return {
        ...row,
        rawSource: Array.isArray(row.rawSource)
          ? row.rawSource.map(effectiveEvent)
          : effectiveEvent(row.rawSource, 0),
        originalUserEvent: row.originalUserEvent
          ? effectiveEvent(row.originalUserEvent, 0)
          : undefined,
        blockIds: ids?.map((id) => blockIds.indexOf(id)),
      };
    }),
    blocks: [...task.blocks.values()].map(({ itemId: _id, ...block }) => block),
    itemIdMap: new Map(
      [...task.itemIdMap].map(([id, key]) => [id, blockIds.indexOf(key)]),
    ),
    itemEnrichments: new Map(
      [...task.itemEnrichments].map(([key, event]) => [
        blockIds.indexOf(key),
        event,
      ]),
    ),
    lastStderrRowId: task.messages.findIndex(
      ({ id }) => id === task.lastStderrRowId,
    ),
  };
}
