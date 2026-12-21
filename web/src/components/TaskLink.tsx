import type { TaskState } from "../types";
import { createContext, type ComponentChildren } from "preact";
import { useContext } from "preact/hooks";
import chevronRightIcon from "../icons/chevron-right.svg?raw";
import { iconHtml } from "../icons/iconHtml";
import type { TaskHref, TaskRouteFields } from "../routing";
import type { QuestionEventRef } from "../generated/protocol";
import type { TaskManager, TypeInfo } from "../useSessionManager";
import {
  lineageLookup,
  linkView,
  type TaskLinkStatus,
} from "../taskProjections";
import { useTidProjection } from "../useTaskStore";
import { ensureIconStyles, taskIconName } from "./TaskTypeIcon";

interface TaskRoutes {
  getTaskHref: TaskHref;
  getTaskEventHref?: (
    id: string,
    task: TaskRouteFields | undefined,
    event: QuestionEventRef,
  ) => string;
  // Route catalog for pending task specs and links without a task row.
  taskTypes: TypeInfo[];
  taskTypesFor: TaskManager["taskTypesFor"];
}

export const TaskRoutesContext = createContext<TaskRoutes | null>(null);

export function useTaskRoutes(): TaskRoutes {
  const routes = useContext(TaskRoutesContext);
  if (routes === null)
    throw new Error("Task link rendered outside TaskRoutesContext");
  return routes;
}

type ResourceLinkEntry = Pick<
  TaskState,
  "tid" | "parentTid" | "resourceKind" | "resourceId"
>;

export function resourceOwnerTid(
  task: ResourceLinkEntry,
  getTask: (tid: number) => ResourceLinkEntry | undefined,
): number | undefined {
  let current: ResourceLinkEntry | undefined = task;
  while (current?.resourceKind && current.parentTid) {
    current = getTask(current.parentTid);
  }
  return current && !current.resourceKind
    ? (current.tid ?? undefined)
    : undefined;
}

export function findResourceTask<T extends ResourceLinkEntry>(
  directory: {
    tasks: ReadonlyMap<string, T>;
    getTask: (tid: number) => T | undefined;
  },
  ownerTid: number,
  resourceKind: NonNullable<TaskState["resourceKind"]>,
  resourceId: string,
): T | undefined {
  for (const task of directory.tasks.values()) {
    if (
      task.resourceKind === resourceKind &&
      task.resourceId === resourceId &&
      resourceOwnerTid(task, directory.getTask) === ownerTid
    )
      return task;
  }
  return undefined;
}

export function findNativeChildTid(
  tasks: Parameters<typeof lineageLookup>[0],
  taskTid: number,
  kind: NonNullable<TaskState["resourceKind"]>,
  resourceId: string,
): number | undefined {
  const { byTid } = lineageLookup(tasks);
  const getTask = (tid: number) => byTid.get(tid);
  const directory = { tasks, getTask };
  let task = getTask(taskTid);
  while (task) {
    const ownerTid = resourceOwnerTid(task, getTask);
    if (ownerTid !== undefined) {
      const child = findResourceTask(directory, ownerTid, kind, resourceId);
      if (child) return child.tid ?? undefined;
    }
    if (
      (task.relationType !== "fork" && task.relationType !== "undo-backup") ||
      !task.parentTid
    )
      break;
    task = getTask(task.parentTid);
  }
  return undefined;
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
  const iconName = taskIconName(taskTypes, taskType);
  ensureIconStyles();
  return (
    <>
      <span class="task-link-icon">
        <span
          title={taskType}
          class={`task-type-icon task-type-icon-${iconName}${status ? ` ${status.tone}` : ""}`}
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
        <span
          class="task-link-chevron"
          aria-hidden="true"
          dangerouslySetInnerHTML={iconHtml(chevronRightIcon)}
        />
      )}
    </>
  );
}

export function TaskLink({
  tid,
  event,
  layout,
  testId,
  markdownDestination,
  title: titleOverride,
  taskType: typeOverride,
}: {
  tid: number;
  event?: QuestionEventRef;
  layout: "chip" | "row";
  testId: string;
  markdownDestination?: string;
  title?: string;
  taskType?: string;
}) {
  const { getTaskHref, getTaskEventHref, taskTypes, taskTypesFor } =
    useTaskRoutes();
  const task = useTidProjection(tid, linkView);
  const title = titleOverride || task?.title || `Task #${tid}`;
  return (
    <a
      class={`task-link task-link-${layout}${task?.tint ?? ""}`}
      href={
        event && getTaskEventHref
          ? getTaskEventHref(String(tid), task, event)
          : getTaskHref(String(tid), task)
      }
      data-markdown-destination={markdownDestination}
      data-testid={testId}
      title={title}
    >
      <TaskIdentity
        taskType={typeOverride ?? task?.taskType}
        taskTypes={task ? taskTypesFor(task) : taskTypes}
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
