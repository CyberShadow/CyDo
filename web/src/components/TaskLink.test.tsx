// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { taskIndexKeys, taskLinkStatus } from "../taskProjections";
import { TaskStore } from "../taskStore";
import { makeTaskState, type TaskState } from "../types";
import { TaskStoreContext } from "../useTaskStore";
import {
  findNativeChildTid,
  findResourceTask,
  TaskLink,
  TaskRoutesContext,
} from "./TaskLink";
import { ResourceTaskNotice } from "./ResourceTaskNotice";
import { withTaskLinks } from "../test-support/taskLinks";

describe("taskLinkStatus", () => {
  const cases: [
    string,
    Partial<TaskState>,
    ReturnType<typeof taskLinkStatus>,
  ][] = [
    [
      "processing",
      { isProcessing: true },
      { tone: "processing", label: "Running" },
    ],
    [
      "waiting",
      { isProcessing: true, status: "waiting" },
      { tone: "waiting", label: "Waiting" },
    ],
    ["alive", { alive: true }, { tone: "alive", label: "Active" }],
    [
      "ending",
      { alive: true, ending: true, canKill: true },
      { tone: "ending", label: "Ending" },
    ],
    ["failed", { status: "failed" }, { tone: "failed", label: "Failed" }],
    ["resumable", { resumable: true }, { tone: "resumable", label: "Stopped" }],
    [
      "importable",
      { status: "importable" },
      { tone: "importable", label: "Importable" },
    ],
    [
      "completed",
      { status: "completed" },
      { tone: "completed", label: "Done" },
    ],
    ["draft", { status: "pending" }, { tone: "draft", label: "Draft" }],
    ["empty class", { status: "active" }, undefined],
    [
      "attention overrides processing",
      { isProcessing: true, needsAttention: true },
      { tone: "alive", label: "Needs attention" },
    ],
    [
      "pending question overrides attention and processing",
      { isProcessing: true, needsAttention: true, hasPendingQuestion: true },
      { tone: "asking", label: "Asking" },
    ],
  ];

  it.each(cases)("%s", (_name, overrides, expected) => {
    expect(taskLinkStatus({ ...makeTaskState(7), ...overrides })).toEqual(
      expected,
    );
  });
});

describe("TaskLink", () => {
  const roots = ownedRoots();
  const title = "Investigate why the widget stops responding";
  const runningTask = {
    ...makeTaskState(7, true, false, title),
    taskType: "bug",
    isProcessing: true,
  };

  beforeEach(() => {
    vi.stubGlobal("CSS", { escape: (value: string) => value });
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  function mountChip(initialTask?: TaskState, taskType?: string) {
    const root = roots.create();
    const store = new TaskStore();
    const getTaskHref = (id: string) => `/workspace/task/${id}`;

    function publish(task: TaskState) {
      return act(() => {
        store.publish([[task.uuid, task]], "always");
      });
    }

    if (initialTask) store.publish([[initialTask.uuid, initialTask]], "always");
    roots.render(
      <TaskStoreContext.Provider value={store}>
        <TaskRoutesContext.Provider
          value={{
            getTaskHref,
            taskTypes: [
              {
                name: "flaky_investigator",
                icon: "research",
                allowed_agents: ["agent"],
              },
            ],
            taskTypesFor: ({ workspace, projectPath }) =>
              workspace === "source" && projectPath === "/proj"
                ? [
                    {
                      name: "flaky_investigator",
                      icon: "bug",
                      allowed_agents: ["agent"],
                    },
                  ]
                : [],
          }}
        >
          <TaskLink
            tid={7}
            layout="chip"
            testId="target-task"
            taskType={taskType}
          />
        </TaskRoutesContext.Provider>
      </TaskStoreContext.Provider>,
      root,
    );
    return {
      root,
      publish,
      clear: () =>
        act(() => {
          store.clear();
        }),
    };
  }

  it("renders the known task's identity and status in a single anchor", () => {
    const { root } = mountChip(runningTask);
    expect(root.querySelectorAll("a")).toHaveLength(1);
    const anchor = root.querySelector<HTMLAnchorElement>("a.task-link-chip")!;

    expect(anchor.getAttribute("href")).toBe("/workspace/task/7");
    expect(anchor.dataset.testid).toBe("target-task");
    expect(anchor.title).toBe(title);
    expect(
      anchor.querySelector(".task-link-icon .task-type-icon-bug.processing"),
    ).not.toBeNull();
    expect(anchor.querySelector(".task-link-title")?.textContent).toBe(title);
    expect(anchor.querySelector(".task-link-status")?.textContent).toBe(
      "Running",
    );
    const chevron = anchor.querySelector(".task-link-chevron");
    expect(chevron?.textContent).toBe("");
    expect(chevron?.querySelector("svg")).toBeTruthy();
  });

  it.each([undefined, "flaky_investigator"])(
    "uses the linked task's project catalog with type override %s",
    (override) => {
      const { root } = mountChip(
        {
          ...runningTask,
          workspace: "source",
          projectPath: "/proj",
          taskType: override === undefined ? "flaky_investigator" : "plan",
        },
        override,
      );

      expect(
        root.querySelector(".task-link-icon .task-type-icon-bug"),
      ).not.toBeNull();
    },
  );

  it("uses the route catalog for a type override while the linked task is missing", async () => {
    const { root, publish } = mountChip(undefined, "flaky_investigator");

    expect(
      root.querySelector(".task-link-icon .task-type-icon-research"),
    ).not.toBeNull();

    await publish({
      ...runningTask,
      workspace: "source",
      projectPath: "/other",
    });

    expect(
      root.querySelector(".task-link-icon .task-type-icon-dot"),
    ).not.toBeNull();
  });

  it("renders a fallback title and dot icon for an unknown task", () => {
    const { root } = mountChip();
    const anchor = root.querySelector<HTMLAnchorElement>("a.task-link-chip")!;

    expect(anchor.querySelector(".task-link-title")?.textContent).toBe(
      "Task #7",
    );
    expect(
      anchor.querySelector(".task-link-icon .task-type-icon-dot"),
    ).not.toBeNull();
    expect(anchor.querySelector(".task-link-status")).toBeNull();
  });

  it("uses the fallback label and tooltip for a known task with an empty title", () => {
    const { root } = mountChip(makeTaskState(7, true, false, ""));
    const anchor = root.querySelector<HTMLAnchorElement>("a.task-link-chip")!;

    expect(anchor.querySelector(".task-link-title")?.textContent).toBe(
      "Task #7",
    );
    expect(anchor.title).toBe("Task #7");
  });

  it("updates a missing link when its tid is published, cleared, and reused", async () => {
    const { root, publish, clear } = mountChip();
    const linkTitle = () => root.querySelector(".task-link-title")?.textContent;

    expect(linkTitle()).toBe("Task #7");
    await publish(runningTask);
    expect(linkTitle()).toBe(title);
    await clear();
    expect(linkTitle()).toBe("Task #7");
    await publish(makeTaskState(7, true, false, "Replacement task"));
    expect(linkTitle()).toBe("Replacement task");
  });

  it("updates the status in place when the task finishes", async () => {
    const { root, publish } = mountChip(runningTask);
    const anchor = root.querySelector("a")!;
    expect(anchor.querySelector(".task-link-status")?.textContent).toBe(
      "Running",
    );

    await publish({
      ...runningTask,
      alive: false,
      isProcessing: false,
      status: "completed",
    });

    expect(root.querySelector("a")).toBe(anchor);
    expect(anchor.querySelector(".task-link-status")?.textContent).toBe("Done");
  });

  it("lets a plain click reach window", () => {
    const { root } = mountChip(runningTask);
    const anchor = root.querySelector("a")!;
    const onClick = vi.fn((event: MouseEvent) => {
      event.preventDefault();
    });
    window.addEventListener("click", onClick);

    try {
      anchor.click();
      expect(onClick).toHaveBeenCalledTimes(1);
      expect(onClick.mock.calls[0]?.[0].target).toBe(anchor);
    } finally {
      window.removeEventListener("click", onClick);
    }
  });
});

describe("resource task links", () => {
  const resource = (tid: number, parentTid: number, resourceId: string) => ({
    ...makeTaskState(tid),
    parentTid,
    resourceId,
    resourceKind: "claude_subagent" as const,
  });
  const nested = resource(5, 4, "shared-id");
  const other = resource(3, 2, "shared-id");
  const tasks = new Map<string, TaskState>([
    ["3", other],
    ["5", nested],
    ["4", resource(4, 1, "parent")],
    ["1", makeTaskState(1, false, false, "Original session")],
    ["2", makeTaskState(2)],
  ]);
  const roots = ownedRoots();

  it("finds a nested native ID within the requested owner", () => {
    const directory = {
      tasks,
      getTask: (tid: number) => tasks.get(String(tid)),
    };
    expect(findResourceTask(directory, 1, "claude_subagent", "shared-id")).toBe(
      nested,
    );
    expect(findResourceTask(directory, 2, "claude_subagent", "shared-id")).toBe(
      other,
    );
    expect(
      findResourceTask(directory, 4, "claude_subagent", "shared-id"),
    ).toBeUndefined();
  });

  it("distinguishes resource kinds that share an owner and native ID", () => {
    const backup: TaskState = {
      ...resource(6, 1, "shared-id"),
      resourceKind: "claude_pre_undo",
    };
    const mixed = new Map([["6", backup], ...tasks]);
    const directory = {
      tasks: mixed,
      getTask: (tid: number) => mixed.get(String(tid)),
    };
    expect(findResourceTask(directory, 1, "claude_subagent", "shared-id")).toBe(
      nested,
    );
    expect(findResourceTask(directory, 1, "claude_pre_undo", "shared-id")).toBe(
      backup,
    );
  });

  it("keeps a link to the owner on the missing-resource tombstone", () => {
    const root = roots.create();
    roots.render(
      withTaskLinks(<ResourceTaskNotice task={nested} missing />, { tasks }),
      root,
    );

    expect(root.textContent).toContain(
      "This subagent no longer exists in Claude.",
    );
    const link = root.querySelector('[data-testid="resource-owner-link"]');
    expect(link?.getAttribute("href")).toBe("/task/1");
    expect(link?.textContent).toContain("Original session");
  });
});

describe("native child links in copied history", () => {
  const kind = "opencode_session";
  const resourceId = "shared-session";

  function lineageRow(tid: number, overrides: Partial<TaskState> = {}) {
    const task = { ...makeTaskState(tid), ...overrides };
    return [task.uuid, taskIndexKeys.lineage(task)] as const;
  }

  const tasks = new Map([
    lineageRow(1),
    lineageRow(2, {
      parentTid: 1,
      resourceKind: kind,
      resourceId: "parent-session",
    }),
    lineageRow(3, { parentTid: 2, resourceKind: kind, resourceId }),
    lineageRow(4, { parentTid: 1, relationType: "fork" }),
    lineageRow(5, { parentTid: 1, relationType: "undo-backup" }),
    lineageRow(6, { parentTid: 2, relationType: "fork" }),
    lineageRow(7, { parentTid: 4, relationType: "fork" }),
    lineageRow(8, { parentTid: 1, relationType: "subtask" }),
    lineageRow(9, { parentTid: 8, relationType: "fork" }),
  ]);

  it.each([
    ["a fork of the owner", 4],
    ["an undo backup of the owner", 5],
    ["a fork of a child row", 6],
    ["a fork of a fork", 7],
  ])("finds the original child from %s", (_description, tid) => {
    expect(findNativeChildTid(tasks, tid, kind, resourceId)).toBe(3);
  });

  it("stops at a subtask relation", () => {
    expect(findNativeChildTid(tasks, 9, kind, resourceId)).toBeUndefined();
  });

  it("returns no child for an unknown resource ID", () => {
    expect(findNativeChildTid(tasks, 7, kind, "unknown")).toBeUndefined();
  });

  it("prefers a child owned by the viewed fork", () => {
    const withDirectChild = new Map(tasks);
    withDirectChild.set(
      ...lineageRow(10, { parentTid: 4, resourceKind: kind, resourceId }),
    );
    expect(findNativeChildTid(withDirectChild, 4, kind, resourceId)).toBe(10);
  });
});
