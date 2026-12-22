/** @vitest-environment jsdom */

import { withTaskLinks } from "../test-support/taskLinks";

import { BROWSE_ONLY_REASON } from "../browseOnly";
import { OverlayProvider } from "../overlay";
import { h } from "preact";
import { act } from "preact/test-utils";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { makeTaskState, type TaskState } from "../types";
import type { TaskManager, WorkspaceInfo } from "../useSessionManager";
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
      virtual: false,
      exists: true,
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
      default_agent: "",
      default_task_type: "",
      discovery: "ready",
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
  const navigateToProject = vi.fn();

  const mount = (
    tasks: Map<string, TaskState>,
    tasksLoaded: boolean,
    attention = new Set<number>(),
    workspaces = [workspace],
    inputDraftTids = new Set<number>(),
    taskTypesFor: TaskManager["taskTypesFor"] = () => [
      { name: "plan", icon: "plan-mode", allowed_agents: ["agent"] },
    ],
  ) => {
    roots.render(
      withTaskLinks(
        h(OverlayProvider, {
          children: h(WelcomePage, {
            workspaces,
            readInputDraft: () => "",
            tasksLoaded,
            onNavigateToProject: navigateToProject,
            getProjectHref: () => "/workspace/project",
            getTaskHref: (id: string) => `/task/${id}`,
            notices: {},
            onRefreshWorkspaces: () => {},
            scanState: "idle",
          }),
        }),
        {
          taskTypesFor,
          tasks: new Map(
            [...tasks].map(([uuid, task]) => [
              uuid,
              {
                ...task,
                ordinaryDraftPresent:
                  task.tid !== null && inputDraftTids.has(task.tid),
                needsAttention: task.tid !== null && attention.has(task.tid),
              },
            ]),
          ),
        },
      ),
      container,
    );
  };

  const loadingStatus = () =>
    container.querySelector('.welcome-tasks-loading[role="status"]');

  beforeEach(() => {
    container = roots.create();
    navigateToProject.mockClear();
    workspace = {
      name: "Workspace",
      projects: [
        { name: "Project", path: "/project", virtual: false, exists: true },
      ],
      default_agent: "",
      default_task_type: "",
      discovery: "ready",
    };
  });

  it.each([
    { discovery: "pending", message: "Scanning projects…" },
    { discovery: "failed", message: "Project discovery failed" },
    { discovery: "ready", message: "No projects found" },
  ] as const)(
    "shows an empty $discovery workspace",
    ({ discovery, message }) => {
      workspace.projects = [];
      workspace.discovery = discovery;
      mount(new Map(), true);

      const group = container.querySelector("section.workspace-group")!;
      expect(group.querySelector("h2")?.textContent).toBe("Workspace");
      expect(group.textContent).toContain(message);
      if (discovery === "pending") {
        expect(group.querySelector('[role="status"]')?.textContent).toBe(
          message,
        );
      }
    },
  );

  it("shows a virtual project while its workspace is scanning", () => {
    workspace.discovery = "pending";
    workspace.projects = workspace.projects.map((project) => ({
      ...project,
      virtual: true,
    }));
    mount(new Map(), true);

    const group = container.querySelector("section.workspace-group")!;
    expect(group.querySelector(".project-card-title")?.textContent).toBe(
      "Project",
    );
    expect(group.querySelector('[role="status"]')?.textContent).toBe(
      "Scanning projects…",
    );
  });

  it("hides status-only workspaces when filtering and opens the first project on Enter", async () => {
    const previousState: unknown = window.history.state;
    try {
      mount(new Map(), true, new Set(), [
        { ...workspace, name: "Scanning", discovery: "pending", projects: [] },
        { ...workspace, name: "Failed", discovery: "failed", projects: [] },
        { ...workspace, name: "Empty", projects: [] },
        workspace,
      ]);
      const input = container.querySelector<HTMLInputElement>(
        ".welcome-filter-input",
      )!;
      const pressEnter = async () => {
        const event = new KeyboardEvent("keydown", {
          key: "Enter",
          bubbles: true,
          cancelable: true,
        });
        await act(() => {
          input.dispatchEvent(event);
        });
        return event;
      };
      const groupTitles = () =>
        Array.from(
          container.querySelectorAll(".workspace-group h2"),
          (title) => title.textContent,
        );

      expect(groupTitles()).toEqual([
        "Scanning",
        "Failed",
        "Empty",
        "Workspace",
      ]);
      await pressEnter();
      expect(navigateToProject).toHaveBeenCalledExactlyOnceWith(
        "Workspace",
        "Project",
      );
      navigateToProject.mockClear();

      await act(() => {
        input.value = "proj";
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });

      expect(groupTitles()).toEqual(["Workspace"]);
      const event = await pressEnter();
      expect(navigateToProject).toHaveBeenCalledExactlyOnceWith(
        "Workspace",
        "Project",
      );
      expect(event.defaultPrevented).toBe(true);
    } finally {
      window.history.replaceState(previousState, "");
    }
  });

  it("shows a draft icon for a pending task with loaded messages", () => {
    const task: TaskState = {
      ...makeTaskState(
        42,
        false,
        false,
        "Draft",
        true,
        workspace.name,
        "/project",
      ),
      messages: [
        { id: "m1", type: "user", content: [{ type: "text", text: "Draft" }] },
      ],
    };
    mount(new Map([[task.uuid, task]]), true);

    expect(
      container.querySelector(
        '.project-card-sessions a[href$="/task/42"] .task-type-icon.draft',
      ),
    ).not.toBeNull();
  });

  it("shows a page loading status when the project has no known tasks", () => {
    mount(new Map(), false);

    expect(loadingStatus()?.textContent).toBe("Loading tasks…");
    expect(container.querySelector(".project-card-empty")).toBeNull();
  });

  it("keeps the loading status when the filter matches no projects", async () => {
    const previousState: unknown = window.history.state;
    try {
      mount(new Map(), false);
      expect(container.querySelector(".project-card")).not.toBeNull();

      const input = container.querySelector<HTMLInputElement>(
        ".welcome-filter-input",
      )!;
      await act(() => {
        input.value = "no matching project";
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });

      expect(container.querySelector(".project-card")).toBeNull();
      expect(loadingStatus()?.textContent).toBe("Loading tasks…");

      mount(new Map(), true);
      expect(loadingStatus()).toBeNull();
    } finally {
      window.history.replaceState(previousState, "");
    }
  });

  it("keeps the loading status when all workspaces are collapsed", async () => {
    mount(new Map(), false);
    expect(container.querySelector(".project-card")).not.toBeNull();

    await act(() => {
      container.querySelector<HTMLElement>(".workspace-group-title")!.click();
    });

    expect(container.querySelector(".project-card")).toBeNull();
    expect(loadingStatus()?.textContent).toBe("Loading tasks…");
  });

  it("labels the empty-name workspace Other locations and toggles only its projects", async () => {
    mount(new Map(), true, new Set(), [
      workspace,
      {
        ...workspace,
        name: "",
        projects: [
          {
            name: "/outside/project",
            path: "/outside/project",
            virtual: true,
            exists: true,
          },
        ],
      },
    ]);

    const heading = Array.from(
      container.querySelectorAll<HTMLHeadingElement>(".workspace-group-title"),
    ).find((title) => title.textContent === "Other locations");
    const visibleProjects = () =>
      Array.from(
        container.querySelectorAll<HTMLAnchorElement>(".project-card-title"),
        (title) => title.title,
      );

    expect(heading?.textContent).toBe("Other locations");
    expect(visibleProjects()).toEqual(["Project", "/outside/project"]);

    await act(() => {
      heading!.click();
    });
    expect(visibleProjects()).toEqual(["Project"]);

    await act(() => {
      heading!.click();
    });
    expect(visibleProjects()).toEqual(["Project", "/outside/project"]);
  });

  it("shows the loading status when there are no projects", () => {
    workspace.projects = [];
    mount(new Map(), false);

    expect(loadingStatus()?.textContent).toBe("Loading tasks…");
  });

  it("collapses a workspace named Ungrouped independently of legacy tasks", async () => {
    const task = makeTaskState(7, false, false, "Legacy task");
    mount(new Map([[task.uuid, task]]), true, new Set(), [
      {
        ...workspace,
        name: "Ungrouped",
        projects: [
          { name: "Project", path: "/p", virtual: false, exists: true },
        ],
      },
    ]);

    const [workspaceHeading] = container.querySelectorAll<HTMLHeadingElement>(
      ".workspace-group-title",
    );
    if (!workspaceHeading) throw new Error("Missing workspace heading");
    expect(workspaceHeading.textContent).toBe("Ungrouped");
    await act(() => {
      workspaceHeading.click();
    });

    expect(container.querySelector(".project-card-empty")).toBeNull();
    expect(container.querySelector(".sidebar-label")?.textContent).toBe(
      "Legacy task",
    );
  });

  it("compares workspace and project path as separate identity fields", () => {
    const task = makeTaskState(
      7,
      false,
      false,
      "Pinned task",
      false,
      "w",
      "/a:/b",
    );
    mount(new Map([[task.uuid, task]]), true, new Set(), [
      {
        ...workspace,
        name: "w",
        projects: [
          { name: "Project", path: "/p", virtual: false, exists: true },
        ],
      },
      {
        ...workspace,
        name: "w:/a",
        projects: [
          { name: "Other project", path: "/b", virtual: false, exists: true },
        ],
      },
    ]);

    const rows = container.querySelectorAll(".sidebar-label");
    expect(rows).toHaveLength(1);
    const [row] = rows;
    if (!row) throw new Error("Missing task row");
    expect(
      row.closest(".workspace-group")?.querySelector(".workspace-group-title")
        ?.textContent,
    ).toBe("Ungrouped");
  });

  it("shows a task pinned to an unlisted pair only under Ungrouped", () => {
    const task = makeTaskState(
      7,
      false,
      false,
      "Pinned task",
      false,
      "w",
      "/gone",
    );
    mount(new Map([[task.uuid, task]]), true, new Set(), [
      {
        ...workspace,
        name: "w",
        projects: [
          { name: "Project", path: "/p", virtual: false, exists: true },
        ],
      },
      {
        ...workspace,
        name: "Other",
        projects: [
          {
            name: "Moved project",
            path: "/gone",
            virtual: false,
            exists: true,
          },
        ],
      },
    ]);

    const rows = container.querySelectorAll(".sidebar-label");
    expect(rows).toHaveLength(1);
    const [row] = rows;
    if (!row) throw new Error("Missing task row");
    expect(row.textContent).toBe("Pinned task");
    expect(
      row.closest(".workspace-group")?.querySelector(".workspace-group-title")
        ?.textContent,
    ).toBe("Ungrouped");
    expect(
      row.closest(".project-card")?.querySelector(".project-card-title")
        ?.textContent,
    ).toBe("Legacy tasks");
  });

  it("shows a task pinned to a listed pair only in its project card", () => {
    const task = makeTaskState(
      7,
      false,
      false,
      "Listed task",
      false,
      "Workspace",
      "/project",
    );
    mount(new Map([[task.uuid, task]]), true, new Set(), [
      workspace,
      {
        ...workspace,
        name: "Other",
        projects: [
          {
            name: "Shared project",
            path: "/project",
            virtual: false,
            exists: true,
          },
        ],
      },
    ]);

    const rows = container.querySelectorAll(".sidebar-label");
    expect(rows).toHaveLength(1);
    const [row] = rows;
    if (!row) throw new Error("Missing task row");
    expect(row.textContent).toBe("Listed task");
    expect(
      row.closest(".project-card")?.querySelector(".project-card-title")
        ?.textContent,
    ).toBe("Project");
  });

  it("links an unpinned task to the scope of each project card", () => {
    const task = makeTaskState(
      7,
      false,
      false,
      "Shared task",
      false,
      undefined,
      "/project",
    );
    mount(new Map([[task.uuid, task]]), true, new Set(), [
      workspace,
      {
        ...workspace,
        name: "Other Workspace",
        projects: [
          {
            name: "Shared:Project",
            path: "/project",
            virtual: false,
            exists: true,
          },
        ],
      },
    ]);

    const links = container.querySelectorAll(
      ".project-card-sessions a.sidebar-item",
    );
    expect(
      Array.from(links, (link) => link.getAttribute("href")).sort(),
    ).toEqual([
      "/Other%20Workspace/Shared%3AProject/task/7",
      "/Workspace/Project/task/7",
    ]);
  });

  it("filters a task under Ungrouped by its title", async () => {
    const previousState: unknown = window.history.state;
    try {
      const task = makeTaskState(
        7,
        false,
        false,
        "Pinned task",
        false,
        "Workspace",
        "/gone",
      );
      mount(new Map([[task.uuid, task]]), true);

      const input = container.querySelector<HTMLInputElement>(
        ".welcome-filter-input",
      )!;
      await act(() => {
        input.value = "PINNED";
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });
      expect(container.querySelector(".sidebar-label")?.textContent).toBe(
        "Pinned task",
      );

      await act(() => {
        input.value = "Legacy";
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });
      expect(container.querySelector(".sidebar-label")).toBeNull();
    } finally {
      window.history.replaceState(previousState, "");
    }
  });

  it("labels an empty project as empty after task discovery is complete", () => {
    mount(new Map(), true);

    expect(container.querySelector(".project-card-empty")?.textContent).toBe(
      "No tasks yet",
    );
  });

  it("shows loading alongside known tasks until discovery is complete", () => {
    const knownTask = makeTaskState(
      7,
      false,
      false,
      "Known partial task",
      false,
      "Workspace",
      "/project",
    );
    const tasks = new Map([[knownTask.uuid, knownTask]]);
    mount(tasks, false);
    const taskLink = container.querySelector<HTMLAnchorElement>(
      ".project-card-sessions .sidebar-item",
    );

    expect(taskLink?.textContent).toContain("Known partial task");
    expect(taskLink?.getAttribute("href")).toBe("/Workspace/Project/task/7");
    expect(loadingStatus()?.textContent).toBe("Loading tasks…");
    expect(container.querySelector(".project-card-empty")).toBeNull();

    mount(tasks, true);
    expect(loadingStatus()).toBeNull();
    expect(container.textContent).toContain("Known partial task");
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

  it("splits active sessions into idle and running sections", async () => {
    const tasks = [
      { ...makeTaskState(1), isProcessing: true },
      { ...makeTaskState(2), status: "waiting" as const },
      {
        ...makeTaskState(3),
        status: "waiting" as const,
        hasPendingQuestion: true,
      },
      { ...makeTaskState(4), needsAttention: true },
      { ...makeTaskState(5), alive: true, status: "alive" as const },
    ];
    mount(
      new Map(tasks.map((task) => [task.uuid, task])),
      true,
      new Set([3, 4]),
    );

    const sections = () =>
      Array.from(container.querySelectorAll(".workspace-group"), (section) => ({
        heading: section.querySelector(".workspace-group-title")!.textContent,
        titles: Array.from(
          section.querySelectorAll(".active-sessions-title"),
          (title) => title.textContent,
        ),
      })).filter((section) => section.heading.match(/^(Idle|Running)/));
    expect(sections()).toEqual([
      { heading: "Idle (3)", titles: ["Task 3", "Task 4", "Task 5"] },
      { heading: "Running (2)", titles: ["Task 2", "Task 1"] },
    ]);

    const [idleHeading] = container.querySelectorAll<HTMLHeadingElement>(
      ".workspace-group-title",
    );
    await act(() => {
      idleHeading!.click();
    });
    expect(sections()).toEqual([
      { heading: "Idle (3)", titles: [] },
      { heading: "Running (2)", titles: ["Task 2", "Task 1"] },
    ]);
  });

  it("lists a sleeping task under Running", () => {
    const task = { ...makeTaskState(1), status: "sleeping" as const };
    mount(new Map([[task.uuid, task]]), true);

    const running = [...container.querySelectorAll(".workspace-group")].find(
      (section) =>
        section.querySelector(".workspace-group-title")?.textContent ===
        "Running (1)",
    );
    expect(running?.querySelector(".active-sessions-title")?.textContent).toBe(
      "Task 1",
    );
  });

  it("lists starting and ending tasks under Running", () => {
    const tasks = [
      {
        ...makeTaskState(1),
        status: "alive" as const,
        alive: true,
        ending: true,
      },
      {
        ...makeTaskState(2),
        status: "alive" as const,
        alive: true,
        endRequested: true,
      },
      // Starting drafts: with a process, and sent but not yet alive.
      { ...makeTaskState(3), alive: true },
      {
        ...makeTaskState(4),
        pendingSeals: [{ id: "seal", text: "go", images: [] }],
      },
      {
        ...makeTaskState(5),
        status: "alive" as const,
        alive: true,
        ending: true,
        hasPendingQuestion: true,
      },
      { ...makeTaskState(6), status: "alive" as const, alive: true },
      // Stale ending flags on a stopped task do not make it active.
      { ...makeTaskState(7), ending: true, endRequested: true },
    ];
    mount(new Map(tasks.map((task) => [task.uuid, task])), true);

    const titles = (heading: string) =>
      Array.from(
        [...container.querySelectorAll(".workspace-group")]
          .find((section) =>
            section
              .querySelector(".workspace-group-title")
              ?.textContent.startsWith(heading),
          )!
          .querySelectorAll(".active-sessions-title"),
        (title) => title.textContent,
      ).sort();
    expect(titles("Running")).toEqual(["Task 1", "Task 2", "Task 3", "Task 4"]);
    expect(titles("Idle")).toEqual(["Task 5", "Task 6"]);
  });

  it("omits an empty active sessions section", () => {
    const task = { ...makeTaskState(1), isProcessing: true };
    mount(new Map([[task.uuid, task]]), true);

    const headings = Array.from(
      container.querySelectorAll(".workspace-group-title"),
      (h) => h.textContent,
    );
    expect(headings).toContain("Running (1)");
    expect(headings.some((h) => h.startsWith("Idle"))).toBe(false);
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

  it("marks drafted rows in active sessions, project cards and Legacy tasks", () => {
    const tasks = [
      {
        ...makeTaskState(1, true),
        taskType: "plan",
        workspace: "Workspace",
        projectPath: "/project",
      },
      {
        ...makeTaskState(2, true),
        workspace: "Workspace",
        projectPath: "/project",
      },
      { ...makeTaskState(3), status: "completed" as const },
      { ...makeTaskState(4), status: "completed" as const },
    ];
    mount(
      new Map(tasks.map((task) => [task.uuid, task])),
      true,
      new Set(),
      undefined,
      new Set([1, 3]),
    );

    const pencil = ".task-type-icon-draft-pencil";
    for (const [prefix, draftedTid, plainTid] of [
      ['.active-sessions-row[href="/task/', 1, 2],
      ['.project-card-sessions a[href="/Workspace/Project/task/', 1, 2],
      ['.project-card-sessions a[href="/task/', 3, 4],
    ] as const) {
      const row = (tid: number) =>
        container.querySelector(`${prefix}${tid}"]`)!;
      expect(row(draftedTid).querySelector(pencil)).not.toBeNull();
      expect(row(plainTid).querySelector(pencil)).toBeNull();
    }
  });

  it("names the task type on attention icons in project and Legacy rows", () => {
    const tasks = [
      {
        ...makeTaskState(1, true),
        taskType: "plan",
        workspace: "Workspace",
        projectPath: "/project",
      },
      { ...makeTaskState(2, true), taskType: "plan" },
    ];
    mount(
      new Map(tasks.map((task) => [task.uuid, task])),
      true,
      new Set([1, 2]),
    );

    const icons = Array.from(
      container.querySelectorAll(
        ".project-card-sessions .task-type-icon-check",
      ),
    );
    expect(icons.map((icon) => icon.getAttribute("title"))).toEqual([
      "plan — needs attention",
      "plan — needs attention",
    ]);
  });

  it("names the task type on a project card row", () => {
    const task = {
      ...makeTaskState(1),
      taskType: "plan",
      workspace: "Workspace",
      projectPath: "/project",
    };
    mount(new Map([[task.uuid, task]]), true);

    expect(
      container
        .querySelector(".project-card-sessions .task-type-icon-plan-mode")
        ?.getAttribute("title"),
    ).toBe("plan");
  });

  it("uses each task's project catalog on the welcome page", () => {
    workspace.projects = [
      { name: "Project", path: "/proj", virtual: false, exists: true },
      { name: "Other", path: "/other", virtual: false, exists: true },
    ];
    const tasks = [
      {
        ...makeTaskState(1, true),
        taskType: "flaky_investigator",
        projectPath: "/proj",
      },
      {
        ...makeTaskState(2, true),
        taskType: "flaky_investigator",
        projectPath: "/other",
      },
      { ...makeTaskState(3, true), taskType: "plan", projectPath: "/other" },
    ].map((task) => ({ ...task, workspace: workspace.name }));
    const globalTypes = [
      { name: "plan", icon: "plan", allowed_agents: ["agent"] },
    ];
    const projectTypes = [
      ...globalTypes,
      { name: "flaky_investigator", icon: "bug", allowed_agents: ["agent"] },
    ];

    mount(
      new Map(tasks.map((task) => [task.uuid, task])),
      true,
      new Set(),
      [workspace],
      new Set(),
      ({ workspace: name, projectPath }) =>
        name === workspace.name && projectPath === "/proj"
          ? projectTypes
          : globalTypes,
    );

    for (const [tid, icon] of [
      [1, "bug"],
      [2, "dot"],
      [3, "plan"],
    ]) {
      const linkWithIcon = `a[href$="/task/${tid}"] .task-type-icon-${icon}`;
      expect(
        container.querySelector(`.active-sessions-table ${linkWithIcon}`),
      ).not.toBeNull();
      expect(
        container.querySelector(`.project-card-sessions ${linkWithIcon}`),
      ).not.toBeNull();
    }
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

    const control = container.querySelector("a.sidebar-new-btn");
    expect(control?.getAttribute("href")).toBe("/workspace/project");
    expect(control?.getAttribute("title")).toBe("New task");
    expect(control?.textContent).toBe("");
    expect(control?.querySelector(".action-icon > svg")).toBeTruthy();
  });

  it("disables the new-task control only in Other locations", () => {
    mount(new Map(), true, new Set(), [
      workspace,
      {
        ...workspace,
        name: "",
        projects: [
          {
            name: "/outside/project",
            path: "/outside/project",
            virtual: false,
            exists: true,
          },
        ],
      },
    ]);

    const cards = Array.from(container.querySelectorAll(".project-card"));
    const outside = cards.find(
      (card) =>
        card.querySelector(".project-card-title")?.textContent ===
        "/outside/project",
    )!;
    const named = cards.find(
      (card) =>
        card.querySelector(".project-card-title")?.textContent === "Project",
    )!;
    const control = outside.querySelector(
      'span.sidebar-new-btn[aria-disabled="true"]',
    );
    expect(control?.getAttribute("title")).toBe(BROWSE_ONLY_REASON);
    expect(control?.textContent).toBe("");
    expect(control?.querySelector(".action-icon > svg")).toBeTruthy();
    expect(outside.querySelector("a.sidebar-new-btn")).toBeNull();
    expect(named.querySelector("a.sidebar-new-btn")).not.toBeNull();
  });

  it("renders a labeled SVG button to refresh the project list", () => {
    mount(new Map(), true);

    const button = container.querySelector("button.refresh-workspaces-btn");
    expect(button?.getAttribute("aria-label")).toBe("Refresh project list");
    expect(button?.textContent).toBe("");
    expect(button?.querySelector(".action-icon > svg")).toBeTruthy();
  });

  it("renders no new-task link for a missing project directory", () => {
    workspace = {
      name: "Workspace",
      projects: [
        { name: "Project", path: "/project", virtual: true, exists: false },
      ],
      default_agent: "",
      default_task_type: "",
      discovery: "ready",
    };
    mount(new Map(), true);

    const control = container.querySelector(".project-card .sidebar-new-btn");
    expect(control?.tagName).toBe("SPAN");
    expect(control?.getAttribute("aria-disabled")).toBe("true");
    expect(container.querySelector("a.sidebar-new-btn")).toBeNull();
  });
});
