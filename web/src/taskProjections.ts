import { computeStatusClass } from "./taskStatus";
import type { TaskState } from "./types";

export type TaskProjector<Value> = (task: TaskState, previous?: Value) => Value;

export interface TaskLinkStatus {
  tone: string;
  label: string;
}

const statusLabels: Record<string, string> = {
  processing: "Running",
  waiting: "Waiting",
  alive: "Active",
  ending: "Ending",
  failed: "Failed",
  resumable: "Stopped",
  importable: "Importable",
  completed: "Done",
  draft: "Draft",
};

export function taskLinkStatus(task: TaskState): TaskLinkStatus | undefined {
  if (task.hasPendingQuestion) return { tone: "asking", label: "Asking" };
  if (task.needsAttention) return { tone: "alive", label: "Needs attention" };
  const tone = computeStatusClass({
    ...task,
    hasMessages: task.messages.length > 0,
  });
  if (!tone) return undefined;
  const label = statusLabels[tone];
  if (!label) throw new Error(`Unexpected task status class: ${tone}`);
  return { tone, label };
}

export function linkView(task: TaskState) {
  const status = taskLinkStatus(task);
  return {
    title: task.title,
    taskType: task.taskType,
    tone: status?.tone ?? "",
    label: status?.label ?? "",
    tint: task.hasPendingQuestion
      ? " asking"
      : task.needsAttention
        ? " attention"
        : "",
    workspace: task.workspace,
    projectPath: task.projectPath,
    status: task.status === "importable" ? task.status : undefined,
  };
}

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
