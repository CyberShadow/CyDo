import { fieldsOfClass } from "../../web/src/taskStateFields";
import type { TaskState } from "../../web/src/types";

const projectionFields = fieldsOfClass("history", "snapshot");

export function projection(task: TaskState) {
  const blockIds = [...task.blocks.keys()];
  return {
    ...Object.fromEntries(
      projectionFields.map((field) => [field, task[field]]),
    ),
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
    alive: task.alive,
    isProcessing: task.isProcessing,
    ending: task.ending,
    canKill: task.canKill,
    killScope: task.killScope,
  };
}
