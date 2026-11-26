import type { ComponentChild } from "preact";
import {
  TaskLinkContext,
  type TaskLinkDirectory,
} from "../components/TaskLink";

const taskLinks: TaskLinkDirectory = {
  tasks: new Map(),
  getTask: () => undefined,
  getTaskHref: (id) => `/task/${id}`,
  taskTypes: [],
};

export function withTaskLinks(
  children: ComponentChild,
  getTaskHref?: TaskLinkDirectory["getTaskHref"],
) {
  return (
    <TaskLinkContext.Provider
      value={getTaskHref ? { ...taskLinks, getTaskHref } : taskLinks}
    >
      {children}
    </TaskLinkContext.Provider>
  );
}
