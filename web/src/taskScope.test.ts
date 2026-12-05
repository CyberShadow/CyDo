import { expect, it } from "vitest";
import { taskInProject, taskInWorkspace } from "./taskScope";
import { makeTaskState } from "./types";

it.each([
  { workspace: "work", path: "/project", matches: true },
  { workspace: "other", path: "/project", matches: false },
  { workspace: "work", path: "/sibling", matches: false },
  { workspace: "", path: "/project", matches: true },
  { workspace: "work", path: undefined, matches: false },
])(
  "matches project membership for workspace '$workspace' and path $path",
  ({ workspace, path, matches }) => {
    const task = { ...makeTaskState(1), workspace, projectPath: path };

    expect(taskInProject(task, "work", "/project")).toBe(matches);
  },
);

it.each([
  { workspace: "work", path: undefined, matches: true },
  { workspace: "other", path: "/project", matches: false },
  { workspace: "", path: "/sibling", matches: true },
  { workspace: "", path: "/elsewhere", matches: false },
])(
  "matches workspace membership for workspace '$workspace' and path $path",
  ({ workspace, path, matches }) => {
    const task = { ...makeTaskState(1), workspace, projectPath: path };

    expect(taskInWorkspace(task, "work", ["/project", "/sibling"])).toBe(
      matches,
    );
  },
);
