import { TaskStore } from "../taskStore";
import { TaskStoreContext } from "../useTaskStore";
import type { ComponentChild } from "preact";
import { TaskLinkContext } from "../components/TaskLink";
import type { TaskState } from "../types";

export function withTaskLinks(
  children: ComponentChild,
  {
    getTaskHref = (id: string) => `/task/${id}`,
    tasks = new Map<string, TaskState>(),
  } = {},
) {
  const store = new TaskStore();
  store.publish(
    Array.from(tasks.values(), (task) => [task.uuid, task]),
    "always",
  );
  return (
    <TaskStoreContext.Provider value={store}>
      <TaskLinkContext.Provider
        value={{
          tasks,
          getTask: (tid) => tasks.get(String(tid)),
          getTaskHref,
          taskTypes: [],
        }}
      >
        {children}
      </TaskLinkContext.Provider>
    </TaskStoreContext.Provider>
  );
}
