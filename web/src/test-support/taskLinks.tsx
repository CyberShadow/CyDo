import { TaskStore } from "../taskStore";
import { TaskStoreContext } from "../useTaskStore";
import { taskPath } from "../routing";
import type { ComponentChild } from "preact";
import { TaskRoutesContext } from "../components/TaskLink";
import type { TaskManager } from "../useSessionManager";
import type { TaskState } from "../types";

export function withTaskLinks(
  children: ComponentChild,
  {
    getTaskHref = (id: string) => taskPath(null, null, id),
    tasks = new Map<string, TaskState>(),
    taskTypes = [],
    taskTypesFor = () => taskTypes,
    store = new TaskStore(),
  }: {
    getTaskHref?: TaskManager["getTaskHref"];
    tasks?: Map<string, TaskState>;
    taskTypes?: TaskManager["typeInfo"];
    taskTypesFor?: TaskManager["taskTypesFor"];
    store?: TaskStore;
  } = {},
) {
  store.publish(
    Array.from(tasks.values(), (task) => [task.uuid, task]),
    "always",
  );
  return (
    <TaskStoreContext.Provider value={store}>
      <TaskRoutesContext.Provider
        value={{
          getTaskHref,
          taskTypes,
          taskTypesFor,
        }}
      >
        {children}
      </TaskRoutesContext.Provider>
    </TaskStoreContext.Provider>
  );
}
