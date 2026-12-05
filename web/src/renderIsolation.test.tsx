/** @vitest-environment jsdom */

import { act } from "preact/test-utils";
import { expect, it, vi } from "vitest";
import { App } from "./app";
import { Markdown } from "./components/Markdown";
import { TaskRoutesContext } from "./components/TaskLink";
import { TaskOrigin } from "./components/TaskOrigin";
import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import { linkView } from "./taskProjections";
import { TaskStore } from "./taskStore";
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

async function mountTranscript(
  lastAnswer: string,
  backgroundProjectName?: string,
  importableTarget = false,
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
      tasks: [tid, backgroundTid, 44].map((id) => ({
        tid: id,
        title: `Task ${id}`,
        workspace: importableTarget && id === backgroundTid ? "" : "source",
        project_path:
          backgroundProjectName && id === backgroundTid && !importableTarget
            ? backgroundProjectPath
            : projectPath,
        driver: "claude",
        child_count: 0,
        alive: !importableTarget || id !== backgroundTid,
        resumable: false,
        isProcessing: id === backgroundTid && !importableTarget,
        status:
          importableTarget && id === backgroundTid ? "importable" : "active",
      })),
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
      expect(takeCounts(), `typing "${value}"`).toEqual(publicationBaseline);
    }

    await flushPublication(() => {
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
    });
    expect(takeCounts(), "unopened task delta").toEqual(publicationBaseline);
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
