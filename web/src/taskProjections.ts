import type { TaskState } from "./types";

export type TaskProjector<Value> = (task: TaskState, previous?: Value) => Value;

export const taskIndexKeys = {
  panes: (task: TaskState) => ({
    uuid: task.uuid,
    tid: task.tid,
    pendingEmpty:
      task.status === "pending" &&
      task.messages.length === 0 &&
      !task.isProcessing,
    everLoaded: task.everLoaded,
    historyLoaded: task.historyLoaded,
  }),
  attention: (task: TaskState) => ({
    tid: task.tid,
    projectPath: task.projectPath,
    needsAttention: task.needsAttention,
    hasPendingQuestion: task.hasPendingQuestion,
  }),
};
