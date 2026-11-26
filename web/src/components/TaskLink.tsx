import { createContext } from "preact";
import { useContext } from "preact/hooks";
import type { TaskState } from "../types";
import type { TypeInfo } from "../useSessionManager";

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
