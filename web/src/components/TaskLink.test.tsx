// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { makeTaskState, type TaskState } from "../types";
import { TaskLink, TaskLinkContext, taskLinkStatus } from "./TaskLink";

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

  function mountChip(initialTask?: TaskState) {
    const root = roots.create();
    const chip = <TaskLink tid={7} layout="chip" testId="target-task" />;
    let tasks: Map<string, TaskState>;
    const getTask = (tid: number) => tasks.get(String(tid));
    const getTaskHref = (id: string) => `/workspace/task/${id}`;

    function publish(task?: TaskState) {
      tasks = task ? new Map([["7", task]]) : new Map<string, TaskState>();
      roots.render(
        <TaskLinkContext.Provider
          value={{ tasks, getTask, getTaskHref, taskTypes: [] }}
        >
          {chip}
        </TaskLinkContext.Provider>,
        root,
      );
    }

    publish(initialTask);
    return { root, publish };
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
    expect(anchor.querySelector(".task-link-chevron")?.textContent).toBe("›");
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

  it("updates the status in place when the task finishes", () => {
    const { root, publish } = mountChip(runningTask);
    const anchor = root.querySelector("a")!;
    expect(anchor.querySelector(".task-link-status")?.textContent).toBe(
      "Running",
    );

    publish({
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
