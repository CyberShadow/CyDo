import { TaskIcon, ensureIconStyles } from "./components/TaskTypeIcon";
import { computeStatusClass } from "./taskStatus";
import type { TaskState } from "./types";
import type { TypeInfo } from "./useSessionManager";

export type TaskWithTid = TaskState & { tid: number };
export type AttentionTier = "asking" | "attention" | null;

export function taskAttentionTier(
  task: Pick<TaskState, "hasPendingQuestion" | "needsAttention">,
): AttentionTier {
  if (task.hasPendingQuestion) return "asking";
  if (task.needsAttention) return "attention";
  return null;
}

const tierRank = { asking: 2, attention: 1 };

export function compareTasksByAttention(
  a: TaskWithTid,
  b: TaskWithTid,
): number {
  const aTier = taskAttentionTier(a);
  const bTier = taskAttentionTier(b);
  return (
    (bTier ? tierRank[bTier] : 0) - (aTier ? tierRank[aTier] : 0) ||
    (b.lastActive ?? 0) - (a.lastActive ?? 0) ||
    b.tid - a.tid
  );
}

export function TaskAttentionIcon({
  task,
  taskTypes,
}: {
  task: TaskState;
  taskTypes: TypeInfo[];
}) {
  ensureIconStyles();
  const tier = taskAttentionTier(task);
  const taskType = task.taskType;
  if (tier === "asking")
    return (
      <span
        class="task-type-icon task-type-icon-question asking"
        title={taskType && `${taskType} — asking a question`}
      />
    );
  if (tier === "attention")
    return (
      <span
        class="task-type-icon task-type-icon-check alive"
        title={taskType && `${taskType} — needs attention`}
      />
    );
  return (
    <TaskIcon
      taskType={task.taskType}
      taskTypes={taskTypes}
      class={computeStatusClass(task) || undefined}
    />
  );
}
