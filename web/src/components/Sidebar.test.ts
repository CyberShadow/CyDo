/** @vitest-environment jsdom */

import { h } from "preact";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { ownedRoots } from "../test-support/preactAct";

import { computeStatusClass, isTaskWaiting } from "../taskStatus";

import sidebarStyles from "../styles.css?inline";

vi.hoisted(() => {
  vi.stubGlobal("CSS", { escape: (value: string) => value });
  vi.stubGlobal(
    "IntersectionObserver",
    class {
      observe() {}
      disconnect() {}
    },
  );
});

import {
  buildTree,
  computeGlobalAttention,
  flatTaskOrder,
  flattenTree,
  Sidebar,
  shouldHandleSidebarAltArchive,
  type SidebarTask,
} from "./Sidebar";

describe("computeGlobalAttention", () => {
  const completed = {
    projectPath: "/other",
    hasPendingQuestion: false,
    needsAttention: true,
  };
  const asking = {
    projectPath: "/current",
    hasPendingQuestion: true,
    needsAttention: false,
  };

  it("prioritizes questions over completed turns across projects", () => {
    const tasks = new Set([completed, asking]);

    expect(computeGlobalAttention(tasks)).toBe("question");
    expect(computeGlobalAttention(tasks, "/unrelated")).toBe("question");
  });

  it("excludes signals from the specified project", () => {
    expect(computeGlobalAttention([completed, asking], "/current")).toBe(
      "attention",
    );
    expect(computeGlobalAttention([completed], "/other")).toBeNull();
  });

  it("includes a question from a task without a project in the global result", () => {
    expect(
      computeGlobalAttention([{ ...asking, projectPath: undefined }]),
    ).toBe("question");
  });
});

describe("Sidebar Home button", () => {
  const roots = ownedRoots();

  it("indicates that a session needs an answer", () => {
    const root = roots.create();
    roots.render(
      h(Sidebar, {
        tasks: [],
        tasksLoading: false,
        activeTaskId: null,
        attention: new Set<number>(),
        inputDraftTids: new Set<number>(),
        readInputDraft: () => "",
        onSelectTask: vi.fn(),
        getTaskHref: (id) => `/task/${id}`,
        taskTypes: [],
        showBackButton: true,
        onBack: vi.fn(),
        backHref: "/",
        globalAttention: "question",
      }),
      root,
    );

    const home = root.querySelector(".sidebar-back-btn.has-question")!;
    expect(home.getAttribute("title")).toBe(
      "Home — sessions need an answer (Ctrl+Shift+H)",
    );
    expect(
      home.querySelector(".task-type-icon.task-type-icon-question.asking"),
    ).not.toBeNull();
  });
});

describe("computeStatusClass", () => {
  const live = { isProcessing: false, alive: true, resumable: false };

  it("shows a live task between turns as idle", () => {
    expect(computeStatusClass({ ...live, status: "alive" })).toBe("alive");
  });

  it("shows a live task between turns that waits for background work or sub-tasks as waiting", () => {
    expect(computeStatusClass({ ...live, status: "waiting" })).toBe("waiting");
  });
  it("prioritizes a live held End over processing", () => {
    const held = {
      ...live,
      status: "active",
      endRequested: true,
      isProcessing: true,
    };
    expect(computeStatusClass(held)).toBe("ending");
    expect(computeStatusClass({ ...held, alive: false })).not.toBe("ending");
  });

  it("shows a live idle task with closed stdin as ending even when its status is waiting", () => {
    const ending = { ...live, status: "waiting", ending: true };
    expect(computeStatusClass(ending)).toBe("ending");
    expect(isTaskWaiting(ending)).toBe(false);
    expect(isTaskWaiting({ ...ending, isProcessing: true })).toBe(true);
  });
});

describe("Sidebar archive click guard", () => {
  it("allows Alt-click archive when task is not archiving", () => {
    expect(shouldHandleSidebarAltArchive(true, true, false)).toBe(true);
  });

  it("blocks Alt-click archive while task is archiving", () => {
    expect(shouldHandleSidebarAltArchive(true, true, true)).toBe(false);
  });

  it("blocks non-Alt clicks and missing handlers", () => {
    expect(shouldHandleSidebarAltArchive(false, true, false)).toBe(false);
    expect(shouldHandleSidebarAltArchive(true, false, false)).toBe(false);
  });
});

function task(tid: number, extra: Partial<SidebarTask> = {}): SidebarTask {
  return {
    tid,
    alive: false,
    canKill: false,
    resumable: false,
    isProcessing: false,
    childCount: 0,
    ...extra,
  };
}

function items(tasks: SidebarTask[], activeTaskId: string | null) {
  return flattenTree(buildTree(tasks), activeTaskId, [], false).filter(
    (item) => item.kind === "ordinary",
  );
}

function flatten(
  tasks: SidebarTask[],
  activeTaskId: string | null,
  tasksLoading: boolean,
) {
  return flattenTree(buildTree(tasks), activeTaskId, [], tasksLoading);
}

describe("Sidebar creation order", () => {
  const tasks = [
    task(1, { archived: true }),
    task(2, { status: "importable" }),
    task(3),
    task(4, { parentTid: 3, archived: true }),
    task(5, { parentTid: 3 }),
    task(6, { parentTid: 5 }),
    task(7, { parentTid: 5 }),
    task(8, { parentTid: 3 }),
    task(9),
    task(10, { status: "importable" }),
    task(11, { archived: true }),
  ];

  it.each([
    [
      "oldest_first",
      [
        "archive",
        "1",
        "11",
        "import",
        "2",
        "10",
        "3",
        "archive:3",
        "4",
        "5",
        "6",
        "7",
        "8",
        "9",
      ],
    ],
    [
      "newest_first",
      [
        "9",
        "3",
        "8",
        "5",
        "7",
        "6",
        "archive:3",
        "4",
        "import",
        "10",
        "2",
        "archive",
        "11",
        "1",
      ],
    ],
  ] as const)(
    "orders each sibling level and the groups with %s",
    (order, expected) => {
      expect(flatTaskOrder(tasks, { order })).toEqual(expected);
    },
  );
});

describe("Sidebar selected row scrolling", () => {
  const roots = ownedRoots();

  it("tracks the selected row from the bottom in oldest-first order", () => {
    const root = roots.create();
    const tasks = [task(2), task(3)];
    const props = {
      tasks,
      tasksLoading: false,
      activeTaskId: null,
      attention: new Set<number>(),
      inputDraftTids: new Set<number>(),
      readInputDraft: () => "",
      onSelectTask: vi.fn(),
      getTaskHref: (id: string) => `/task/${id}`,
      taskTypes: [],
      ui: { sidebar: { order: "oldest_first" } } as const,
    };
    roots.render(h(Sidebar, props), root);
    const row = root.querySelector<HTMLElement>('[data-tid="2"]')!;
    const scrollIntoView = vi.fn();
    row.scrollIntoView = scrollIntoView;

    const selected = { ...props, activeTaskId: "2" };
    roots.render(h(Sidebar, selected), root);
    expect(scrollIntoView).toHaveBeenCalledExactlyOnceWith({
      block: "nearest",
    });
    scrollIntoView.mockClear();

    const addedAbove = [task(1), ...tasks];
    roots.render(h(Sidebar, { ...selected, tasks: addedAbove }), root);
    expect(scrollIntoView).not.toHaveBeenCalled();

    const addedBelow = [...addedAbove, task(4)];
    roots.render(h(Sidebar, { ...selected, tasks: addedBelow }), root);
    expect(scrollIntoView).toHaveBeenCalledExactlyOnceWith({
      block: "nearest",
    });
  });
});

describe("Sidebar newest-first rendering", () => {
  const roots = ownedRoots();

  it("renders New Task first and follows it with tasks in reading order", () => {
    const root = roots.create();
    roots.render(
      h(Sidebar, {
        tasks: [task(1), task(2, { parentTid: 1 }), task(3)],
        tasksLoading: false,
        activeTaskId: null,
        attention: new Set<number>(),
        inputDraftTids: new Set<number>(),
        readInputDraft: () => "",
        onSelectTask: vi.fn(),
        onNewTask: vi.fn(),
        getTaskHref: (id) => `/task/${id}`,
        taskTypes: [],
        ui: { sidebar: { order: "newest_first" } },
      }),
      root,
    );

    expect(
      Array.from(
        root.querySelectorAll(".sidebar-list .sidebar-label"),
        (label) => label.textContent,
      ),
    ).toEqual(["New Task", "Task 3", "Task 1", "Task 2"]);
  });
});

describe("Sidebar activity order", () => {
  const tasks = [
    task(1, { lastActive: 1 }),
    task(2, { lastActive: 20 }),
    task(3, { parentTid: 1, lastActive: 2 }),
    task(4, { parentTid: 3, lastActive: 60 }),
    task(5, { lastActive: 10 }),
    task(6, { parentTid: 5, archived: true, lastActive: 70 }),
    task(7, { archived: true, lastActive: 100 }),
    task(8, { status: "importable", lastActive: 90 }),
  ];

  it.each([
    [
      "oldest_first",
      [
        "archive",
        "7",
        "import",
        "8",
        "2",
        "1",
        "3",
        "4",
        "5",
        "archive:5",
        "6",
      ],
    ],
    [
      "newest_first",
      [
        "5",
        "archive:5",
        "6",
        "1",
        "3",
        "4",
        "2",
        "import",
        "8",
        "archive",
        "7",
      ],
    ],
  ] as const)(
    "orders subtrees by live and archived descendant activity with %s",
    (order, expected) => {
      expect(flatTaskOrder(tasks, { sort: "activity", order })).toEqual(
        expected,
      );
    },
  );

  it.each([
    ["oldest_first", ["import", "3", "2", "4", "1"]],
    ["newest_first", ["import", "1", "2", "4", "3"]],
  ] as const)(
    "preserves pre-epoch subtree activity with %s",
    (order, expected) => {
      const tasks = [
        task(1, { status: "importable" }),
        task(2, { status: "importable", lastActive: -3000 }),
        task(3, { status: "importable", lastActive: -2000 }),
        task(4, { parentTid: 2, lastActive: -1000 }),
      ];

      expect(flatTaskOrder(tasks, { sort: "activity", order })).toEqual(
        expected,
      );
    },
  );

  it("treats missing activity as zero and breaks activity ties by TID", () => {
    const tasks = [
      task(5, { lastActive: 20 }),
      task(4),
      task(3, { lastActive: 20 }),
      task(2, { lastActive: 0 }),
    ];
    expect(flatTaskOrder(tasks, { sort: "activity" })).toEqual([
      "2",
      "4",
      "3",
      "5",
    ]);
  });
});

describe("Sidebar stale subtask collapsing", () => {
  const tasks = [
    task(1),
    task(2, { parentTid: 1, status: "completed", lastActive: 50 }),
    task(3, { parentTid: 1, status: "completed", lastActive: 1 }),
    task(4, { parentTid: 3, status: "completed", lastActive: 10 }),
    task(5, { parentTid: 1, alive: true, lastActive: 20 }),
    task(6, { parentTid: 5, alive: true, lastActive: 30 }),
    task(7, { parentTid: 1, status: "completed", lastActive: 2 }),
  ];
  const summary = "subtasks:1";

  describe.each([
    {
      sort: "creation",
      order: "oldest_first",
      visible: [
        ["1", 0, 0],
        [summary, 1, 1],
        ["5", 1, 1],
        ["6", 2, 1],
        ["7", 1, 0],
      ],
      hidden: [2, 3, 4],
      expanded: ["1", "2", "3", "4", "5", "6", "7"],
    },
    {
      sort: "creation",
      order: "newest_first",
      visible: [
        ["1", 0, 0],
        ["7", 1, 1],
        ["5", 1, 1],
        ["6", 2, 1],
        [summary, 1, 0],
      ],
      hidden: [3, 4, 2],
      expanded: ["1", "7", "5", "6", "3", "4", "2"],
    },
    {
      sort: "activity",
      order: "oldest_first",
      visible: [
        ["1", 0, 0],
        [summary, 1, 1],
        ["5", 1, 1],
        ["6", 2, 1],
        ["2", 1, 0],
      ],
      hidden: [7, 3, 4],
      expanded: ["1", "7", "3", "4", "5", "6", "2"],
    },
    {
      sort: "activity",
      order: "newest_first",
      visible: [
        ["1", 0, 0],
        ["2", 1, 1],
        ["5", 1, 1],
        ["6", 2, 1],
        [summary, 1, 0],
      ],
      hidden: [3, 4, 7],
      expanded: ["1", "2", "5", "6", "3", "4", "7"],
    },
  ] as const)(
    "$sort / $order",
    ({ sort, order, visible, hidden, expanded }) => {
      function rows(activeTaskId: string | null) {
        return flattenTree(
          buildTree(tasks, { sort, order }),
          activeTaskId,
          [],
          false,
          order === "newest_first",
        ).filter((item) => item.kind === "ordinary");
      }

      it("folds the stale stopped run and terminates the tree guide at the last row", () => {
        const items = rows(null);
        expect(
          items.map(({ id, depth, guides }) => [id, depth, guides]),
        ).toEqual(visible);
        expect(items.find(({ id }) => id === summary)).toMatchObject({
          title: "(2 subtasks)",
          selectId: "1",
          attentionTids: hidden,
        });
      });

      it.each(["1", "4"])(
        "keeps the stale run expanded when task %s is selected",
        (activeTaskId) => {
          expect(rows(activeTaskId).map(({ id }) => id)).toEqual(expanded);
        },
      );
    },
  );
});

describe("Sidebar subtask collapsing", () => {
  const done = { status: "completed" };
  const parentWithTwoDone = [
    task(1),
    task(2, { parentTid: 1, ...done }),
    task(3, { parentTid: 1, ...done }),
  ];

  it("collapses stopped subtasks into a summary row when parent is not selected", () => {
    const flat = items(parentWithTwoDone, null);
    expect(flat.map((i) => i.id)).toEqual(["1", "subtasks:1"]);
    const summary = flat[1]!;
    expect(summary.title).toBe("(2 subtasks)");
    expect(summary.selectId).toBe("1");
    expect(summary.attentionTids).toEqual([2, 3]);
    expect(summary.iconName).toBe("subtasks");
    expect(summary.statusClass).toBe("completed");
  });

  it("counts failed subtasks as stopped, graying the mixed-status icon", () => {
    const tasks = [
      task(1),
      task(2, { parentTid: 1, status: "failed" }),
      task(3, { parentTid: 1, ...done }),
    ];
    const flat = items(tasks, null);
    expect(flat.map((i) => i.id)).toEqual(["1", "subtasks:1"]);
    expect(flat[1]!.statusClass).toBe("");
  });

  it("counts never-started (pending) subtasks as collapsible", () => {
    const tasks = [
      task(1),
      task(2, { parentTid: 1, status: "pending" }),
      task(3, { parentTid: 1, ...done }),
    ];
    expect(items(tasks, null).map((i) => i.id)).toEqual(["1", "subtasks:1"]);
  });

  it("colors the summary icon by the shared status of hidden subtasks", () => {
    const tasks = [
      task(1),
      task(2, { parentTid: 1, status: "failed" }),
      task(3, { parentTid: 1, status: "failed" }),
    ];
    expect(items(tasks, null)[1]!.statusClass).toBe("failed");
  });

  it("expands subtasks when the parent is selected", () => {
    expect(items(parentWithTwoDone, "1").map((i) => i.id)).toEqual([
      "1",
      "2",
      "3",
    ]);
  });

  it("expands when the selection is inside the collapsed run", () => {
    expect(items(parentWithTwoDone, "3").map((i) => i.id)).toEqual([
      "1",
      "2",
      "3",
    ]);
  });

  it("does not collapse an only stopped subtask", () => {
    const tasks = [task(1), task(2, { parentTid: 1, ...done })];
    expect(items(tasks, null).map((i) => i.id)).toEqual(["1", "2"]);
  });

  it("collapses only the leading stopped run, keeping running children visible", () => {
    const tasks = [
      ...parentWithTwoDone,
      task(4, { parentTid: 1, alive: true }),
      task(5, { parentTid: 1, ...done }),
    ];
    expect(items(tasks, null).map((i) => i.id)).toEqual([
      "1",
      "subtasks:1",
      "4",
      "5",
    ]);
  });

  it("keeps the stopped run collapsed while a running sibling is selected", () => {
    const tasks = [
      ...parentWithTwoDone,
      task(4, { parentTid: 1, alive: true }),
    ];
    expect(items(tasks, "4").map((i) => i.id)).toEqual([
      "1",
      "subtasks:1",
      "4",
    ]);
  });

  it("does not collapse a run interrupted by a running first child", () => {
    const tasks = [
      task(1),
      task(2, { parentTid: 1, alive: true }),
      task(3, { parentTid: 1, ...done }),
      task(4, { parentTid: 1, ...done }),
    ];
    expect(items(tasks, null).map((i) => i.id)).toEqual(["1", "2", "3", "4"]);
  });

  it("treats a subtree with a running descendant as not stopped", () => {
    const tasks = [
      task(1),
      task(2, { parentTid: 1, ...done }),
      task(3, { parentTid: 1, ...done }),
      task(4, { parentTid: 3, alive: true }),
    ];
    expect(items(tasks, null).map((i) => i.id)).toEqual(["1", "2", "3", "4"]);
  });

  it("collapses stopped runs recursively, including under a selected parent's children", () => {
    const tasks = [
      task(1),
      task(2, { parentTid: 1, ...done }),
      task(3, { parentTid: 1, alive: true }),
      task(4, { parentTid: 3, ...done }),
      task(5, { parentTid: 3, ...done }),
    ];
    expect(items(tasks, "1").map((i) => i.id)).toEqual([
      "1",
      "2",
      "3",
      "subtasks:3",
    ]);
  });

  it("treats archived children as stopped and excludes them from the count", () => {
    const tasks = [
      task(1),
      task(2, { parentTid: 1, ...done }),
      task(3, { parentTid: 1, ...done }),
      task(4, { parentTid: 1, resumable: true, archived: true }),
    ];
    const flat = items(tasks, null);
    expect(flat.map((i) => i.id)).toEqual(["1", "subtasks:1"]);
    const summary = flat[1]!;
    expect(summary.title).toBe("(2 subtasks)");
    expect(summary.attentionTids).toEqual([4, 2, 3]);
    // The archived resumable task does not dilute the status vote.
    expect(summary.statusClass).toBe("completed");
  });
});

describe("Sidebar child loading", () => {
  it("does not add a marker when a task has no children", () => {
    const flat = flatten([task(1)], null, true);

    expect(flat.some((item) => item.kind === "loading")).toBe(false);
  });

  it("adds a marker for an expected child that has not arrived", () => {
    const flat = flatten([task(1, { childCount: 1 })], null, true);
    const loading = flat.find((item) => item.kind === "loading");

    expect(loading).toMatchObject({
      kind: "loading",
      key: "loading:1",
      depth: 1,
      guides: 0,
    });
    expect(loading).toBeDefined();
    expect("id" in loading!).toBe(false);
    expect("tid" in loading!).toBe(false);
  });

  it("keeps incomplete descendants out of collapsed summaries while loading", () => {
    const tasks = [
      task(1),
      task(2, { parentTid: 1, status: "completed" }),
      task(3, { parentTid: 1, status: "completed", childCount: 1 }),
    ];
    const partial = flatten(tasks, null, true);

    expect(
      partial.map((item) => (item.kind === "ordinary" ? item.id : item.key)),
    ).toEqual(["1", "2", "3", "loading:3"]);
    expect(partial[2]).toMatchObject({
      kind: "ordinary",
      id: "3",
      depth: 1,
      guides: 0,
    });
    expect(partial[3]).toMatchObject({
      kind: "loading",
      key: "loading:3",
      depth: 2,
      guides: 0,
    });

    expect(
      flatten(tasks, null, false).map((item) =>
        item.kind === "ordinary" ? item.id : item.key,
      ),
    ).toEqual(["1", "subtasks:1"]);
  });

  it("places the marker after known children and keeps it out of task order", () => {
    const tasks = [
      task(1, { childCount: 2 }),
      task(2, { parentTid: 1, alive: true }),
    ];
    const flat = flatten(tasks, null, true);

    expect(
      flat.map((item) => (item.kind === "ordinary" ? item.id : item.key)),
    ).toEqual(["1", "2", "loading:1"]);
    expect(flat[1]).toMatchObject({
      kind: "ordinary",
      id: "2",
      depth: 1,
      guides: 1,
    });
    expect(flat[2]).toMatchObject({
      kind: "loading",
      depth: 1,
      guides: 0,
    });
    expect(flatTaskOrder(tasks)).toEqual(["1", "2"]);
  });

  it("removes the marker once all expected children arrive during loading", () => {
    const tasks = [
      task(1, { childCount: 2 }),
      task(2, { parentTid: 1, alive: true }),
      task(3, { parentTid: 1, alive: true }),
    ];

    expect(
      flatten(tasks, null, true).some((item) => item.kind === "loading"),
    ).toBe(false);
  });

  it("moves later archived children into Archive and removes the marker", () => {
    const partial = [
      task(1, { childCount: 3 }),
      task(2, { parentTid: 1, alive: true }),
      task(3, { parentTid: 1, archived: true }),
    ];
    expect(
      flatten(partial, "3", true).filter((item) => item.kind === "loading"),
    ).toHaveLength(1);

    const complete = [...partial, task(4, { parentTid: 1, archived: true })];
    const flat = flatten(complete, "4", true);

    expect(
      flat.map((item) => (item.kind === "ordinary" ? item.id : item.key)),
    ).toEqual(["1", "archive:1", "3", "4", "2"]);
    expect(
      flat.find((item) => item.kind === "ordinary" && item.id === "archive:1"),
    ).toMatchObject({ title: "Archive (2)" });
    expect(flat.some((item) => item.kind === "loading")).toBe(false);
  });

  it("uses raw archive state when an archived parent has an unarchived child", () => {
    const flat = flatten(
      [
        task(1, { archived: true, childCount: 2 }),
        task(2, { parentTid: 1, alive: true }),
      ],
      "1",
      true,
    );

    expect(
      flat.map((item) => (item.kind === "ordinary" ? item.id : item.key)),
    ).toEqual(["archive", "1", "2", "loading:1"]);
    expect(flat[2]).toMatchObject({
      kind: "ordinary",
      id: "2",
      isArchive: false,
    });
  });

  it("keeps Archive and collapsed summaries before the final child marker", () => {
    const flat = flatten(
      [
        task(1, { childCount: 3 }),
        task(2, { parentTid: 1, archived: true, status: "completed" }),
        task(3, { parentTid: 1, alive: true, childCount: 2 }),
        task(4, { parentTid: 3, status: "completed" }),
        task(5, { parentTid: 3, status: "completed" }),
      ],
      null,
      true,
    );

    expect(
      flat.map((item) => (item.kind === "ordinary" ? item.id : item.key)),
    ).toEqual(["1", "archive:1", "3", "subtasks:3", "loading:1"]);
    expect(flat[1]).toMatchObject({
      kind: "ordinary",
      title: "Archive (1)",
      depth: 1,
      guides: 1,
    });
    expect(flat[3]).toMatchObject({
      kind: "ordinary",
      title: "(2 subtasks)",
      depth: 2,
      guides: 1,
    });
    expect(flat[4]).toMatchObject({
      kind: "loading",
      depth: 1,
      guides: 0,
    });
  });

  it("hides incomplete child markers after loading completes", () => {
    const tasks = [
      task(1, { childCount: 2 }),
      task(2, { parentTid: 1, alive: true }),
    ];

    expect(
      flatten(tasks, null, false).some((item) => item.kind === "loading"),
    ).toBe(false);
  });

  it("trusts the projected child count when an off-scope row is absent", () => {
    const projectedTasks = [
      task(1, { childCount: 1 }),
      task(2, { parentTid: 1, alive: true }),
    ];

    expect(
      flatten(projectedTasks, null, true).some(
        (item) => item.kind === "loading",
      ),
    ).toBe(false);
  });

  it("naturally hides a pending child with its collapsed Archive parent", () => {
    const flat = flatten(
      [task(1, { archived: true, childCount: 1 })],
      null,
      true,
    );

    expect(
      flat.map((item) => (item.kind === "ordinary" ? item.id : item.key)),
    ).toEqual(["archive"]);
  });
});

describe("Sidebar loading marker markup", () => {
  const roots = ownedRoots();
  let container: HTMLDivElement;

  const mount = (
    tasks: SidebarTask[],
    tasksLoading: boolean,
    onSelect = vi.fn(),
  ) => {
    roots.render(
      h(Sidebar, {
        tasks,
        tasksLoading,
        activeTaskId: null,
        attention: new Set<number>(),
        inputDraftTids: new Set<number>(),
        readInputDraft: () => "",
        onSelectTask: onSelect,
        getTaskHref: (id: string) => `/task/${id}`,
        taskTypes: [],
      }),
      container,
    );
    return onSelect;
  };

  beforeEach(() => {
    container = roots.create();
  });

  it("renders the ending dot while a task is processing with End held", () => {
    mount(
      [
        task(1, {
          alive: true,
          status: "active",
          isProcessing: true,
          endRequested: true,
        }),
      ],
      false,
    );
    expect(
      container.querySelector(
        ".sidebar-item[data-tid='1'] .task-type-icon.ending",
      ),
    ).not.toBeNull();
  });

  it("renders an expected child marker as a noninteractive tree row", () => {
    const onSelect = mount([task(1, { childCount: 1 })], true);
    const marker = container.querySelector<HTMLDivElement>(
      ".sidebar-loading-item",
    );

    expect(marker).not.toBeNull();
    expect(marker?.tagName).toBe("DIV");
    expect(marker?.textContent).toBe("(loading…)");
    expect(marker?.querySelector(".tree-connectors")).not.toBeNull();
    expect(marker?.querySelectorAll(".tree-connectors svg")).toHaveLength(1);
    expect(marker?.querySelector(".task-type-icon")).toBeNull();
    expect(marker?.classList.contains("sidebar-item")).toBe(false);
    expect(marker?.getAttribute("href")).toBeNull();
    expect(marker?.querySelector("[href]")).toBeNull();
    expect(marker?.getAttribute("data-tid")).toBeNull();
    expect(marker?.querySelector("[data-tid]")).toBeNull();
    expect(marker?.tabIndex).toBe(-1);

    marker?.dispatchEvent(
      new MouseEvent("click", { bubbles: true, cancelable: true }),
    );
    expect(onSelect).not.toHaveBeenCalled();
  });

  it("gives the loading marker the ordinary row leading layout", () => {
    const sidebarItemRule = sidebarStyles.match(
      /\.sidebar-item\s*\{([^}]*)\}/,
    )?.[1];
    const loadingItemRule = sidebarStyles.match(
      /\.sidebar-loading-item\s*\{([^}]*)\}/,
    )?.[1];

    expect(sidebarItemRule).toContain("padding: 0 16px;");
    expect(loadingItemRule).toContain("padding: 0 16px;");
    expect(sidebarItemRule).toContain("border-left: 3px solid transparent;");
    expect(loadingItemRule).toContain("border-left: 3px solid transparent;");
  });

  it("does not show a global loading row when there is no incomplete parent", () => {
    mount([], true);

    expect(container.querySelector(".sidebar-loading-item")).toBeNull();
    expect(container.querySelector(".sidebar-loading")).toBeNull();
    expect(container.querySelector('[role="status"]')).toBeNull();
    expect(container.textContent).not.toContain("(loading…)");
  });
});

describe("Sidebar account strip", () => {
  const roots = ownedRoots();
  const props = {
    tasks: [],
    tasksLoading: false,
    activeTaskId: null,
    attention: new Set<number>(),
    inputDraftTids: new Set<number>(),
    readInputDraft: () => "",
    onSelectTask: vi.fn(),
    getTaskHref: (id: string) => `/task/${id}`,
    taskTypes: [],
  };

  it("omits the account strip without account data and has no sidebar theme toggle", () => {
    const root = roots.create();
    roots.render(h(Sidebar, props), root);
    expect(root.querySelector(".sidebar")).not.toBeNull();
    expect(root.querySelector(".sidebar-account")).toBeNull();
    expect(root.querySelector(".sidebar .theme-toggle")).toBeNull();
  });

  it("places Claude usage and the login warning in the sidebar account strip", () => {
    const root = roots.create();
    roots.render(
      h(Sidebar, {
        ...props,
        claudeUsage: {
          type: "agent_usage",
          profile: "claude",
          updated_at: 1_700_000_000,
          credential_expires_at: "2020-01-01T00:00:00Z",
          limits: { five_hour: { utilization: 42 } },
        },
      }),
      root,
    );
    const account = root.querySelector(".sidebar .sidebar-account")!;
    expect(account.querySelector(".account-usage-value")?.textContent).toBe(
      "42%",
    );
    expect(account.querySelector(".account-login-expiry")?.textContent).toBe(
      "Login expired",
    );
  });
});

describe("Sidebar draft indicators and tooltips", () => {
  const roots = ownedRoots();

  function mount(tasks: SidebarTask[], inputDraftTids: ReadonlySet<number>) {
    const root = roots.create();
    roots.render(
      h(Sidebar, {
        tasks,
        tasksLoading: false,
        activeTaskId: null,
        attention: new Set([3]),
        inputDraftTids,
        readInputDraft: () => "",
        onSelectTask: vi.fn(),
        getTaskHref: (id) => `/task/${id}`,
        taskTypes: [
          { name: "plan", icon: "plan-mode", allowed_agents: ["agent"] },
        ],
      }),
      root,
    );
    return root;
  }

  it("marks the drafted row after its label", () => {
    const root = mount([task(1), task(2)], new Set([2]));
    const row = root.querySelector('.sidebar-item[data-tid="2"]')!;

    expect(
      row.querySelector(".sidebar-label + .task-type-icon-draft-pencil"),
    ).not.toBeNull();
    expect(root.querySelectorAll(".task-type-icon-draft-pencil")).toHaveLength(
      1,
    );
    // The pencil is not a task-type icon: row selectors for the status icon
    // must keep matching exactly one element.
    expect(row.querySelectorAll(".task-type-icon")).toHaveLength(1);
  });

  it("marks only the collapsed group with a drafted child", () => {
    const root = mount(
      [
        task(1),
        task(2, { parentTid: 1, status: "completed" }),
        task(3),
        task(4, { parentTid: 3, status: "completed" }),
        task(5, { parentTid: 1, status: "completed" }),
        task(6, { parentTid: 3, status: "completed" }),
      ],
      new Set([2]),
    );

    const drafted = root.querySelector('[data-tid="subtasks:1"]')!;
    const plain = root.querySelector('[data-tid="subtasks:3"]')!;
    expect(
      drafted.querySelector(".task-type-icon-draft-pencil"),
    ).not.toBeNull();
    expect(plain.querySelector(".task-type-icon-draft-pencil")).toBeNull();
  });

  it("names the task type on ordinary and status icons", () => {
    const root = mount(
      [
        task(1, { taskType: "plan" }),
        task(2, { taskType: "plan", hasPendingQuestion: true }),
        task(3, { taskType: "plan" }),
      ],
      new Set(),
    );

    expect(
      root
        .querySelector('[data-tid="1"] .task-type-icon-plan-mode')
        ?.getAttribute("title"),
    ).toBe("plan");
    expect(
      root
        .querySelector('[data-tid="2"] .task-type-icon-question')
        ?.getAttribute("title"),
    ).toBe("plan — asking a question");
    expect(
      root
        .querySelector('[data-tid="3"] .task-type-icon-check')
        ?.getAttribute("title"),
    ).toBe("plan — needs attention");
  });
});
