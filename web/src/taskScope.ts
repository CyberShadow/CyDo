import type { TaskState } from "./types";

export type SearchScope = "project" | "workspace" | "global";

export interface ScopeContext {
  workspace: string;
  projectPath: string | null;
  workspaceProjectPaths: readonly string[];
}

type TaskLocation = Pick<TaskState, "workspace" | "projectPath">;

export function taskInProject(
  task: TaskLocation,
  workspace: string,
  projectPath: string,
): boolean {
  return (
    !!task.projectPath &&
    task.projectPath === projectPath &&
    (!task.workspace || task.workspace === workspace)
  );
}

export function taskInWorkspace(
  task: TaskLocation,
  workspace: string,
  workspaceProjectPaths: readonly string[],
): boolean {
  return task.workspace
    ? task.workspace === workspace
    : task.projectPath !== undefined &&
        workspaceProjectPaths.includes(task.projectPath);
}
