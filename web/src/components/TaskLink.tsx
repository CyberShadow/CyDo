import { createContext, type ComponentChildren } from "preact";
import { useContext } from "preact/hooks";
import type { TaskState } from "../types";
import type { TypeInfo } from "../useSessionManager";
import { computeStatusClass } from "../taskStatus";
import { TaskIcon } from "./TaskTypeIcon";

export interface TaskLinkDirectory {
  tasks: Map<string, TaskState>;
  getTask: (tid: number) => TaskState | undefined;
  getTaskHref: (id: string) => string;
  taskTypes: TypeInfo[];
}

export const TaskLinkContext = createContext<TaskLinkDirectory | null>(null);

export function useTaskLinks(): TaskLinkDirectory {
  const directory = useContext(TaskLinkContext);
  if (directory === null)
    throw new Error("Task link rendered outside TaskLinkContext");
  return directory;
}

interface TaskLinkStatus {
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

export function TaskIdentity({
  taskType,
  taskTypes,
  title,
  status,
  chevron,
}: {
  taskType?: string;
  taskTypes: TypeInfo[];
  title: string;
  status?: TaskLinkStatus;
  chevron: boolean;
}) {
  return (
    <>
      <span class="task-link-icon">
        <TaskIcon
          taskType={taskType}
          taskTypes={taskTypes}
          class={status?.tone}
        />
      </span>
      <span class="task-link-title">{title}</span>
      {status && (
        <span class="task-link-status">
          <span class={`task-type-icon task-type-icon-dot ${status.tone}`} />
          {status.label}
        </span>
      )}
      {chevron && (
        <span class="task-link-chevron" aria-hidden="true">
          ›
        </span>
      )}
    </>
  );
}

export function TaskLink({
  tid,
  layout,
  testId,
  markdownDestination,
  title: titleOverride,
  taskType: typeOverride,
}: {
  tid: number;
  layout: "chip" | "row";
  testId: string;
  markdownDestination?: string;
  title?: string;
  taskType?: string;
}) {
  const { getTask, getTaskHref, taskTypes } = useTaskLinks();
  const task = getTask(tid);
  const title = titleOverride ?? task?.title ?? `Task #${tid}`;
  const tint = task?.hasPendingQuestion
    ? " asking"
    : task?.needsAttention
      ? " attention"
      : "";
  return (
    <a
      class={`task-link task-link-${layout}${tint}`}
      href={getTaskHref(String(tid))}
      data-markdown-destination={markdownDestination}
      data-testid={testId}
      title={title}
    >
      <TaskIdentity
        taskType={typeOverride ?? task?.taskType}
        taskTypes={taskTypes}
        title={title}
        status={task && taskLinkStatus(task)}
        chevron={true}
      />
    </a>
  );
}

export function TaskLinkCaption({
  caption,
  children,
}: {
  caption: string;
  children: ComponentChildren;
}) {
  return (
    <div class="task-link-captioned">
      <div class="task-link-caption">{caption}</div>
      {children}
    </div>
  );
}
