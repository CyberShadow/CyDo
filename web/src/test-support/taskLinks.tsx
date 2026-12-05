import { TaskStore } from "../taskStore";
import { TaskStoreContext } from "../useTaskStore";
import { taskPath } from "../routing";
import type { ComponentChild } from "preact";
import { TaskRoutesContext } from "../components/TaskLink";
import type { TaskState } from "../types";

export function withTaskLinks(
  children: ComponentChild,
  {
    getTaskHref = (id: string) => taskPath(null, null, id),
    tasks = new Map<string, TaskState>(),
    taskTypes = [] as import("../useSessionManager").TypeInfo[],
  } = {},
) {
  const store = new TaskStore();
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
        }}
      >
        {children}
      </TaskRoutesContext.Provider>
    </TaskStoreContext.Provider>
  );
}
