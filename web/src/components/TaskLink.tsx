import { createContext, type ComponentChildren } from "preact";
import { useContext } from "preact/hooks";
import type { TaskHref } from "../routing";
import type { TypeInfo } from "../useSessionManager";
import { linkView, type TaskLinkStatus } from "../taskProjections";
import { useTidProjection } from "../useTaskStore";
import { TaskIcon } from "./TaskTypeIcon";

interface TaskRoutes {
  getTaskHref: TaskHref;
  taskTypes: TypeInfo[];
}

export const TaskRoutesContext = createContext<TaskRoutes | null>(null);

export function useTaskRoutes(): TaskRoutes {
  const routes = useContext(TaskRoutesContext);
  if (routes === null)
    throw new Error("Task link rendered outside TaskRoutesContext");
  return routes;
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
  const { getTaskHref, taskTypes } = useTaskRoutes();
  const task = useTidProjection(tid, linkView);
  const title = titleOverride ?? task?.title ?? `Task #${tid}`;
  return (
    <a
      class={`task-link task-link-${layout}${task?.tint ?? ""}`}
      href={getTaskHref(String(tid), task ?? null)}
      data-markdown-destination={markdownDestination}
      data-testid={testId}
      title={title}
    >
      <TaskIdentity
        taskType={typeOverride ?? task?.taskType}
        taskTypes={taskTypes}
        title={title}
        status={task?.tone ? { tone: task.tone, label: task.label } : undefined}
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
