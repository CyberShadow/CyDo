/** @vitest-environment jsdom */

import { act } from "preact/test-utils";
import { expect, it, vi } from "vitest";
import { App } from "./app";
import { Markdown } from "./components/Markdown";
import { TaskRoutesContext } from "./components/TaskLink";
import { TaskOrigin } from "./components/TaskOrigin";
import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import type { TaskListEntry } from "./protocol";
import { buildTree } from "./sidebarLayout";
import { linkView, sidebarRow } from "./taskProjections";
import { TaskStore, type TaskReader } from "./taskStore";
import {
  MockConnection,
  mountAppForRenderCounts,
} from "./test-support/renderCounts";
import { makeTaskState, type DisplayMessage } from "./types";
import { TaskStoreContext } from "./useTaskStore";

vi.hoisted(() => {
  vi.stubGlobal("CSS", {
    supports: () => false,
    escape: (value: string) => value,
  });
  vi.stubGlobal("matchMedia", () => ({
    matches: false,
    addEventListener() {},
    removeEventListener() {},
  }));
});

let connection: MockConnection;

vi.mock("./connection", () => ({
  Connection: function () {
    connection = new MockConnection();
    return connection;
  },
}));

let store: TaskReader;

vi.mock("./useSessionManager", async (importOriginal) => {
  const actual = await importOriginal<typeof import("./useSessionManager")>();
  return {
    ...actual,
    useTaskManager: (...args: Parameters<typeof actual.useTaskManager>) => {
      const manager = actual.useTaskManager(...args);
      store = manager.store;
      return manager;
    },
  };
});

vi.mock("./sidebarLayout", async (importOriginal) => {
  const actual = await importOriginal<typeof import("./sidebarLayout")>();
  return { ...actual, buildTree: vi.fn(actual.buildTree) };
});

const publicationBaseline = {
  App: 0,
  AppContent: 1,
  Sidebar: 0,
  SidebarItem: 0,
  TaskLink: 0,
  SessionViewInner: 1,
  MessageView: 0,
  rowBuilds: 20,
  AskUserForm: 1,
};

const tid = 42;
const backgroundTid = 43;
const projectPath = "/source/project";

const backgroundProjectPath = "/source/background";

function publishWorkspaces(backgroundProjectName?: string) {
  connection.onControlMessage({
    type: "workspaces_list",
    workspaces: [
      {
        name: "source",
        default_agent: "",
        default_task_type: "",
        discovery: "ready",
        projects: [
          { name: "project", path: projectPath, virtual: false, exists: true },
          ...(backgroundProjectName
            ? [
                {
                  name: backgroundProjectName,
                  path: backgroundProjectPath,
                  virtual: false,
                  exists: true,
                },
              ]
            : []),
        ],
      },
    ],
  });
}

function taskEntry(
  id: number,
  overrides: Partial<TaskListEntry> = {},
): TaskListEntry {
  return {
    tid: id,
    title: `Task ${id}`,
    workspace: "source",
    project_path: projectPath,
    driver: "claude",
    child_count: 0,
    alive: true,
    resumable: false,
    isProcessing: false,
    status: "active",
    ...overrides,
  };
}

function streamBackgroundDelta() {
  connection.onTaskMessage(
    backgroundTid,
    {
      type: "item/delta",
      delta_type: "text_delta",
      item_id: "background-answer",
      content: " quietly",
    },
    1,
  );
}

async function mountTranscript(
  lastAnswer: string,
  backgroundProjectName?: string,
  importableTarget = false,
  { tasks, ask = true }: { tasks?: TaskListEntry[]; ask?: boolean } = {},
) {
  const app = await mountAppForRenderCounts(
    `/source/project/task/${tid}`,
    <App />,
  );
  const { root, flushPublication } = app;
  expect(root.querySelector(".error-boundary")?.textContent).toBeUndefined();
  await flushPublication(() => {
    publishWorkspaces(backgroundProjectName);
    connection.onControlMessage({
      type: "server_status",
      protocol_fingerprint: PROTOCOL_FINGERPRINT,
      dev_mode: false,
      build_id: "",
      ui: {
        history: { initial_events: 100 },
        usage: { coloring: "pace", remaining: false },
        sidebar: { order: "oldest_first", sort: "creation" },
      },
      heic_conversion: { available: true },
      auth_enabled: false,
    });
    connection.onControlMessage({
      type: "tasks_list",
      complete: true,
      tasks:
        tasks ??
        [tid, backgroundTid, 44].map((id) =>
          taskEntry(id, {
            workspace: importableTarget && id === backgroundTid ? "" : "source",
            project_path:
              backgroundProjectName && id === backgroundTid && !importableTarget
                ? backgroundProjectPath
                : projectPath,
            alive: !importableTarget || id !== backgroundTid,
            isProcessing: id === backgroundTid && !importableTarget,
            status:
              importableTarget && id === backgroundTid
                ? "importable"
                : "active",
          }),
        ),
    });
  });

  const historyLength = 40;
  expect(connection.requestHistory.mock.calls.map(([id]) => id)).toEqual([tid]);
  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_history_start",
      tid,
      total: historyLength,
      window_start: 0,
      history_length: historyLength,
      user_before_window: false,
    });
    for (let i = 0; i < 10; i++) {
      const user = `user-${i}`;
      const assistant = `assistant-${i}`;
      connection.onTaskMessage(
        tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: user,
          uuid: user,
          content: [{ type: "text", text: `Question ${i}` }],
        },
        4 * i,
      );
      connection.onTaskMessage(
        tid,
        {
          type: "item/started",
          item_type: "text",
          item_id: assistant,
          text: i === 9 ? lastAnswer : `Answer ${i}`,
        },
        4 * i + 1,
      );
      connection.onTaskMessage(
        tid,
        {
          type: "item/completed",
          item_id: assistant,
        },
        4 * i + 2,
      );
      connection.onTaskMessage(tid, { type: "turn/stop" }, 4 * i + 3);
    }
    connection.onControlMessage({ type: "task_history_end", tid });
    if (!importableTarget) {
      connection.onTaskMessage(
        backgroundTid,
        {
          type: "item/started",
          item_type: "text",
          item_id: "background-answer",
          text: "Streaming",
        },
        0,
      );
    }
    if (!ask) return;
    connection.onControlMessage({
      type: "ask_user_question",
      tid,
      tool_use_id: "ask",
      draft: [{ selectedOptions: [], other: false, customText: "" }],
      questions: [
        {
          header: "Scope",
          question: "Which files?",
          options: [{ label: "All", description: "Review every file" }],
        },
      ],
    });
  });
  return app;
}

it.each([1, 2])(
  "matches the real App render baseline for AskUser draft edits and an unopened task delta (mount %i)",
  async () => {
    const { root, flushPublication, takeCounts, assertSetupCounts } =
      await mountTranscript("See [follow-up](/task/43).");

    expect(root.querySelectorAll(".sidebar-item[data-tid]")).toHaveLength(3);
    expect(root.querySelectorAll(".message-list .user-message")).toHaveLength(
      10,
    );
    expect(
      root.querySelector(
        '.message-list a.task-link[data-markdown-destination="/task/43"]',
      ),
    ).not.toBeNull();
    expect(assertSetupCounts().MessageView).toBe(20);

    const other = root.querySelector<HTMLButtonElement>(
      ".ask-user-form button.other",
    )!;
    expect(other.textContent.trim()).toBe("Other");
    await act(() => {
      other.click();
    });
    expect(connection.setAskUserDraft).toHaveBeenLastCalledWith(tid, "ask", [
      { selectedOptions: [], other: true, customText: "" },
    ]);
    takeCounts();

    for (const value of ["a", "ab", "abc"]) {
      const textarea =
        root.querySelector<HTMLTextAreaElement>(".ask-custom-input")!;
      await act(() => {
        textarea.value = value;
        textarea.dispatchEvent(new Event("input", { bubbles: true }));
      });
      expect(textarea.value).toBe(value);
      expect(takeCounts(), `typing "${value}"`).toMatchObject(
        publicationBaseline,
      );
    }

    await flushPublication(streamBackgroundDelta);
    expect(takeCounts(), "unopened task delta").toMatchObject({
      ...publicationBaseline,
      SessionViewInner: 0,
      rowBuilds: 0,
      AskUserForm: 0,
    });
    expect(connection.requestHistory.mock.calls.map(([id]) => id)).toEqual([
      tid,
    ]);
  },
);

it("updates both transcript links when the target's project is renamed", async () => {
  const { root, flushPublication, takeCounts } = await mountTranscript(
    "See [43](/task/43) and [43](/task/43).",
    "background",
  );
  const hrefs = () =>
    Array.from(
      root.querySelectorAll(
        '.message-list a.task-link[data-markdown-destination="/task/43"]',
      ),
      (link) => link.getAttribute("href"),
    );

  expect(hrefs()).toEqual([
    "/source/background/task/43",
    "/source/background/task/43",
  ]);
  takeCounts();

  await flushPublication(() => {
    publishWorkspaces("renamed");
  });
  expect(hrefs()).toEqual([
    "/source/renamed/task/43",
    "/source/renamed/task/43",
  ]);
  expect(takeCounts().TaskLink).toBe(2);
});

it.each([
  ["/alternate/project/task/42", "/alternate/project/task/43"],
  ["/source/background/task/44", "/task/43"],
])(
  "refreshes importable links after navigating to %s",
  async (destination, expectedHref) => {
    const { root, flushPublication, takeCounts } = await mountTranscript(
      "See [target](/task/43).",
      "background",
      true,
    );
    await flushPublication(() => {
      connection.onControlMessage({
        type: "workspaces_list",
        workspaces: [
          {
            name: "source",
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
            projects: [
              {
                name: "project",
                path: projectPath,
                virtual: false,
                exists: true,
              },
              {
                name: "background",
                path: backgroundProjectPath,
                virtual: false,
                exists: true,
              },
            ],
          },
          {
            name: "alternate",
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
            projects: [
              {
                name: "project",
                path: projectPath,
                virtual: false,
                exists: true,
              },
            ],
          },
        ],
      });
      for (const id of [tid, backgroundTid, 44]) {
        const isDestination = id === 44;
        connection.onControlMessage({
          type: "task_updated",
          task: {
            tid: id,
            title: `Task ${id}`,
            workspace: isDestination ? "source" : "",
            project_path: isDestination ? backgroundProjectPath : projectPath,
            driver: "claude",
            child_count: 0,
            alive: false,
            resumable: false,
            isProcessing: false,
            status: isDestination ? "completed" : "importable",
          },
        });
      }
    });

    const findLink = () =>
      root.querySelector(
        '[data-tid="42"] a.task-link[data-markdown-destination="/task/43"]',
      );
    const link = findLink();
    expect(link?.getAttribute("href")).toBe("/source/project/task/43");
    takeCounts();

    await act(() => {
      history.pushState(null, "", destination);
      window.dispatchEvent(new PopStateEvent("popstate"));
    });

    expect(location.pathname).toBe(destination);
    expect(findLink()).toBe(link);
    expect(link?.getAttribute("href")).toBe(expectedHref);
    expect(takeCounts().TaskLink).toBe(1);
  },
);

it("shares the target projection across transcript and banner links", async () => {
  const store = new TaskStore();
  const body: DisplayMessage = {
    id: "streaming-answer",
    type: "assistant",
    content: [{ type: "text", text: "Streaming" }],
    streaming: true,
  };
  const target = {
    ...makeTaskState(7, true, false, "Original"),
    messages: [body],
  };
  const other = makeTaskState(8, true, false, "Other");
  store.publish(
    [
      [target.uuid, target],
      [other.uuid, other],
    ],
    "always",
  );
  const getTaskHref = vi.fn((id: string) => `/task/${id}`);
  const { root, takeCounts } = await mountAppForRenderCounts(
    "/",
    <TaskStoreContext.Provider value={store}>
      <TaskRoutesContext.Provider value={{ getTaskHref, taskTypes: [] }}>
        <Markdown
          text="[7](/task/7) and [8](/task/8)"
          enableSourceToggle={false}
        />
        <TaskOrigin creatorTid={7} />
      </TaskRoutesContext.Provider>
    </TaskStoreContext.Provider>,
  );
  const titles = () =>
    Array.from(root.querySelectorAll(".task-link"), (link) =>
      link.getAttribute("title"),
    );
  const evaluations = () => store.projectionEvaluations?.get(linkView.name);
  expect(titles()).toEqual(["Original", "Other", "Original"]);
  expect(takeCounts().TaskLink).toBe(3);
  expect(evaluations()).toBe(2);

  getTaskHref.mockClear();
  const renamed = { ...target, title: "Renamed" };
  await act(() => {
    store.publish([[renamed.uuid, renamed]], "always");
  });

  expect(titles()).toEqual(["Renamed", "Other", "Renamed"]);
  expect(takeCounts().TaskLink).toBe(2);
  expect(getTaskHref.mock.calls.map(([id]) => id)).toEqual(["7", "7"]);
  expect(evaluations()).toBe(3);

  const streamed = {
    ...renamed,
    messages: [
      { ...body, content: [{ type: "text", text: "Streaming quietly" }] },
    ],
  };
  await act(() => {
    store.publish([[streamed.uuid, streamed]], "always");
  });
  expect(takeCounts().TaskLink).toBe(0);
});

it("keeps the indicator if a peer clears an older saved draft before the local same-presence edit is saved", async () => {
  const { root, flushPublication } = await mountTranscript(
    "Answer",
    undefined,
    false,
    {
      ask: false,
      tasks: [taskEntry(tid, { draft: "saved" }), taskEntry(backgroundTid)],
    },
  );
  const textarea = root.querySelector<HTMLTextAreaElement>(".input-textarea")!;
  const indicator = () =>
    root.querySelector<HTMLElement>(
      `.sidebar-item[data-tid="${tid}"] .draft-indicator`,
    );
  expect(textarea.value).toBe("saved");
  expect(indicator()).not.toBeNull();
  const version = store.version;
  await act(() => {
    textarea.value = "saved plus unsent edit";
    textarea.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(store.version).toBe(version);
  expect(indicator()).not.toBeNull();

  await flushPublication(() => {
    connection.onControlMessage({
      type: "draft_updated",
      tid,
      old_draft: "saved",
      new_draft: "",
    });
  });
  expect(textarea.value).toBe("saved plus unsent edit");
  expect(store.getByTid(tid)?.serverDraft).toBeUndefined();
  expect.soft(indicator(), "sidebar indicator").not.toBeNull();
  await act(() => {
    document.dispatchEvent(
      new KeyboardEvent("keydown", { key: "k", ctrlKey: true }),
    );
  });
  const searchIndicator = () =>
    root.querySelector(
      `.search-result-item[href$="/task/${tid}"] .draft-indicator`,
    );
  expect.soft(searchIndicator(), "search indicator").not.toBeNull();
});

it("never publishes a deleted task as drafted between its local clear and removal", async () => {
  const { root, flushPublication } = await mountTranscript(
    "Answer",
    undefined,
    false,
    {
      ask: false,
      tasks: [taskEntry(tid, { draft: "saved" }), taskEntry(backgroundTid)],
    },
  );
  const textarea = root.querySelector<HTMLTextAreaElement>(".input-textarea")!;
  expect(textarea.value).toBe("saved");
  await act(() => {
    textarea.value = "";
    textarea.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(store.getByTid(tid)?.serverDraft).toBe("saved");
  expect(store.projectTid(tid, sidebarRow)?.hasOrdinaryDraft).toBe(false);
  const observed: (boolean | undefined)[] = [];
  const unsubscribe = store.subscribeIndex("sidebar")(() =>
    observed.push(store.projectTid(tid, sidebarRow)?.hasOrdinaryDraft),
  );
  try {
    await flushPublication(() => {
      connection.onControlMessage({ type: "task_deleted", tid });
    });
    expect(store.getByTid(tid)).toBeUndefined();
    expect(observed).toEqual([undefined]);
  } finally {
    unsubscribe();
  }
});

it("renders no SidebarItem rows when typing in an already nonempty ordinary draft", async () => {
  const { root, takeCounts } = await mountTranscript(
    "Answer",
    undefined,
    false,
    {
      ask: false,
    },
  );
  const textarea = root.querySelector<HTMLTextAreaElement>(".input-textarea")!;
  const indicatorSelector = `.sidebar-item[data-tid="${tid}"] .draft-indicator`;
  expect(takeCounts().SidebarItem).toBeGreaterThan(0);
  expect(textarea.value).toBe("");
  expect(root.querySelector(indicatorSelector)).toBeNull();

  const typeDraft = (value: string) =>
    act(() => {
      textarea.value = value;
      textarea.dispatchEvent(new Event("input", { bubbles: true }));
    });

  await typeDraft("a");
  expect(root.querySelector(indicatorSelector)).not.toBeNull();
  takeCounts();

  const sidebar = store.index("sidebar");
  await typeDraft("ab");
  expect(store.index("sidebar")).toBe(sidebar);
  expect(takeCounts()).toMatchObject({ Sidebar: 0, SidebarItem: 0 });

  const indicator = root.querySelector<HTMLElement>(indicatorSelector)!;
  indicator.dispatchEvent(new Event("pointerenter"));
  expect(indicator.title).toBe("ab");
});

it("renders only the renamed sidebar row among sidebar and catalog consumers", async () => {
  const tree = vi.mocked(buildTree);
  tree.mockClear();
  const { root, flushPublication, takeCounts } =
    await mountTranscript("Answer");
  const row = root.querySelector(`.sidebar-item[data-tid="${backgroundTid}"]`)!;
  expect(row.textContent).toContain(`Task ${backgroundTid}`);
  const setup = takeCounts();
  expect(setup.Sidebar).toBeGreaterThan(0);
  expect(setup.SidebarItem).toBeGreaterThan(0);
  expect(tree.mock.calls.length).toBeGreaterThan(0);
  tree.mockClear();

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: taskEntry(backgroundTid, { title: "Renamed", isProcessing: true }),
    });
  });

  expect(row.textContent).toContain("Renamed");
  expect(takeCounts()).toMatchObject({
    Sidebar: 0,
    SidebarItem: 1,
    WelcomePage: 0,
    SearchPopup: 0,
  });
  expect(tree).toHaveBeenCalledTimes(0);
});

it("renders Sidebar once when a child completes and the completed subtasks fold", async () => {
  const parentTid = 44;
  const child = taskEntry(backgroundTid, { parent_tid: parentTid });
  const unrelated = taskEntry(46);
  const completed = { alive: false, status: "completed" } as const;
  const { root, flushPublication, takeCounts } = await mountTranscript(
    "Answer",
    undefined,
    false,
    {
      tasks: [
        taskEntry(tid),
        taskEntry(parentTid, { child_count: 2 }),
        child,
        taskEntry(45, {
          parent_tid: parentTid,
          ...completed,
        }),
        unrelated,
        taskEntry(47, { child_count: 2 }),
        taskEntry(48, { parent_tid: 47, ...completed }),
        taskEntry(49, { parent_tid: 47, ...completed }),
        taskEntry(50, { archived: true, ...completed }),
        taskEntry(51, { alive: false, status: "importable" }),
      ],
    },
  );
  const sidebarRow = (id: string) =>
    root.querySelector(`.sidebar-item[data-tid="${id}"]`);
  expect(sidebarRow("subtasks:44")).toBeNull();
  expect(sidebarRow("subtasks:47")?.textContent).toContain("(2 subtasks)");
  expect(sidebarRow("archive")?.textContent).toContain("Archive (1)");
  expect(sidebarRow("import")?.textContent).toContain("Import (1)");
  expect(
    root.querySelector(`.sidebar-item[data-tid="${backgroundTid}"]`),
  ).not.toBeNull();
  expect(takeCounts().Sidebar).toBeGreaterThan(0);

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: { ...child, alive: false, status: "completed" },
    });
  });

  const summary = sidebarRow("subtasks:44");
  expect(summary).not.toBeNull();
  expect(summary!.textContent).toContain("(2 subtasks)");
  expect(
    summary!.querySelector(".task-type-icon-subtasks.completed"),
  ).not.toBeNull();
  expect(
    root.querySelector(`.sidebar-item[data-tid="${backgroundTid}"]`),
  ).toBeNull();
  expect(takeCounts()).toMatchObject({ Sidebar: 1, SidebarItem: 1 });

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: { ...unrelated, alive: false, status: "failed" },
    });
  });
  expect(
    sidebarRow("46")?.querySelector(".task-type-icon.failed"),
  ).not.toBeNull();
  expect(takeCounts()).toMatchObject({ Sidebar: 1, SidebarItem: 1 });
});

it("keeps a nested archive group in the parent task's project", async () => {
  const parent = taskEntry(tid, { child_count: 1 });
  const child = taskEntry(backgroundTid, {
    parent_tid: tid,
    alive: false,
    status: "completed",
  });
  const { root, flushPublication } = await mountTranscript(
    "See [child](/task/43).",
    undefined,
    false,
    { tasks: [parent, child] },
  );
  const chip = () => root.querySelector(".message-list a.task-link");
  const group = () =>
    root.querySelector('.sidebar-item[data-tid="archive:42"]');
  expect(chip()?.getAttribute("href")).toBe("/source/project/task/43");
  expect(group()).toBeNull();

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: { ...child, archived: true },
    });
  });
  expect(chip()?.getAttribute("href")).toBe("/source/project/task/43");
  expect(group()?.textContent).toContain("Archive (1)");
  expect(group()?.getAttribute("href")).toBe("/source/project/archive/42");
});

it("updates sidebar glow, banner and title for background attention without rendering transcript rows", async () => {
  const { root, flushPublication, takeCounts, observed } =
    await mountTranscript("Answer", undefined, false, { ask: false });
  const row = root.querySelector(`.sidebar-item[data-tid="${backgroundTid}"]`)!;
  const bannerToggle = root.querySelector(".task-bar .hamburger-btn")!;
  const sidebarList = root.querySelector(".sidebar-list-wrapper")!;
  expect(row.classList.contains("attention")).toBe(false);
  expect(observed.has(row)).toBe(false);
  expect(sidebarList.hasAttribute("data-glow-below")).toBe(false);
  expect(bannerToggle.getAttribute("title")).toBe("Toggle sidebar");
  expect(document.title).toBe("Task 42 — CyDo");
  const setup = takeCounts();
  expect(setup.Sidebar).toBeGreaterThan(0);
  expect(setup.SystemBanner).toBeGreaterThan(0);
  expect(setup.MessageView).toBe(20);

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: taskEntry(backgroundTid, {
        needsAttention: true,
        isProcessing: true,
      }),
    });
  });

  expect(row.classList.contains("attention")).toBe(true);
  expect(bannerToggle.getAttribute("title")).toBe(
    "Toggle sidebar — sessions need attention",
  );
  expect(document.title).toBe("(1) Task 42 — CyDo");
  expect(takeCounts()).toMatchObject({ Sidebar: 1, MessageView: 0 });

  const reportIntersection = observed.get(row);
  expect(reportIntersection).toBeDefined();
  await act(() => {
    reportIntersection!(false);
  });
  expect(sidebarList.getAttribute("data-glow-below")).toBe("attention");
  expect(takeCounts()).toMatchObject({ Sidebar: 1, MessageView: 0 });
});

it("updates asking rows and summaries without rebuilding Sidebar for live questions", async () => {
  const tree = vi.mocked(buildTree);
  tree.mockClear();
  const live = taskEntry(backgroundTid, {
    status: "waiting",
    isProcessing: true,
  });
  const hidden = taskEntry(48, { parent_tid: 47, status: "waiting" });
  const completed = { alive: false, status: "completed" } as const;
  const { root, flushPublication, takeCounts, observed } =
    await mountTranscript("Answer", undefined, false, {
      ask: false,
      tasks: [
        taskEntry(tid),
        live,
        taskEntry(44, { child_count: 3 }),
        taskEntry(45, { parent_tid: 44, ...completed }),
        taskEntry(46, { parent_tid: 44, ...completed }),
        taskEntry(47, {
          parent_tid: 44,
          child_count: 1,
          archived: true,
          ...completed,
        }),
        hidden,
      ],
    });
  const row = root.querySelector(`.sidebar-item[data-tid="${backgroundTid}"]`)!;
  const summary = root.querySelector(".sidebar-subtasks-summary")!;
  expect(row.classList.contains("asking")).toBe(false);
  expect(summary.classList.contains("asking")).toBe(false);
  expect(takeCounts().Sidebar).toBeGreaterThan(0);
  expect(tree.mock.calls.length).toBeGreaterThan(0);
  tree.mockClear();
  const sidebar = store.index("sidebar");
  const sidebarList = root.querySelector(".sidebar-list-wrapper")!;

  for (const [task, element] of [
    [live, row],
    [hidden, summary],
  ] as const) {
    await flushPublication(() => {
      connection.onControlMessage({
        type: "task_updated",
        task: { ...task, hasPendingQuestion: true },
      });
    });
    expect(element.classList.contains("asking")).toBe(true);
    expect(
      element.querySelector(".task-type-icon-question.asking"),
    ).not.toBeNull();
    expect(store.index("sidebar")).toBe(sidebar);
    expect(tree).not.toHaveBeenCalled();
    expect(takeCounts()).toMatchObject({ Sidebar: 1, SidebarItem: 1 });

    const reportIntersection = observed.get(element);
    expect(reportIntersection).toBeDefined();
    await act(() => {
      reportIntersection!(false);
    });
    expect(sidebarList.getAttribute("data-glow-below")).toBe("asking");

    await flushPublication(() => {
      connection.onControlMessage({
        type: "task_updated",
        task: { ...task, hasPendingQuestion: false },
      });
    });
    expect(element.classList.contains("asking")).toBe(false);
    expect(observed.has(element)).toBe(false);
    expect(sidebarList.hasAttribute("data-glow-below")).toBe(false);
    expect(store.index("sidebar")).toBe(sidebar);
    expect(tree).not.toHaveBeenCalled();
    takeCounts();
  }
});

it("keeps sidebar, attention and catalog snapshots stable for an unopened task delta", async () => {
  const { root, flushPublication, takeCounts } =
    await mountTranscript("Answer");
  const indexes = ["sidebar", "attention", "catalog"] as const;
  const snapshots = indexes.map((name) => store.index(name));
  const setup = takeCounts();
  expect(setup.Sidebar).toBeGreaterThan(0);
  expect(setup.SidebarItem).toBeGreaterThan(0);
  expect(setup.SystemBanner).toBeGreaterThan(0);
  expect(connection.requestHistory.mock.calls.map(([id]) => id)).toEqual([tid]);
  expect(
    root.querySelector(`div[data-tid="${backgroundTid}"] .message-list`),
  ).toBeNull();
  const backgroundText = () =>
    Array.from(store.getByTid(backgroundTid)!.blocks.values()).find(
      (block) => block.itemId === "background-answer",
    )?.text;
  expect(backgroundText()).toBe("Streaming");

  await flushPublication(streamBackgroundDelta);

  expect(backgroundText()).toBe("Streaming quietly");
  indexes.forEach((name, i) => {
    expect(store.index(name), name).toBe(snapshots[i]);
  });
  expect(takeCounts()).toMatchObject({
    Sidebar: 0,
    SidebarItem: 0,
    SystemBanner: 0,
  });
});

it("skips Sidebar renders for usage updates to an unselected profile", async () => {
  const { root, flushPublication, takeCounts } = await mountTranscript(
    "Answer",
    undefined,
    false,
    {
      tasks: [
        taskEntry(tid, { usage_profile: "/profiles/work" }),
        taskEntry(backgroundTid, {
          usage_profile: "/profiles/personal",
          isProcessing: true,
        }),
      ],
    },
  );
  expect(takeCounts().Sidebar).toBeGreaterThan(0);

  const publishUsage = (profile: string, utilization: number) => {
    connection.onControlMessage({
      type: "agent_usage",
      profile,
      updated_at: 1,
      limits: { five_hour: { utilization } },
    });
  };
  const usage = () =>
    root.querySelector(".sidebar .account-usage-value")?.textContent;
  await flushPublication(() => {
    publishUsage("/profiles/work", 42);
  });
  expect(usage()).toBe("42%");
  takeCounts();

  await flushPublication(() => {
    publishUsage("/profiles/personal", 71);
  });
  expect(usage()).toBe("42%");
  expect(takeCounts().Sidebar).toBe(0);
});
