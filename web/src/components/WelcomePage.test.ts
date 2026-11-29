/** @vitest-environment jsdom */

import { OverlayProvider } from "../overlay";
import { h } from "preact";
import { beforeEach, describe, expect, it } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { makeTaskState, type TaskState } from "../types";
import type { WorkspaceInfo } from "../useSessionManager";
import { sortFilteredWorkspaceGroups, WelcomePage } from "./WelcomePage";

type FilteredWorkspaceGroups = Parameters<
  typeof sortFilteredWorkspaceGroups
>[0];
type FilteredWorkspaceGroup = FilteredWorkspaceGroups[number];
type ProjectMatch = FilteredWorkspaceGroup["projects"][number];

function makeProjectMatch(
  workspaceName: string,
  projectName: string,
  options: { active?: boolean; maxLastActive?: number } = {},
): ProjectMatch {
  const { active = false, maxLastActive = 0 } = options;
  return {
    project: {
      name: projectName,
      path: `/tmp/${workspaceName}/${projectName}`,
    },
    tasks: [],
    active,
    maxLastActive,
  };
}

function makeWorkspaceGroup(
  workspaceName: string,
  projects: ProjectMatch[],
): FilteredWorkspaceGroup {
  return {
    workspace: {
      name: workspaceName,
      projects: projects.map(({ project }) => project),
    },
    projects,
  };
}

function workspaceOrder(groups: FilteredWorkspaceGroups): string[] {
  return groups.map((group) => group.workspace.name);
}

describe("sortFilteredWorkspaceGroups", () => {
  it("sorts filtered workspaces by the best visible project across groups", () => {
    const groups: FilteredWorkspaceGroups = [
      makeWorkspaceGroup("Recent Inactive", [
        makeProjectMatch("Recent Inactive", "match-zeta", {
          active: false,
          maxLastActive: 300,
        }),
      ]),
      makeWorkspaceGroup("Older Active", [
        makeProjectMatch("Older Active", "match-beta", {
          active: true,
          maxLastActive: 100,
        }),
      ]),
      makeWorkspaceGroup("Newest Active", [
        makeProjectMatch("Newest Active", "match-alpha", {
          active: true,
          maxLastActive: 400,
        }),
      ]),
    ];

    const sorted = sortFilteredWorkspaceGroups([...groups], "match");

    expect(workspaceOrder(sorted)).toEqual([
      "Newest Active",
      "Older Active",
      "Recent Inactive",
    ]);
  });

  it("preserves the original workspace order when the filter is empty", () => {
    const groups: FilteredWorkspaceGroups = [
      makeWorkspaceGroup("Zulu", [
        makeProjectMatch("Zulu", "project-zulu", {
          active: false,
          maxLastActive: 1,
        }),
      ]),
      makeWorkspaceGroup("Alpha", [
        makeProjectMatch("Alpha", "project-alpha", {
          active: true,
          maxLastActive: 999,
        }),
      ]),
    ];

    const sorted = sortFilteredWorkspaceGroups(groups, "");

    expect(workspaceOrder(sorted)).toEqual(["Zulu", "Alpha"]);
  });

  it("uses project and workspace names as deterministic tie-breakers", () => {
    const groups: FilteredWorkspaceGroups = [
      makeWorkspaceGroup("Zulu Workspace", [
        makeProjectMatch("Zulu Workspace", "alpha-project", {
          active: false,
          maxLastActive: 200,
        }),
      ]),
      makeWorkspaceGroup("Bravo Workspace", [
        makeProjectMatch("Bravo Workspace", "beta-project", {
          active: false,
          maxLastActive: 200,
        }),
      ]),
      makeWorkspaceGroup("Alpha Workspace", [
        makeProjectMatch("Alpha Workspace", "alpha-project", {
          active: false,
          maxLastActive: 200,
        }),
      ]),
    ];

    const sorted = sortFilteredWorkspaceGroups([...groups], "project");

    expect(workspaceOrder(sorted)).toEqual([
      "Alpha Workspace",
      "Zulu Workspace",
      "Bravo Workspace",
    ]);
  });
});

describe("WelcomePage", () => {
  const roots = ownedRoots();
  let container: HTMLDivElement;
  let workspace: WorkspaceInfo;

  const mount = (
    tasks: Map<string, TaskState>,
    tasksLoaded: boolean,
    attention = new Set<number>(),
  ) => {
    roots.render(
      h(OverlayProvider, {
        children: h(WelcomePage, {
          workspaces: [workspace],
          tasks,
          tasksLoaded,
          attention,
          onNavigateToProject: () => {},
          getProjectHref: () => "/workspace/project",
          getTaskHref: (id: string) => `/task/${id}`,
          taskTypes: [],
          notices: {},
          onRefreshWorkspaces: () => {},
          scanState: "idle",
        }),
      }),
      container,
    );
  };

  beforeEach(() => {
    container = roots.create();
    workspace = {
      name: "Workspace",
      projects: [{ name: "Project", path: "/project" }],
    };
  });

  it("labels an empty project as loading while task discovery is partial", () => {
    mount(new Map(), false);

    expect(container.querySelector(".project-card-empty")?.textContent).toBe(
      "Loading tasks…",
    );
  });

  it("labels an empty project as empty after task discovery is complete", () => {
    mount(new Map(), true);

    expect(container.querySelector(".project-card-empty")?.textContent).toBe(
      "No tasks yet",
    );
  });

  it("shows known tasks immediately while discovery is still partial", () => {
    const knownTask = makeTaskState(
      7,
      false,
      false,
      "Known partial task",
      false,
      "Workspace",
      "/project",
    );
    mount(new Map([[knownTask.uuid, knownTask]]), false);
    const taskLink = container.querySelector<HTMLAnchorElement>(
      ".project-card-sessions .sidebar-item",
    );

    expect(taskLink?.textContent).toContain("Known partial task");
    expect(taskLink?.getAttribute("href")).toBe("/workspace/project/task/7");
    expect(container.querySelector(".project-card-empty")).toBeNull();
  });

  it("orders active sessions by question, attention, and recency", () => {
    const tasks = [
      {
        ...makeTaskState(1),
        lastActive: 10,
        hasPendingQuestion: true,
        needsAttention: true,
      },
      {
        ...makeTaskState(2),
        lastActive: 20,
        hasPendingQuestion: true,
        needsAttention: false,
      },
      { ...makeTaskState(3), lastActive: 30, needsAttention: true },
      { ...makeTaskState(4), lastActive: 40, needsAttention: true },
      { ...makeTaskState(5), lastActive: 50, alive: true },
      { ...makeTaskState(6), lastActive: 60, alive: true },
    ];
    mount(
      new Map(tasks.map((task) => [task.uuid, task])),
      true,
      new Set([1, 3, 4]),
    );

    const titles = container.querySelectorAll(".active-sessions-title");
    expect(Array.from(titles, (title) => title.textContent)).toEqual([
      "Task 2",
      "Task 1",
      "Task 4",
      "Task 3",
      "Task 6",
      "Task 5",
    ]);
  });

  it("shows the question highlight and icon for a session that also needs attention", () => {
    const task = {
      ...makeTaskState(7),
      hasPendingQuestion: true,
      needsAttention: true,
    };
    mount(new Map([[task.uuid, task]]), true, new Set([7]));

    const row = container.querySelector(".active-sessions-row.asking")!;
    expect(row.classList.contains("attention")).toBe(false);
    expect(
      row.querySelector(".task-type-icon.task-type-icon-question.asking"),
    ).not.toBeNull();
    expect(row.querySelector(".task-type-icon-check")).toBeNull();
    expect(
      getComputedStyle(row.querySelector(".task-type-icon-question.asking")!)
        .maskImage,
    ).toContain("data:image/svg+xml");
  });

  it("links active session rows to their tasks", () => {
    const activeTask = makeTaskState(
      7,
      true,
      false,
      "Active task",
      false,
      "Workspace",
      "/project",
    );
    mount(new Map([[activeTask.uuid, activeTask]]), true);

    const row = container.querySelector("a.active-sessions-row");

    expect(row?.textContent).toContain("Active task");
    expect(row?.getAttribute("href")).toBe("/task/7");
  });

  it("links the new-task control to the project", () => {
    mount(new Map(), true);

    expect(
      container.querySelector("a.sidebar-new-btn")?.getAttribute("href"),
    ).toBe("/workspace/project");
  });

  it("renders no new-task link for a missing project directory", () => {
    workspace = {
      name: "Workspace",
      projects: [
        { name: "Project", path: "/project", virtual: true, exists: false },
      ],
    };
    mount(new Map(), true);

    const control = container.querySelector(".project-card .sidebar-new-btn");
    expect(control?.tagName).toBe("SPAN");
    expect(control?.getAttribute("aria-disabled")).toBe("true");
    expect(container.querySelector("a.sidebar-new-btn")).toBeNull();
  });
});
