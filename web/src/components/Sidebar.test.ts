import { testTaskActionRefusals } from "../testFixtures/taskActionRefusals";
/** @vitest-environment jsdom */

import { makeTaskState, type TaskState } from "../types";
import { taskIndexKeys } from "../taskProjections";
import { TaskStore } from "../taskStore";
import { stubIntersectionObserver } from "../test-support/controlledIntersectionObserver";
import { captureSidebarScroll, revealSidebarSelection } from "../sidebarScroll";
import { withTaskLinks } from "../test-support/taskLinks";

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
  AgentUsageContext,
  buildTree as buildStructure,
  computeGlobalAttention,
  flatTaskOrder as flatStructureOrder,
  flattenTree,
  Sidebar,
  shouldHandleSidebarAltArchive,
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
      sidebar({
        tasks: [task(1, { projectPath: "/other", hasPendingQuestion: true })],
        activeWorkspace: "source",
        activeProjectPath: "/current",
        tasksLoading: false,
        activeTaskId: null,

        onSelectTask: vi.fn(),
        getTaskHref: (id) => `/task/${id}`,

        showBackButton: true,
        onBack: vi.fn(),
        backHref: "/",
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

  it.each(["active", "waiting"])(
    "prioritizes pause over a processing task's %s status",
    (status) => {
      const paused = { ...live, isProcessing: true, status, paused: true };
      expect(computeStatusClass(paused)).toBe("paused");
    },
  );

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
  const roots = ownedRoots();

  it("leaves Alt-click unconsumed when the row loses manage", () => {
    const root = roots.create();
    const onArchive = vi.fn();
    const click = () => {
      const event = new MouseEvent("click", {
        altKey: true,
        bubbles: true,
        cancelable: true,
      });
      root.querySelector('[data-tid="7"]')!.dispatchEvent(event);
      return event.defaultPrevented;
    };
    const renderRow = (canManage: boolean) => {
      const state = {
        ...makeTaskState(7),
        actionRefusals: {
          ...testTaskActionRefusals,
          manage: canManage ? null : "Task management is unavailable",
          archive: canManage ? null : "Archiving is unavailable",
        },
      };
      roots.render(
        withTaskLinks(
          h(Sidebar, {
            automaticSelection: false,
            drawerOpen: false,
            readInputDraft: () => "",
            tasksLoading: false,
            activeTaskId: null,
            onSelectTask: vi.fn(),
            getTaskHref: () => "#task-7",
            onArchive,
          }),
          { tasks: new Map([[state.uuid, state]]) },
        ),
        root,
      );
    };
    renderRow(true);
    expect(click()).toBe(true);
    expect(onArchive).toHaveBeenCalledExactlyOnceWith(7);
    renderRow(false);
    expect(click()).toBe(false);
    expect(onArchive).toHaveBeenCalledTimes(1);
  });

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

function task(tid: number, extra: Partial<TaskState> = {}): TaskState {
  return {
    ...makeTaskState(tid),
    status: "active",
    ...extra,
  };
}

function buildTree(
  tasks: TaskState[],
  config?: Parameters<typeof buildStructure>[1],
) {
  return buildStructure(
    tasks.map((task) => taskIndexKeys.sidebar(task)!),
    config,
  );
}

function flatTaskOrder(
  tasks: TaskState[],
  config?: Parameters<typeof flatStructureOrder>[1],
) {
  return flatStructureOrder(
    tasks.map((task) => taskIndexKeys.sidebar(task)!),
    config,
  );
}

function sidebar({
  tasks = [],
  agentUsage = {},
  readInputDraft = () => "",
  automaticSelection = false,
  drawerOpen = false,
  ...props
}: Omit<
  Parameters<typeof Sidebar>[0],
  "readInputDraft" | "automaticSelection" | "drawerOpen"
> & {
  automaticSelection?: boolean;
  drawerOpen?: boolean;
  readInputDraft?: (tid: number) => string;
  tasks?: TaskState[];
  agentUsage?: import("preact").ContextType<typeof AgentUsageContext>;
}) {
  return withTaskLinks(
    h(
      AgentUsageContext.Provider,
      { value: agentUsage },
      h(Sidebar, { ...props, readInputDraft, automaticSelection, drawerOpen }),
    ),
    {
      tasks: new Map(tasks.map((task) => [task.uuid, task])),
    },
  );
}

function items(tasks: TaskState[], activeTaskId: string | null) {
  return flattenTree(buildTree(tasks), activeTaskId, false).filter(
    (item) => item.kind === "ordinary",
  );
}

function flatten(
  tasks: TaskState[],
  activeTaskId: string | null,
  tasksLoading: boolean,
) {
  return flattenTree(buildTree(tasks), activeTaskId, tasksLoading);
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

describe("Sidebar scroll decisions", () => {
  function listWithRows(oldTop: number, targetTop: number) {
    const list = document.createElement("div");
    list.getBoundingClientRect = () => new DOMRect(0, 0, 100, 90);
    for (const [id, top] of [
      ["old", oldTop],
      ["target", targetTop],
    ] as const) {
      const row = document.createElement("a");
      row.dataset.tid = id;
      row.getBoundingClientRect = () => new DOMRect(0, top, 100, 30);
      list.append(row);
    }
    const [old, target] = list.children;
    old!.classList.add("active");
    return { list, old: old!, target: target! };
  }

  it.each([
    {
      name: "visible manual target",
      oldTop: 10,
      targetTop: 50,
      anchor: "target",
      extent: Infinity,
    },
    {
      name: "off-screen manual target",
      oldTop: 10,
      targetTop: 120,
      anchor: "old",
      extent: Infinity,
    },
    {
      name: "manual navigation with neither row in view",
      oldTop: 90,
      targetTop: 120,
      anchor: null,
      extent: Infinity,
    },
    {
      name: "visible incoming row which will not be rendered",
      oldTop: 10,
      targetTop: 50,
      dropsTarget: true,
      anchor: "old",
      extent: Infinity,
    },
    {
      name: "automatic change from a visible selection",
      oldTop: 10,
      targetTop: 70,
      automatic: true,
      anchor: "old",
      extent: Infinity,
    },
    {
      name: "automatic change when the old row folds away",
      oldTop: 10,
      targetTop: 50,
      automatic: true,
      folds: true,
      anchor: "target",
      extent: Infinity,
    },
    {
      name: "automatic change from a selection touching the port within tolerance",
      oldTop: 89.75,
      targetTop: -10,
      automatic: true,
      anchor: "target",
      extent: 20,
    },
    {
      name: "incoming row touching the port within tolerance",
      oldTop: 90,
      targetTop: -29.75,
      automatic: true,
      anchor: null,
      extent: 0.25,
    },
    {
      name: "automatic navigation with both rows fully outside",
      oldTop: 100,
      targetTop: 120,
      automatic: true,
      anchor: null,
      extent: 0,
    },
    {
      name: "unchanged clipped selection",
      oldTop: 75,
      targetTop: 120,
      unchanged: true,
      anchor: "old",
      extent: 15,
    },
  ])(
    "$name",
    ({
      oldTop,
      targetTop,
      automatic,
      folds,
      dropsTarget,
      unchanged,
      anchor,
      extent,
    }) => {
      const { list, old } = listWithRows(oldTop, targetTop);
      old.setAttribute("data-scroll-anchor", "");
      const rendered = new Set(
        folds ? ["target"] : dropsTarget ? ["old"] : ["old", "target"],
      );
      const markerChanges = new MutationObserver(() => {});
      markerChanges.observe(old, { attributeFilter: ["data-scroll-anchor"] });
      expect(
        captureSidebarScroll(
          list,
          unchanged ? "old" : "target",
          !!automatic,
          rendered,
        ),
      ).toBe(extent);
      expect(
        list.querySelector("[data-scroll-anchor]")?.getAttribute("data-tid") ??
          null,
      ).toBe(anchor);
      if (anchor === "old") expect(markerChanges.takeRecords()).toEqual([]);
      markerChanges.disconnect();
    },
  );

  it("requests a full reveal on mount and when a selection first appears", () => {
    expect(
      captureSidebarScroll(null, "target", false, new Set(["target"])),
    ).toBe(Infinity);
    const { list, old } = listWithRows(0, 100);
    old.remove();
    expect(
      captureSidebarScroll(list, "target", true, new Set(["target"])),
    ).toBe(Infinity);
    const target = list.querySelector('[data-tid="target"]')!;
    target.classList.add("active");
    expect(
      captureSidebarScroll(list, "not-mounted", true, new Set(["not-mounted"])),
    ).toBe(0);
    target.classList.remove("active");
    revealSidebarSelection(list, Infinity);
    expect(list.scrollTop).toBe(0);
  });

  it.each([
    { name: "clipped above", top: -20, minExtent: Infinity, writes: [80] },
    {
      name: "restore only the missing extent below",
      top: 85,
      minExtent: 15,
      writes: [110],
    },
    {
      name: "already showing the requested extent",
      top: 75,
      minExtent: 15,
      writes: [],
    },
    {
      name: "less than one device pixel missing",
      top: -0.75,
      minExtent: Infinity,
      writes: [],
    },
    {
      name: "row taller than the port",
      top: -4,
      minExtent: Infinity,
      portHeight: 20,
      writes: [],
    },
    { name: "no requested reveal", top: 100, minExtent: 0, writes: [] },
  ])("$name", ({ top, minExtent, portHeight = 90, writes }) => {
    const { list } = listWithRows(top, 0);
    const measurePort = vi.fn(() => new DOMRect(0, 0, 100, portHeight));
    list.getBoundingClientRect = measurePort;
    list.scrollTop = 100;
    const setScrollTop = vi.spyOn(list, "scrollTop", "set");
    try {
      revealSidebarSelection(list, minExtent);
      expect(setScrollTop.mock.calls.flat()).toEqual(writes);
      if (minExtent === 0) expect(measurePort).not.toHaveBeenCalled();
    } finally {
      setScrollTop.mockRestore();
    }
  });
});

describe("Sidebar scroll wiring", () => {
  const roots = ownedRoots();
  const props = {
    tasks: [task(1)],
    tasksLoading: false,
    activeTaskId: "1",
    onSelectTask: vi.fn(),
    onNewTask: vi.fn(),
    getTaskHref: (id: string) => `/task/${id}`,
  };

  it("uses New Task as a null anchor only while the next commit renders it", () => {
    const root = roots.create();
    const { tasks, ...sidebarProps } = props;
    const store = new TaskStore();
    const render = (updates: Partial<Parameters<typeof Sidebar>[0]> = {}) => {
      roots.render(
        withTaskLinks(
          h(Sidebar, {
            ...sidebarProps,
            readInputDraft: () => "",
            automaticSelection: false,
            drawerOpen: false,
            ...updates,
          }),
          { store, tasks: new Map(tasks.map((task) => [task.uuid, task])) },
        ),
        root,
      );
    };
    render();
    const list = root.querySelector(".sidebar-list")!;
    const newTask = list.querySelector(".sidebar-new-task")!;
    const selected = list.querySelector('[data-tid="1"]')!;
    list.getBoundingClientRect = () => new DOMRect(0, 0, 100, 90);
    newTask.getBoundingClientRect = () => new DOMRect(0, 0, 100, 30);
    selected.getBoundingClientRect = () => new DOMRect(0, 30, 100, 30);

    render({ projectName: "Updated" });
    expect(list.querySelector("[data-scroll-anchor]")).toBe(selected);

    render({ activeTaskId: null });
    expect(list.querySelector("[data-scroll-anchor]")).toBe(newTask);

    render({ activeTaskId: null, onNewTask: undefined });
    expect(list.querySelector("[data-scroll-anchor]")).toBeNull();
    expect(newTask.hasAttribute("data-scroll-anchor")).toBe(false);
  });

  it("reveals on opening the drawer and on CSS reappearance without scrolling on ordinary updates", () => {
    let deliverResize!: () => void;
    const disconnect = vi.fn();
    const OriginalResizeObserver = globalThis.ResizeObserver;
    globalThis.ResizeObserver = class {
      constructor(private readonly callback: ResizeObserverCallback) {}
      observe(target: Element) {
        deliverResize = () => {
          const contentRect = target.getBoundingClientRect();
          this.callback([{ target, contentRect } as ResizeObserverEntry], this);
        };
      }
      unobserve() {}
      disconnect = disconnect;
    };
    try {
      const root = roots.create();
      let portHeight = 90;
      const initialLayout = vi
        .spyOn(Element.prototype, "getBoundingClientRect")
        .mockImplementation(function (this: Element) {
          return this.classList.contains("sidebar-list")
            ? new DOMRect(0, 0, 100, portHeight)
            : new DOMRect();
        });
      try {
        roots.render(sidebar(props), root);
      } finally {
        initialLayout.mockRestore();
      }
      const list = root.querySelector<HTMLElement>(".sidebar-list")!;
      const selected = list.querySelector(".active")!;
      list.getBoundingClientRect = () => new DOMRect(0, 0, 100, portHeight);
      selected.getBoundingClientRect = () =>
        new DOMRect(0, 120 - list.scrollTop, 100, 30);
      deliverResize();
      expect(list.scrollTop).toBe(0);

      roots.render(sidebar({ ...props, projectName: "Closed" }), root);
      expect(list.scrollTop).toBe(0);
      roots.render(sidebar({ ...props, drawerOpen: true }), root);
      expect(list.scrollTop).toBe(60);

      list.scrollTop = 0;
      roots.render(
        sidebar({ ...props, drawerOpen: true, projectName: "Updated" }),
        root,
      );
      expect(list.scrollTop).toBe(0);
      portHeight = 100;
      deliverResize();
      expect(list.scrollTop).toBe(0);

      portHeight = 0;
      deliverResize();
      expect(list.scrollTop).toBe(0);
      portHeight = 100;
      deliverResize();
      expect(list.scrollTop).toBe(50);

      list.scrollTop = 0;
      roots.render(sidebar(props), root);
      expect(list.scrollTop).toBe(0);
      roots.render(sidebar({ ...props, drawerOpen: true }), root);
      expect(list.scrollTop).toBe(50);

      roots.render(null, root);
      expect(disconnect).toHaveBeenCalledOnce();
    } finally {
      globalThis.ResizeObserver = OriginalResizeObserver;
    }
  });
});

describe("Sidebar newest-first rendering", () => {
  const roots = ownedRoots();

  it("renders New Task first and follows it with tasks in reading order", () => {
    const root = roots.create();
    roots.render(
      sidebar({
        tasks: [task(1), task(2, { parentTid: 1 }), task(3)],
        tasksLoading: false,
        activeTaskId: null,

        onSelectTask: vi.fn(),
        onNewTask: vi.fn(),
        getTaskHref: (id) => `/task/${id}`,

        ui: { sidebar: { order: "newest_first", sort: "creation" } },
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
      const tree = buildTree(tasks, { sort, order });

      function rows(activeTaskId: string | null) {
        return flattenTree(
          tree,
          activeTaskId,
          false,
          order === "newest_first",
        ).filter((item) => item.kind === "ordinary");
      }

      it("folds the stale stopped run and terminates the tree guide at the last row", () => {
        const items = rows(null);
        const oldestId = String(
          order === "newest_first" ? hidden.at(-1) : hidden[0],
        );
        const folded = items.find(({ id }) => id === summary);
        expect(
          items.map(({ id, depth, guides }) => [id, depth, guides]),
        ).toEqual(visible);
        expect(folded).toMatchObject({
          summary: { title: "(2 subtasks)" },
          selectId: oldestId,
          attentionTids: hidden,
        });
        const oldest = rows(oldestId).find(({ id }) => id === oldestId)!;
        expect(folded!.routeTask).toBe(oldest.routeTask);
      });

      it("folds the stale run when its parent is selected", () => {
        expect(rows("1").map(({ id }) => id)).toEqual(
          visible.map(([id]) => id),
        );
      });

      it("keeps the stale run visible when one older sibling precedes the selected branch", () => {
        expect(rows("4").map(({ id }) => id)).toEqual(expanded);
      });
    },
  );
});

describe("Sidebar subtask collapsing", () => {
  const roots = ownedRoots();
  const done = { status: "completed" } as const;
  const parentWithTwoDone = [
    task(1),
    task(2, { parentTid: 1, ...done }),
    task(3, { parentTid: 1, ...done }),
  ];

  it("collapses stopped subtasks into a summary row when parent is not selected", () => {
    const flat = items(parentWithTwoDone, null);
    expect(flat.map((i) => i.id)).toEqual(["1", "subtasks:1"]);
    const summary = flat[1]!;
    expect(summary.summary?.title).toBe("(2 subtasks)");
    expect(summary.selectId).toBe("2");
    expect(summary.attentionTids).toEqual([2, 3]);
    expect(summary.summary?.iconName).toBe("subtasks");
    expect(summary.summary?.statusClass).toBe("completed");
  });

  it("counts failed subtasks as stopped, graying the mixed-status icon", () => {
    const tasks = [
      task(1),
      task(2, { parentTid: 1, status: "failed" }),
      task(3, { parentTid: 1, ...done }),
    ];
    const flat = items(tasks, null);
    expect(flat.map((i) => i.id)).toEqual(["1", "subtasks:1"]);
    expect(flat[1]!.summary?.statusClass).toBe("");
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
    expect(items(tasks, null)[1]!.summary?.statusClass).toBe("failed");
  });

  it("folds a selected parent's stopped subtasks", () => {
    const tasks = [...parentWithTwoDone, task(4, { parentTid: 1, ...done })];
    const flat = items(tasks, "1");
    expect(flat.map(({ id }) => id)).toEqual(["1", "subtasks:1"]);
    expect(flat[1]).toMatchObject({
      summary: { title: "(3 subtasks)" },
      selectId: "2",
    });
  });

  it("shows all subtasks when the summary's target is selected", () => {
    const summary = items(parentWithTwoDone, "1")[1]!;
    expect(
      items(parentWithTwoDone, summary.selectId!).map(({ id }) => id),
    ).toEqual(["1", "2", "3"]);
  });

  it("keeps a single older sibling visible before the selected subtask", () => {
    expect(items(parentWithTwoDone, "3").map((i) => i.id)).toEqual([
      "1",
      "2",
      "3",
    ]);
  });

  it("folds exactly the stopped siblings older than the selected subtask", () => {
    const tasks = [
      ...parentWithTwoDone,
      task(4, { parentTid: 1, ...done }),
      task(5, { parentTid: 1, ...done }),
    ];
    const flat = items(tasks, "4");
    expect(flat.map(({ id }) => id)).toEqual(["1", "subtasks:1", "4", "5"]);
    expect(flat[1]).toMatchObject({
      summary: { title: "(2 subtasks)" },
      attentionTids: [2, 3],
    });
    expect(items(tasks, "3").map(({ id }) => id)).toEqual([
      "1",
      "2",
      "3",
      "4",
      "5",
    ]);
  });

  it("stops folding at the sibling that contains the selected descendant", () => {
    const tasks = [
      ...parentWithTwoDone,
      task(4, { parentTid: 1, ...done }),
      task(6, { parentTid: 4, ...done }),
    ];
    const flat = items(tasks, "6");
    expect(flat.map(({ id }) => id)).toEqual(["1", "subtasks:1", "4", "6"]);
    expect(flat[1]).toMatchObject({
      summary: { title: "(2 subtasks)" },
      attentionTids: [2, 3],
    });
  });

  it.each([
    ["oldest_first", ["1", "archive:1", "2", "3"]],
    ["newest_first", ["1", "3", "2", "archive:1"]],
  ] as const)(
    "shows the collapsed Archive group when the summary target is selected in %s order",
    (order, visible) => {
      const tasks = [
        ...parentWithTwoDone,
        task(5, { parentTid: 1, archived: true, ...done }),
      ];
      const tree = buildTree(tasks, { order });
      function rows(activeTaskId: string | null) {
        return flattenTree(
          tree,
          activeTaskId,
          false,
          order === "newest_first",
        ).filter((item) => item.kind === "ordinary");
      }

      const folded = rows(null);
      expect(folded.map(({ id }) => id)).toEqual(["1", "subtasks:1"]);
      const summary = folded[1]!;
      expect(summary.selectId).toBe("2");

      const opened = rows(summary.selectId!);
      expect(opened.map(({ id }) => id)).toEqual(visible);
      expect(summary.routeTask).toBe(
        opened.find(({ id }) => id === "2")!.routeTask,
      );
    },
  );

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

  it.each([
    [
      "an archived waiting child",
      [
        task(4, {
          parentTid: 1,
          archived: true,
          status: "waiting",
          hasPendingQuestion: true,
        }),
      ],
    ],
    [
      "an unarchived waiting descendant of an archived child",
      [
        task(4, { parentTid: 1, archived: true, ...done }),
        task(5, { parentTid: 4, status: "waiting", hasPendingQuestion: true }),
      ],
    ],
  ])(
    "keeps the folded summary asking for %s",
    (_description, archivedBranch) => {
      stubIntersectionObserver();
      const root = roots.create();
      roots.render(
        sidebar({
          tasks: [...parentWithTwoDone, ...archivedBranch],
          activeTaskId: null,
          tasksLoading: false,
          onSelectTask: vi.fn(),
          getTaskHref: (id) => `/task/${id}`,
        }),
        root,
      );
      const summary = root.querySelector(".sidebar-subtasks-summary.asking");
      expect(summary?.textContent).toBe("(2 subtasks)");
      expect(
        summary?.querySelector(".task-type-icon-question.asking"),
      ).not.toBeNull();
      expect(root.querySelector(".sidebar-archive-node")).toBeNull();
    },
  );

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
    expect(summary.summary?.title).toBe("(2 subtasks)");
    expect(summary.attentionTids).toEqual([4, 2, 3]);
    // The archived resumable task does not dilute the status vote.
    expect(summary.summary?.statusClass).toBe("completed");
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
    ).toMatchObject({ summary: { title: "Archive (2)" } });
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
      summary: { title: "Archive (1)" },
      depth: 1,
      guides: 1,
    });
    expect(flat[3]).toMatchObject({
      kind: "ordinary",
      summary: { title: "(2 subtasks)" },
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
    tasks: TaskState[],
    tasksLoading: boolean,
    onSelect = vi.fn(),
  ) => {
    roots.render(
      sidebar({
        tasks,
        tasksLoading,
        activeTaskId: null,

        onSelectTask: onSelect,
        getTaskHref: (id: string) => `/task/${id}`,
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

    onSelectTask: vi.fn(),
    getTaskHref: (id: string) => `/task/${id}`,
  };

  it("omits the account strip without account data and has no sidebar theme toggle", () => {
    const root = roots.create();
    roots.render(sidebar(props), root);
    expect(root.querySelector(".sidebar")).not.toBeNull();
    expect(root.querySelector(".sidebar-account")).toBeNull();
    expect(root.querySelector(".sidebar .theme-toggle")).toBeNull();
  });

  it("places account usage and the login warning in the sidebar account strip", () => {
    const root = roots.create();
    roots.render(
      sidebar({
        ...props,
        tasks: [task(1, { usageAgent: "claude" })],
        activeTaskId: "1",
        agentUsage: {
          claude: {
            type: "agent_usage",
            agent: "claude",
            updated_at: 1_700_000_000,
            credential_expires_at: "2020-01-01T00:00:00Z",
            rows: [
              {
                id: "five_hour",
                label: "5h",
                period_seconds: 18_000,
                observed_at: 1,
                measure: { kind: "percent", utilization: 42 },
              },
            ],
          },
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

  function mount(
    tasks: TaskState[],
    inputDraftTids: ReadonlySet<number>,
    readInputDraft: (tid: number) => string = () => "",
  ) {
    const root = roots.create();
    roots.render(
      withTaskLinks(
        h(Sidebar, {
          automaticSelection: false,
          drawerOpen: false,
          tasksLoading: false,
          activeTaskId: null,
          readInputDraft,
          onSelectTask: vi.fn(),
          getTaskHref: (id) => `/task/${id}`,
        }),
        {
          tasks: new Map(
            tasks.map((task) => [
              task.uuid,
              {
                ...task,
                needsAttention: task.tid === 3,
                ordinaryDraftPresent:
                  task.tid !== null && inputDraftTids.has(task.tid),
              },
            ]),
          ),
          taskTypesFor: ({ workspace, projectPath }) => [
            { name: "plan", icon: "plan-mode", allowed_agents: ["agent"] },
            ...(workspace === "source" && projectPath === "/proj"
              ? [
                  {
                    name: "flaky_investigator",
                    icon: "bug",
                    allowed_agents: ["agent"],
                  },
                ]
              : []),
          ],
        },
      ),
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

  it("shows the first hidden draft in folded subtree order", () => {
    const root = mount(
      [
        task(1),
        task(2, { parentTid: 1, status: "completed" }),
        task(3, { parentTid: 1, status: "completed" }),
        task(4, { parentTid: 1, archived: true, status: "completed" }),
        task(5, { parentTid: 4, resumable: true }),
      ],
      new Set([2, 5]),
      (tid) => `Draft for task ${tid}`,
    );

    const indicator = root.querySelector<HTMLElement>(
      '[data-tid="subtasks:1"] .draft-indicator',
    )!;
    indicator.dispatchEvent(new Event("pointerenter"));

    // The archive group is traversed before the completed siblings.
    expect(indicator.title).toBe("Draft for task 5");
  });

  it("replaces the paused task's type icon with the pause mask", () => {
    const root = mount(
      [
        task(1, { taskType: "plan", alive: true, isProcessing: true }),
        task(2, {
          taskType: "plan",
          alive: true,
          isProcessing: true,
          paused: true,
        }),
      ],
      new Set(),
    );

    expect(
      root.querySelector('[data-tid="1"] .task-type-icon-plan-mode'),
    ).not.toBeNull();
    const paused = root.querySelector('[data-tid="2"]')!;
    expect(paused.querySelector(".task-type-icon-plan-mode")).toBeNull();
    const icon = paused.querySelector(".task-type-icon-pause.paused")!;
    expect(getComputedStyle(icon).maskImage).toContain("data:image/svg+xml");
  });

  it("uses the sidebar row's project catalog for its icon", () => {
    const root = mount(
      [
        task(1, {
          taskType: "flaky_investigator",
          workspace: "source",
          projectPath: "/proj",
        }),
        task(2, {
          taskType: "flaky_investigator",
          workspace: "source",
          projectPath: "/other",
        }),
      ],
      new Set(),
    );

    expect(
      root.querySelector('[data-tid="1"] .task-type-icon-bug'),
    ).not.toBeNull();
    expect(
      root.querySelector('[data-tid="2"] .task-type-icon-dot'),
    ).not.toBeNull();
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

it.each(["claude_pre_undo", "codex_thread"] as const)(
  "keeps an ordinary fork visible when its %s parent is archived",
  (resourceKind) => {
    const tasks = [
      task(1),
      task(2, { parentTid: 1 }),
      task(3, { parentTid: 2, resourceKind, archived: true }),
      task(4, { parentTid: 3, relationType: "fork" }),
      task(5, { parentTid: 4 }),
    ];

    expect(items(tasks, "4").map(({ id, depth }) => [id, depth])).toEqual([
      ["1", 0],
      ["2", 1],
      ["archive:2", 2],
      ["4", 2],
      ["5", 3],
    ]);
    expect(items(tasks, "3").map(({ id, depth }) => [id, depth])).toEqual([
      ["1", 0],
      ["2", 1],
      ["archive:2", 2],
      ["3", 3],
      ["4", 2],
      ["5", 3],
    ]);
  },
);

it.each([
  ["creation", "oldest_first", ["archive:1", "3", "4", "5"]],
  ["creation", "newest_first", ["5", "4", "3", "archive:1"]],
  ["activity", "oldest_first", ["archive:1", "5", "3", "4"]],
  ["activity", "newest_first", ["4", "3", "5", "archive:1"]],
] as const)(
  "orders a lifted fork among its new siblings by %s with %s",
  (sort, order, expected) => {
    const tasks = [
      task(1),
      task(2, { parentTid: 1, resourceKind: "codex_thread", archived: true }),
      task(3, { parentTid: 1, lastActive: 20 }),
      task(4, { parentTid: 2, relationType: "fork", lastActive: 30 }),
      task(5, { parentTid: 1, lastActive: 10 }),
    ];
    const config = { sort, order };

    expect(
      flattenTree(buildTree(tasks, config), "4", false)
        .filter((item) => item.kind === "ordinary")
        .map(({ id }) => id),
    ).toEqual(["1", ...expected]);
    expect(flatTaskOrder(tasks, config)).toEqual([
      "1",
      ...expected.flatMap((id) => (id === "archive:1" ? [id, "2"] : [id])),
    ]);
  },
);

it("keeps the fork inside the archived ordinary owner's subtree", () => {
  const tasks = [
    task(1, { archived: true }),
    task(2, { parentTid: 1, resourceKind: "codex_thread", archived: true }),
    task(3, { parentTid: 2, relationType: "fork" }),
    task(4, { parentTid: 3 }),
  ];

  expect(items(tasks, null).map(({ id }) => id)).toEqual(["archive"]);
  expect(items(tasks, "3").map(({ id, depth }) => [id, depth])).toEqual([
    ["archive", 0],
    ["1", 1],
    ["archive:1", 2],
    ["3", 2],
    ["4", 3],
  ]);
});

describe("Sidebar Antigravity subagents", () => {
  const roots = ownedRoots();

  it("renders a subtask icon at each level of the owner's subagent tree", () => {
    const root = roots.create();
    roots.render(
      sidebar({
        tasks: [
          task(1),
          task(2, { parentTid: 1, resourceKind: "agy_subagent" }),
          task(3, { parentTid: 2, resourceKind: "agy_subagent" }),
        ],
        tasksLoading: false,
        activeTaskId: null,
        onSelectTask: vi.fn(),
        getTaskHref: (id) => `/task/${id}`,
      }),
      root,
    );

    for (const [tid, depth] of [
      [2, 1],
      [3, 2],
    ] as const) {
      const row = root.querySelector(`.sidebar-item[data-tid="${tid}"]`);
      expect(row?.querySelectorAll(".tree-connectors svg")).toHaveLength(depth);
      expect(row?.querySelector(".task-type-icon-subtasks")).not.toBeNull();
    }
  });
});

it("keeps nested virtual resources under their immediate parents", () => {
  const owner = task(1);
  const parent = task(2, { parentTid: 1, resourceKind: "claude_subagent" });
  const child = task(3, { parentTid: 2, resourceKind: "claude_subagent" });
  expect(buildTree([child, owner, parent])).toMatchObject([
    {
      id: "1",
      children: [{ id: "2", children: [{ id: "3", children: [] }] }],
    },
  ]);
});
