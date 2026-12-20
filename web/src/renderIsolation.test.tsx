import {
  taskListEntry,
  agentInfoEntry,
  taskCreatedMessage,
  draftUpdatedMessage,
} from "./testFixtures/controlMessages";
import { fixtureEventStream } from "./testing/isolatedEventFixtures";
/** @vitest-environment jsdom */

import { testTaskCapabilities } from "./testFixtures/taskCapabilities";
import { options, type VNode } from "preact";
import { act } from "preact/test-utils";
import { assert, beforeEach, expect, it, onTestFinished, vi } from "vitest";
import { App } from "./app";
import { Markdown } from "./components/Markdown";
import { TaskRoutesContext } from "./components/TaskLink";
import { TaskOrigin } from "./components/TaskOrigin";
import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import type {
  AgnosticEvent,
  ServerStatusMessage,
  TaskListEntry,
} from "./protocol";
import { buildTree } from "./sidebarLayout";
import { linkView, sidebarRow } from "./taskProjections";
import { TaskStore, type TaskReader } from "./taskStore";
import {
  MockConnection,
  mountAppForRenderCounts,
} from "./test-support/renderCounts";
import { makeTaskState, type DisplayMessage } from "./types";
import { TaskStoreContext } from "./useTaskStore";

beforeEach(() => {
  sessionStorage.clear();
});

vi.hoisted(() => {
  vi.stubGlobal("requestIdleCallback", vi.fn());
  vi.stubGlobal("cancelIdleCallback", vi.fn());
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

function observeTranscriptRenders() {
  const hooks = options as {
    __r: (vnode: VNode) => void;
    vnode: (vnode: VNode) => void;
  };
  const render = hooks.__r;
  const build = hooks.vnode;
  let counts = { listTids: [] as number[], rowBuilds: 0, nested: 0 };
  let rowRenders = new Map<string, number>();
  let chipRenders = 0;
  hooks.__r = (vnode) => {
    if (typeof vnode.type === "function") {
      if (
        /^MessageList2?$/.test(vnode.type.name) &&
        "taskTid" in vnode.props &&
        typeof vnode.props.taskTid === "number"
      ) {
        counts.listTids.push(vnode.props.taskTid);
      }
      if (/^MessageView2?$/.test(vnode.type.name) && "msg" in vnode.props) {
        const { id } = vnode.props.msg as DisplayMessage;
        rowRenders.set(id, (rowRenders.get(id) ?? 0) + 1);
      }
      if (/^NestedAssistantMessage2?$/.test(vnode.type.name)) counts.nested++;
      if (/^InteractiveSuggestionChip2?$/.test(vnode.type.name)) chipRenders++;
    }
    render(vnode);
  };
  hooks.vnode = (vnode) => {
    if (
      typeof vnode.type === "function" &&
      /^Memo\(MessageView2?\)$/.test(
        (vnode.type as { displayName?: string }).displayName ?? "",
      ) &&
      "msg" in vnode.props &&
      "taskUuid" in vnode.props
    ) {
      counts.rowBuilds++;
    }
    build(vnode);
  };
  onTestFinished(() => {
    hooks.vnode = build;
    hooks.__r = render;
  });
  return {
    takeTranscriptRenders: () => {
      const result = counts;
      counts = { listTids: [], rowBuilds: 0, nested: 0 };
      return result;
    },
    takeChipRenders: () => {
      const result = chipRenders;
      chipRenders = 0;
      return result;
    },
    takeRowRenders: () => {
      const result = rowRenders;
      rowRenders = new Map();
      return result;
    },
  };
}

const idlePaneCounts = {
  DocumentTitleSync: 0,
  App: 0,
  AppContent: 0,
  WelcomePage: 0,
  SearchPopup: 0,
  Sidebar: 0,
  SidebarItem: 0,
  TaskLink: 0,
  SystemBanner: 0,
  SessionViewInner: 0,
  TranscriptHost: 0,
  ComposerArea: 0,
  AskUserFormHost: 0,
  PermissionPromptFormHost: 0,
  PermissionPromptForm: 0,
  DraftSessionHost: 0,
  DraftSessionView: 0,
  MessageView: 0,
  rowBuilds: 0,
  AskUserForm: 0,
};

const indexNames = [
  "sidebar",
  "attention",
  "catalog",
  "panes",
  "lineage",
] as const;

function expectSingleDraftPublication() {
  const version = store.version;
  const snapshots = indexNames.map((name) => store.index(name));
  return () => {
    expect(store.version - version).toBe(1);
    indexNames.forEach((name, i) => {
      expect(store.index(name), name).toBe(snapshots[i]);
    });
  };
}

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
  return taskListEntry({
    capabilities: testTaskCapabilities,
    tid: id,
    title: `Task ${id}`,
    workspace: "source",
    project_path: projectPath,
    driver: "claude",
    child_count: 0,
    alive: true,
    resumable: false,
    browse_only: false,
    input_state: "ready" as const,
    agent_bound: false,
    isProcessing: false,
    status: "active",
    ...overrides,
  });
}

const referenceStreams = new Map<
  number,
  ReturnType<typeof fixtureEventStream>
>();
function deliver(tid: number, event: AgnosticEvent, seq: number) {
  let stream = referenceStreams.get(tid);
  if (!stream || seq === 0) {
    stream = fixtureEventStream("claude");
    referenceStreams.set(tid, stream);
  }
  connection.onTaskMessage(tid, ...stream(event, seq));
}

function streamBackgroundDelta() {
  deliver(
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

async function mountProjectTask(
  activeTid: number,
  tasks: TaskListEntry[],
  backgroundProjectName?: string,
) {
  const app = await mountAppForRenderCounts(
    `/source/project/task/${activeTid}`,
    <App />,
  );
  const transcriptRenders = observeTranscriptRenders();
  const { root, flushPublication } = app;
  expect(root.querySelector(".error-boundary")?.textContent).toBeUndefined();
  await flushPublication(() => {
    publishProject(tasks, backgroundProjectName);
  });
  return { ...app, ...transcriptRenders };
}

function publishProject(
  tasks: TaskListEntry[],
  backgroundProjectName?: string,
) {
  publishWorkspaces(backgroundProjectName);
  publishServerStatus();
  connection.onControlMessage({
    type: "tasks_list",
    complete: true,
    tasks,
  });
}

function publishServerStatus(
  ui: Partial<ServerStatusMessage["ui"]> = {},
  devMode = false,
) {
  connection.onControlMessage({
    type: "server_status",
    protocol_fingerprint: PROTOCOL_FINGERPRINT,
    dev_mode: devMode,
    build_id: "",
    ui: {
      agentic_config: {
        enabled: false,
        config_path: "/config/config.yaml",
        workspace: "",
        project_path: "",
        files: [],
      },
      performance: {
        rendered_tasks: {
          target: 4,
          unrender_after_ms: 300_000,
          idle_delay_ms: 2_000,
        },
      },
      history: { initial_events: 100 },
      usage: { coloring: "pace", remaining: false },
      sidebar: { order: "oldest_first", sort: "creation" },
      ...ui,
    },
    heic_conversion: { available: true },
    auth_enabled: false,
  });
}

it("isolates new-task composer keystrokes before and after draft creation", async () => {
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
  try {
    const { root, flushPublication, takeCounts } =
      await mountAppForRenderCounts("/source/project", <App />);
    await flushPublication(() => {
      publishProject([taskEntry(backgroundTid)]);
      const entry = {
        name: "entry",
        task_type: "blank",
        default_agent: "agent",
        allowed_agents: ["agent"],
        description: "",
        model_class: "",
        read_only: false,
      };
      connection.onControlMessage({
        type: "task_types_list",
        workspace: "",
        project_path: "",
        entry_points: [entry],
        type_info: [],
        default_task_type: "entry",
      });
      connection.onControlMessage({
        type: "project_task_types_list",
        workspace: "source",
        project_path: projectPath,
        entry_points: [entry],
        type_info: [],
      });
      connection.onControlMessage({
        type: "agents_list",
        agents: [
          agentInfoEntry({
            name: "agent",
            driver: "claude",
            supports_steering: true,
            availability: "available" as const,
          }),
        ],
        default_agent: "agent",
      });
    });
    const type = async (value: string) => {
      const textarea =
        root.querySelector<HTMLTextAreaElement>(".input-textarea")!;
      expect(textarea.disabled).toBe(false);
      await act(() => {
        textarea.value = value;
        textarea.dispatchEvent(new Event("input", { bubbles: true }));
      });
      expect(
        root.querySelector<HTMLTextAreaElement>(".input-textarea")?.value,
      ).toBe(value);
      return takeCounts();
    };
    takeCounts();
    const beforeCreate = await type("A");
    expect(connection.createTask).not.toHaveBeenCalled();
    await act(() => {
      vi.advanceTimersByTime(16);
    });
    expect(connection.createTask).toHaveBeenCalledTimes(1);
    const correlationId = connection.createTask.mock.lastCall?.[5];
    assert(correlationId);
    await flushPublication(() => {
      connection.onControlMessage(
        taskCreatedMessage({
          tid,
          workspace: "source",
          project_path: projectPath,
          correlation_id: correlationId,
          agent_name: "agent",
        }),
      );
    });
    expect(location.pathname).toBe(`/source/project/task/${tid}`);
    expect(connection.writeComposer).not.toHaveBeenCalled();
    await flushPublication(() => {
      connection.onControlMessage({
        type: "task_updated",
        task: taskListEntry({
          tid,
          workspace: "source",
          project_path: projectPath,
          entry_point: "entry",
          agent_name: "agent",
          status: "pending",
          draft: "",
          draft_rev: 0,
        }),
      });
    });
    const request = connection.writeComposer.mock.lastCall?.[0];
    const writeId = request?.correlation_id;
    assert(writeId);
    await act(() => {
      connection.onControlMessage(draftUpdatedMessage(tid, 1, "A", writeId));
      connection.onControlMessage({
        type: "task_write_result",
        tid,
        correlation_id: writeId,
      });
    });
    connection.writeComposer.mockClear();
    takeCounts();
    const sameTitle = await type("A\nB");
    const changedTitle = await type("AB\nB");
    expect(connection.writeComposer).not.toHaveBeenCalled();
    const composerCounts = {
      ...idlePaneCounts,
      DraftSessionHost: 1,
      DraftSessionView: 1,
      SystemBanner: 1,
    };
    expect({ beforeCreate, sameTitle, changedTitle }).toEqual({
      beforeCreate: composerCounts,
      sameTitle: composerCounts,
      changedTitle: {
        ...composerCounts,
        SidebarItem: 1,
        DocumentTitleSync: 1,
      },
    });
  } finally {
    vi.useRealTimers();
  }
});

async function mountTranscript(
  lastAnswer: string,
  backgroundProjectName?: string,
  importableTarget = false,
  {
    tasks,
    ask = true,
    streamLastAnswer = false,
    historyWindowStart = 0,
  }: {
    tasks?: TaskListEntry[];
    ask?: boolean;
    streamLastAnswer?: boolean;
    historyWindowStart?: number;
  } = {},
) {
  const app = await mountProjectTask(
    tid,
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
            importableTarget && id === backgroundTid ? "importable" : "active",
        }),
      ),
    backgroundProjectName,
  );
  const { flushPublication } = app;
  const historyLength = streamLastAnswer ? 38 : 40;
  expect(connection.requestHistory.mock.calls.map(([id]) => id)).toEqual([tid]);
  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_history_start",
      outline: [],
      tid,
      total: historyLength,
      window_start: historyWindowStart,
      history_length: historyLength + historyWindowStart,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
    for (let i = 0; i < 10; i++) {
      const user = `user-${i}`;
      const assistant = `assistant-${i}`;
      deliver(
        tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: user,
          uuid: user,
          content: [{ type: "text", text: `Question ${i}` }],
        },
        historyWindowStart + 4 * i,
      );
      deliver(
        tid,
        {
          type: "item/started",
          item_type: "text",
          item_id: assistant,
          text: i === 9 ? lastAnswer : `Answer ${i}`,
        },
        historyWindowStart + 4 * i + 1,
      );
      if (streamLastAnswer && i === 9) break;
      deliver(
        tid,
        {
          type: "item/completed",
          item_id: assistant,
        },
        historyWindowStart + 4 * i + 2,
      );
      deliver(tid, { type: "turn/stop" }, historyWindowStart + 4 * i + 3);
    }
    connection.onControlMessage({ type: "task_history_end", tid });
    if (!importableTarget) {
      deliver(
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
      draft: {
        answers: [{ selectedOptions: [], other: false, customText: "" }],
        comment: "",
      },
      questions: [
        {
          multiSelect: false,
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
  "isolates AskUser draft keystrokes in the real App (mount %i)",
  async () => {
    const { root, takeCounts } = await mountTranscript(
      "See [follow-up](/task/43).",
    );

    expect(root.querySelectorAll(".sidebar-item[data-tid]")).toHaveLength(3);
    expect(root.querySelectorAll(".message-list .user-message")).toHaveLength(
      10,
    );
    expect(
      root.querySelector(
        '.message-list a.task-link[data-markdown-destination="/task/43"]',
      ),
    ).not.toBeNull();
    const setup = takeCounts();
    expect(setup).toMatchObject({ MessageView: 20, rowBuilds: 20 });

    for (const component of [
      "AppContent",
      "Sidebar",
      "SidebarItem",
      "TaskLink",
      "SessionViewInner",
      "TranscriptHost",
      "ComposerArea",
      "AskUserFormHost",
      "AskUserForm",
    ] as const) {
      expect(setup[component], component).toBeGreaterThan(0);
    }

    const other = root.querySelector<HTMLButtonElement>(
      ".ask-user-form button.other",
    )!;
    expect(other.textContent.trim()).toBe("Other");
    await act(() => {
      other.click();
    });
    expect(connection.setAskUserDraft).toHaveBeenLastCalledWith(
      tid,
      "ask",
      {
        answers: [{ selectedOptions: [], other: true, customText: "" }],
        comment: "",
      },
      expect.any(String),
    );
    takeCounts();

    for (const value of ["a", "ab", "abc"]) {
      const textarea =
        root.querySelector<HTMLTextAreaElement>(".ask-custom-input")!;
      const checkPublication = expectSingleDraftPublication();
      await act(() => {
        textarea.value = value;
        textarea.dispatchEvent(new Event("input", { bubbles: true }));
      });
      expect(textarea.value).toBe(value);
      expect(
        store.getByTid(tid)?.pendingAskUser?.draft.answers[0]?.customText,
      ).toBe(value);
      checkPublication();
      expect(takeCounts(), `typing "${value}"`).toEqual({
        ...idlePaneCounts,
        AskUserFormHost: 1,
        AskUserForm: 1,
      });
    }
  },
);

it("requests initial history when the task on the current URL first arrives", async () => {
  const { flushPublication } = await mountProjectTask(tid, []);
  expect(location.pathname).toBe(`/source/project/task/${tid}`);
  expect(store.getByTid(tid)).toBeUndefined();
  expect(connection.requestHistory).not.toHaveBeenCalled();

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: taskEntry(tid),
    });
  });

  expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
    tid,
    "",
    100,
    0,
  );
});

it("canonicalizes the active task URL when its published project changes", async () => {
  const { flushPublication, takeCounts } = await mountProjectTask(
    tid,
    [taskEntry(tid)],
    "background",
  );
  expect(location.pathname).toBe(`/source/project/task/${tid}`);
  expect(connection.requestHistory.mock.calls.map(([id]) => id)).toEqual([tid]);
  const panes = store.index("panes");
  expect(takeCounts().AppContent).toBeGreaterThan(0);

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: taskEntry(tid, { project_path: backgroundProjectPath }),
    });
  });

  expect(store.index("panes")).toBe(panes);
  expect(location.pathname).toBe(`/source/background/task/${tid}`);
  expect(connection.requestHistory).toHaveBeenCalledTimes(1);
});

it("keeps the question event query on a canonical task redirect", async () => {
  const { flushPublication } = await mountAppForRenderCounts(
    `/task/${tid}?qid=42&event=question_received`,
    <App />,
  );
  await flushPublication(() => {
    publishProject([taskEntry(tid)]);
  });
  expect(location.pathname).toBe(`/source/project/task/${tid}`);
  expect(location.search).toBe("?qid=42&event=question_received");
});

it("ignores adoption snapshot changes after the active persisted draft is owned", async () => {
  const draft = taskEntry(tid, {
    status: "pending",
    alive: false,
    draft: "Draft text",
    task_type: "blank",
    entry_point: "entry",
    agent_name: "agent",
  });
  const { root, takeCounts } = await mountProjectTask(tid, [draft]);
  const textarea = root.querySelector<HTMLTextAreaElement>(".input-textarea");
  expect(textarea?.value).toBe("Draft text");
  expect(takeCounts().AppContent).toBeGreaterThan(0);

  const taskStore = store as TaskStore;
  const task = taskStore.getByTid(tid)!;
  // Publish snapshots directly to isolate the adoption subscription from
  // the controlled editor's own handling of server draft observations.
  const renamed = { ...task, title: "Renamed draft" };
  await act(() => {
    taskStore.publish([[task.uuid, renamed]], "always");
  });
  expect(document.title).toBe("Renamed draft — CyDo");
  expect(takeCounts().AppContent).toBe(0);

  await act(() => {
    taskStore.publish(
      [[task.uuid, { ...renamed, serverDraft: "Updated server draft" }]],
      "always",
    );
  });
  expect(store.getByTid(tid)?.serverDraft).toBe("Updated server draft");
  expect(takeCounts().AppContent).toBe(0);
  expect(textarea?.value).toBe("Draft text");
  expect(connection.requestHistory).not.toHaveBeenCalled();
});

it("requests initial history when a peer starts the active adopted draft", async () => {
  const draft = taskEntry(tid, {
    status: "pending",
    alive: false,
    draft: "Draft text",
    task_type: "blank",
    entry_point: "entry",
    agent_name: "agent",
  });
  const { root, flushPublication } = await mountProjectTask(tid, [draft]);
  const editor = root.querySelector<HTMLTextAreaElement>(".input-textarea");
  expect(editor?.value).toBe("Draft text");
  expect(connection.requestHistory).not.toHaveBeenCalled();

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: { ...draft, status: "active", alive: true, draft: "" },
    });
  });
  expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
    tid,
    "",
    100,
    0,
  );
  expect(editor?.isConnected).toBe(false);
});

it("opens the active persisted draft when it becomes eligible", async () => {
  const draft = taskEntry(tid, {
    status: "pending",
    alive: false,
    draft: "Draft text",
    task_type: "blank",
    agent_name: "agent",
  });
  const { root, flushPublication, takeCounts } = await mountProjectTask(tid, [
    draft,
  ]);
  const textarea = () =>
    root.querySelector<HTMLTextAreaElement>(".input-textarea");
  expect(textarea()).toBeNull();
  const panes = store.index("panes");
  expect(takeCounts().AppContent).toBeGreaterThan(0);

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: { ...draft, entry_point: "entry" },
    });
  });

  expect(location.pathname).toBe(`/source/project/task/${tid}`);
  expect(store.index("panes")).toBe(panes);
  expect(textarea()?.value).toBe("Draft text");
  expect(takeCounts().AppContent).toBeGreaterThan(0);
});

it("updates only the last assistant row on a text delta in a ten-turn transcript", async () => {
  const { root, flushPublication, takeCounts, takeTranscriptRenders } =
    await mountTranscript("Streaming", undefined, false, {
      ask: false,
      streamLastAnswer: true,
    });
  const transcript = root.querySelector(".message-list")!;
  expect(transcript.querySelectorAll(".user-message")).toHaveLength(10);
  expect(transcript.textContent).toContain("Streaming");
  expect(takeCounts().MessageView).toBe(20);
  const setup = takeTranscriptRenders();
  expect(setup.listTids).toContain(tid);

  await flushPublication(() => {
    deliver(
      tid,
      {
        type: "item/delta",
        delta_type: "text_delta",
        item_id: "assistant-9",
        content: " visibly",
      },
      38,
    );
  });

  expect(transcript.textContent).toContain("Streaming visibly");
  expect(takeCounts()).toEqual({ ...idlePaneCounts, MessageView: 1 });
  expect(takeTranscriptRenders()).toEqual({
    listTids: [],
    nested: 0,
    rowBuilds: 0,
  });
  expect(setup.rowBuilds).toBe(20);
});

function publishQueuedMessage(tid: number, id: string, text: string) {
  connection.onControlMessage({
    type: "draft_updated",
    tid,
    op: "seal",
    rev: 1,
    text: "",
    outbox: [{ id, text, state: "queued", images: [] }],
  });
}

async function queueCompletionPlaceholder(
  transcript: Element,
  flushPublication: (fn: () => void) => Promise<void>,
) {
  const text = "Queued during completion";
  await flushPublication(() => {
    publishQueuedMessage(tid, "render-isolation-completion-outbox", text);
  });
  expect(transcript.textContent).toContain(text);
}

it("renders the list and only the completed row on item completion", async () => {
  const { root, flushPublication, takeCounts, takeTranscriptRenders } =
    await mountTranscript("Streaming", undefined, false, {
      ask: false,
      streamLastAnswer: true,
    });
  const transcript = root.querySelector(".message-list")!;
  expect(transcript.textContent).toContain("Streaming");
  expect(takeCounts().MessageView).toBe(20);
  expect(takeTranscriptRenders().listTids).toContain(tid);

  await queueCompletionPlaceholder(transcript, flushPublication);
  takeCounts();
  takeTranscriptRenders();

  await flushPublication(() => {
    deliver(
      tid,
      {
        type: "item/completed",
        item_id: "assistant-9",
        text: "Final answer",
      },
      38,
    );
  });

  expect(transcript.textContent).toContain("Final answer");
  expect(takeTranscriptRenders().listTids).toEqual([tid]);
  expect(takeCounts().MessageView).toBe(1);
});

it("isolates sub-agent text renders on delta and completion", async () => {
  const { root, flushPublication, takeCounts, takeTranscriptRenders } =
    await mountTranscript("Answer", undefined, false, { ask: false });
  await flushPublication(() => {
    deliver(
      tid,
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: "agent-call",
        name: "Agent",
      },
      40,
    );
    deliver(
      tid,
      {
        type: "item/completed",
        item_id: "agent-call",
        input: { description: "Review files", prompt: "Review files" },
      },
      41,
    );
    deliver(
      tid,
      {
        type: "item/started",
        item_type: "text",
        item_id: "child-text",
        parent_tool_use_id: "agent-call",
        text: "Child output",
      },
      42,
    );
  });
  const nested = root.querySelector(".sub-agent-messages")!;
  expect(nested.textContent).toContain("Child output");
  const setup = takeTranscriptRenders();
  expect(setup.listTids).toContain(tid);
  takeCounts();

  await flushPublication(() => {
    deliver(
      tid,
      {
        type: "item/delta",
        delta_type: "text_delta",
        item_id: "child-text",
        content: " updated",
      },
      43,
    );
  });

  expect(nested.textContent).toContain("Child output updated");
  expect(takeCounts()).toEqual(idlePaneCounts);
  expect(takeTranscriptRenders()).toEqual({
    listTids: [],
    nested: 1,
    rowBuilds: 0,
  });
  expect(setup.nested).toBeGreaterThan(0);

  await queueCompletionPlaceholder(
    root.querySelector(".message-list")!,
    flushPublication,
  );
  takeCounts();
  takeTranscriptRenders();

  await flushPublication(() => {
    deliver(
      tid,
      {
        type: "item/completed",
        item_id: "child-text",
        text: "Final child output",
      },
      44,
    );
  });

  expect(nested.textContent).toContain("Final child output");
  expect(takeCounts().MessageView).toBe(1);
  const completion = takeTranscriptRenders();
  expect(completion.listTids).toEqual([tid]);
  expect(completion.nested).toBe(1);
});

it("updates only the owning row when nested completion shares its tool ID with earlier text", async () => {
  const { root, flushPublication, takeTranscriptRenders, takeRowRenders } =
    await mountProjectTask(tid, [taskEntry(tid)]);
  const sharedId = "cc-block-0";
  const childId = "child-text";
  const events: AgnosticEvent[] = [
    {
      type: "item/started",
      item_type: "text",
      item_id: sharedId,
      text: "Earlier answer",
    },
    { type: "item/completed", item_id: sharedId },
    { type: "turn/stop" },
    {
      type: "item/started",
      item_type: "tool_use",
      item_id: sharedId,
      name: "Agent",
    },
    { type: "item/completed", item_id: sharedId },
    {
      type: "item/started",
      item_type: "text",
      item_id: childId,
      parent_tool_use_id: sharedId,
      text: "Child in progress",
    },
  ];
  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_history_start",
      outline: [],
      tid,
      total: events.length,
      window_start: 0,
      history_length: events.length,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
    for (const [seq, event] of events.entries()) {
      deliver(tid, event, seq);
    }
    connection.onControlMessage({ type: "task_history_end", tid });
  });

  const transcript = root.querySelector(".message-list")!;
  expect(transcript.textContent).toContain("Earlier answer");
  expect(
    transcript.querySelector(".sub-agent-messages")?.textContent,
  ).toContain("Child in progress");
  const [earlier, owner] = store
    .getByTid(tid)!
    .messages.filter(
      (message) => message.type === "assistant" && !message.parentToolUseId,
    );
  expect(earlier?.id).not.toBe(owner?.id);
  const setup = takeRowRenders();
  expect(setup.get(earlier!.id)).toBeGreaterThan(0);
  expect(setup.get(owner!.id)).toBeGreaterThan(0);

  await queueCompletionPlaceholder(transcript, flushPublication);
  takeTranscriptRenders();
  takeRowRenders();

  await flushPublication(() => {
    deliver(
      tid,
      {
        type: "item/completed",
        item_id: childId,
        text: "Completed child output",
      },
      events.length,
    );
  });

  expect(
    transcript.querySelector(".sub-agent-messages")?.textContent,
  ).toContain("Completed child output");
  const completion = takeTranscriptRenders();
  expect(completion.listTids).toEqual([tid]);
  expect(completion.nested).toBe(1);
  const rows = takeRowRenders();
  expect(rows.get(earlier!.id) ?? 0).toBe(0);
  expect(rows.get(owner!.id)).toBe(1);
});

it("updates the active task title without rendering AppContent", async () => {
  const { flushPublication, takeCounts } = await mountTranscript("Answer");
  expect(document.title).toBe("Task 42 — CyDo");
  expect(takeCounts().AppContent).toBeGreaterThan(0);

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: taskEntry(tid, { title: "Renamed active task" }),
    });
  });

  expect(document.title).toBe("Renamed active task — CyDo");
  expect(takeCounts().AppContent).toBe(0);
});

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
          task: taskListEntry({
            capabilities: testTaskCapabilities,
            tid: id,
            title: `Task ${id}`,
            workspace: isDestination ? "source" : "",
            project_path: isDestination ? backgroundProjectPath : projectPath,
            driver: "claude",
            child_count: 0,
            alive: false,
            resumable: false,
            browse_only: false,
            input_state: "stopped" as const,
            agent_bound: false,
            isProcessing: false,
            status: isDestination ? "completed" : "importable",
          }),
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
      <TaskRoutesContext.Provider
        value={{ getTaskHref, taskTypes: [], taskTypesFor: () => [] }}
      >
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
      rev: 1,
      op: "set",
      text: "",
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

it("updates only suggestion chips when composer eligibility changes", async () => {
  const { takeTranscriptRenders, takeRowRenders, takeChipRenders } =
    observeTranscriptRenders();
  const { root, takeCounts } = await mountTranscript(
    "Try <suggestion>run the tests</suggestion>.",
    undefined,
    false,
    { ask: false },
  );
  expect(takeChipRenders()).toBeGreaterThan(0);
  takeTranscriptRenders();
  takeRowRenders();
  takeCounts();

  const textarea = root.querySelector<HTMLTextAreaElement>(".input-textarea")!;
  const chip = root.querySelector(".suggestion-chip")!;
  expect(chip.getAttribute("aria-disabled")).toBe("false");

  for (const [draft, disabled, renders] of [
    ["one", "true", 1],
    ["one more", "true", 0],
    ["", "false", 1],
  ] as const) {
    await act(() => {
      textarea.value = draft;
      textarea.dispatchEvent(new Event("input", { bubbles: true }));
    });
    expect(chip.getAttribute("aria-disabled")).toBe(disabled);
    expect(takeChipRenders()).toBe(renders);
    expect(takeTranscriptRenders()).toEqual({
      listTids: [],
      rowBuilds: 0,
      nested: 0,
    });
    expect(takeRowRenders().size).toBe(0);
    expect(takeCounts()).toMatchObject({
      SessionViewInner: 0,
      TranscriptHost: 0,
    });
  }
});

it("seals a suggestion while older history is replaying", async () => {
  const { root, flushPublication } = await mountTranscript(
    "Try <suggestion>run the tests</suggestion>.",
    undefined,
    false,
    { ask: false, historyWindowStart: 4 },
  );
  const chip = root.querySelector<HTMLElement>(".suggestion-chip")!;
  expect(chip.getAttribute("aria-disabled")).toBe("false");
  const loadMore = Array.from(root.querySelectorAll("button")).find(
    (button) => button.textContent === "Load more",
  )!;
  await act(() => {
    loadMore.click();
  });
  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_history_start",
      epoch: "test-epoch",
      generation: 1,
      outline: [],
      tid,
      total: 44,
      window_start: 0,
      history_length: 44,
      user_before_window: false,
    });
  });

  await act(() => {
    chip.click();
  });
  // Replay still owns transcript publication, while current task eligibility
  // is already visible to the chip.
  expect(store.getByTid(tid)?.isProcessing).toBe(false);
  expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
    expect.objectContaining({
      type: "seal_draft",
      text: "run the tests",
      image_ids: [],
    }),
  );
});

it.each(["navigation", "disconnect"] as const)(
  "rejects a stale suggestion activation before a render after %s",
  async (change) => {
    const { root } = await mountTranscript(
      "Try <suggestion>run the tests</suggestion>.",
      undefined,
      false,
      { ask: false },
    );
    const chip = root.querySelector<HTMLElement>(".suggestion-chip")!;
    expect(chip.getAttribute("aria-disabled")).toBe("false");
    await act(() => {
      if (change === "navigation")
        window.history.replaceState(
          null,
          "",
          `/source/project/task/${backgroundTid}`,
        );
      else connection.onStatusChange("disconnected");
      expect(chip.getAttribute("aria-disabled")).toBe("false");
      chip.click();
    });
    expect(connection.writeComposer).not.toHaveBeenCalled();
  },
);

it("renders only the renamed sidebar row and its two transcript links", async () => {
  const tree = vi.mocked(buildTree);
  tree.mockClear();
  const { root, flushPublication, takeCounts } = await mountTranscript(
    "See [first](/task/43), [second](/task/43), and [unrelated](/task/44).",
  );
  const row = root.querySelector(`.sidebar-item[data-tid="${backgroundTid}"]`)!;
  expect(row.textContent).toContain(`Task ${backgroundTid}`);
  const linkTitles = () =>
    Array.from(root.querySelectorAll(".message-list .task-link"), (link) =>
      link.getAttribute("title"),
    );
  expect(linkTitles()).toEqual(["Task 43", "Task 43", "Task 44"]);
  const attention = store.index("attention");
  const setup = takeCounts();
  expect(setup.AppContent).toBeGreaterThan(0);
  expect(setup.TaskLink).toBe(3);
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
  expect(linkTitles()).toEqual(["Renamed", "Renamed", "Task 44"]);
  expect(store.index("attention")).toBe(attention);
  expect(takeCounts()).toEqual({
    ...idlePaneCounts,
    SidebarItem: 1,
    TaskLink: 2,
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
        taskEntry(51, {
          alive: false,
          status: "importable",
          import_workspaces: ["source"],
        }),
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
  expect(takeCounts()).toMatchObject({
    AppContent: 0,
    Sidebar: 1,
    MessageView: 0,
  });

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

it("skips all renders and row projections for a body delta to an unsubscribed task", async () => {
  const { root, flushPublication, takeCounts } = await mountTranscript(
    "See [another task](/task/44).",
    "background",
  );
  expect(
    root.querySelector(`.sidebar-item[data-tid="${backgroundTid}"]`),
  ).toBeNull();
  expect(root.querySelector(`div[data-tid="${backgroundTid}"]`)).toBeNull();
  expect(
    root.querySelector('.task-link[data-markdown-destination="/task/43"]'),
  ).toBeNull();
  expect(connection.requestHistory.mock.calls.map(([id]) => id)).toEqual([tid]);
  const setup = takeCounts();
  expect(setup.AppContent).toBeGreaterThan(0);
  expect(setup.SidebarItem).toBeGreaterThan(0);
  expect(setup.TaskLink).toBeGreaterThan(0);
  expect(setup.rowBuilds).toBe(20);

  assert(store instanceof TaskStore);
  const evaluations = store.projectionEvaluations!;
  const linkEvaluations = evaluations.get(linkView.name)!;
  const rowEvaluations = evaluations.get(sidebarRow.name)!;
  expect(linkEvaluations).toBeGreaterThan(0);
  expect(rowEvaluations).toBeGreaterThan(0);
  const backgroundText = () =>
    Array.from(store.getByTid(backgroundTid)!.blocks.values()).find(
      (block) => block.itemId === "background-answer",
    )?.text;
  expect(backgroundText()).toBe("Streaming");
  const snapshots = indexNames.map((name) => store.index(name));

  const renderHook = vi.spyOn(
    options as { __r: (vnode: VNode) => void },
    "__r",
  );
  try {
    await flushPublication(streamBackgroundDelta);
    expect(backgroundText()).toBe("Streaming quietly");
    expect(renderHook.mock.calls).toHaveLength(0);
  } finally {
    renderHook.mockRestore();
  }

  indexNames.forEach((name, i) => {
    expect(store.index(name), name).toBe(snapshots[i]);
  });
  expect(evaluations.get(linkView.name)).toBe(linkEvaluations);
  expect(evaluations.get(sidebarRow.name)).toBe(rowEvaluations);
  expect(takeCounts()).toEqual(idlePaneCounts);
});

it("isolates transcript rows when opening the conversation overview and streaming into another task", async () => {
  const { root, flushPublication, takeCounts } =
    await mountTranscript("Final answer");
  const toggle = root.querySelector<HTMLButtonElement>(
    'button[aria-label="Conversation overview"]',
  )!;
  const outline = () => root.querySelector(".conversation-overview");

  expect(outline()).toBeNull();
  expect(takeCounts()).toMatchObject({ MessageView: 20, rowBuilds: 20 });

  await act(() => {
    toggle.click();
  });
  expect(toggle.getAttribute("aria-pressed")).toBe("true");
  expect(outline()?.textContent).toContain("Question 9");
  expect(takeCounts()).toMatchObject({
    TranscriptHost: 0,
    MessageView: 0,
    rowBuilds: 0,
  });

  await flushPublication(streamBackgroundDelta);
  expect(
    [...store.getByTid(backgroundTid)!.blocks.values()].find(
      (block) => block.itemId === "background-answer",
    )?.text,
  ).toBe("Streaming quietly");
  expect(outline()?.textContent).toContain("Question 9");
  expect(takeCounts()).toMatchObject({
    AppContent: 0,
    TranscriptHost: 0,
    MessageView: 0,
    rowBuilds: 0,
  });
});

it("skips Sidebar renders for usage updates to an unselected agent", async () => {
  const { root, flushPublication, takeCounts } = await mountTranscript(
    "Answer",
    undefined,
    false,
    {
      tasks: [
        taskEntry(tid, { usage_agent: "work" }),
        taskEntry(backgroundTid, {
          usage_agent: "personal",
          isProcessing: true,
        }),
      ],
    },
  );
  expect(takeCounts().Sidebar).toBeGreaterThan(0);

  const publishUsage = (agent: string, utilization: number) => {
    connection.onControlMessage({
      type: "agent_usage",
      agent,
      updated_at: 1,
      rows: [
        {
          id: "five_hour",
          label: "5h",
          period_seconds: 18_000,
          observed_at: 1,
          measure: { kind: "percent", utilization },
        },
      ],
    });
  };
  const usage = () =>
    root.querySelector(".sidebar .account-usage-value")?.textContent;
  await flushPublication(() => {
    publishUsage("work", 42);
  });
  expect(usage()).toBe("42%");
  takeCounts();

  await flushPublication(() => {
    publishUsage("personal", 71);
  });
  expect(usage()).toBe("42%");
  expect(takeCounts().Sidebar).toBe(0);
});

it("renders only the permission form and its host on a deny-reason keystroke", async () => {
  const { root, flushPublication, takeCounts } = await mountTranscript(
    "See [follow-up](/task/43).",
    undefined,
    false,
    { ask: false },
  );
  await flushPublication(() => {
    connection.onControlMessage({
      type: "permission_prompt",
      tid,
      tool_use_id: "permission",
      allow_for_session: false,
      deny_reason: true,
      tool_name: "Bash",
      name: "Bash",
      input: { command: "pwd" },
      draft: { reasonOpen: true, reason: "" },
    });
  });
  const textarea = root.querySelector<HTMLTextAreaElement>(
    ".permission-deny-reason",
  )!;
  expect(textarea.value).toBe("");
  const setup = takeCounts();

  for (const component of [
    "AppContent",
    "Sidebar",
    "SidebarItem",
    "TaskLink",
    "SessionViewInner",
    "TranscriptHost",
    "ComposerArea",
    "PermissionPromptFormHost",
    "PermissionPromptForm",
    "rowBuilds",
  ] as const) {
    expect(setup[component], component).toBeGreaterThan(0);
  }

  for (const value of ["n", "no", "no!"]) {
    const checkPublication = expectSingleDraftPublication();
    await act(() => {
      textarea.value = value;
      textarea.dispatchEvent(new Event("input", { bubbles: true }));
    });

    expect(textarea.value).toBe(value);
    expect(store.getByTid(tid)?.pendingPermission?.draft).toEqual({
      reasonOpen: true,
      reason: value,
    });
    checkPublication();
    expect(takeCounts(), `typing "${value}"`).toEqual({
      ...idlePaneCounts,
      PermissionPromptFormHost: 1,
      PermissionPromptForm: 1,
    });
  }
});

it("keeps chips draggable across an AskUserQuestion and refocuses the restored composer", async () => {
  const payload = "run `tests`";
  const { root, flushPublication, takeCounts } = await mountTranscript(
    `Try <suggestion>${payload}</suggestion>.`,
    undefined,
    false,
    { ask: false },
  );
  const chip = root.querySelector<HTMLElement>(".suggestion-chip")!;
  expect(chip.getAttribute("aria-disabled")).toBe("false");
  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: taskEntry(tid, { isProcessing: true }),
    });
    connection.onControlMessage({
      type: "ask_user_question",
      tid,
      tool_use_id: "ask",
      draft: {
        answers: [{ selectedOptions: [], other: false, customText: "" }],
        comment: "",
      },
      questions: [
        {
          multiSelect: false,
          header: "Scope",
          question: "Which files?",
          options: [{ label: "All", description: "Review every file" }],
        },
      ],
    });
  });
  expect(root.querySelector(".input-textarea")).toBeNull();
  expect(root.querySelector(".suggestion-chip")).toBe(chip);
  expect(chip.getAttribute("aria-disabled")).toBe("true");
  expect(chip.draggable).toBe(true);
  const transfer = { setData: vi.fn(), effectAllowed: "uninitialized" };
  chip.dispatchEvent(
    Object.assign(new Event("dragstart", { bubbles: true }), {
      dataTransfer: transfer,
    }),
  );
  expect(transfer.setData).toHaveBeenCalledExactlyOnceWith(
    "text/plain",
    payload,
  );
  expect(transfer.effectAllowed).toBe("copy");

  const setup = takeCounts();
  await act(() => {
    root
      .querySelector<HTMLButtonElement>(".ask-user-form button.other")!
      .click();
  });
  const custom = root.querySelector<HTMLTextAreaElement>(".ask-custom-input")!;
  expect(document.activeElement).toBe(custom);
  await act(() => {
    custom.value = "Only changed files";
    custom.dispatchEvent(new Event("input", { bubbles: true }));
  });
  takeCounts();

  const submit = root.querySelector<HTMLButtonElement>(".ask-submit-btn")!;
  expect(submit.disabled).toBe(false);
  await act(() => {
    submit.click();
  });

  expect(connection.sendAskUserResponse).toHaveBeenCalledExactlyOnceWith(
    tid,
    "ask",
    JSON.stringify({
      answers: [{ selectedOptions: [], customText: "Only changed files" }],
    }),
    expect.any(String) as unknown,
  );
  expect(submit.textContent).toBe("Sending…");
  expect(submit.disabled).toBe(true);
  expect(takeCounts()).toMatchObject({
    AskUserFormHost: 1,
    SessionViewInner: 0,
  });

  await flushPublication(() => {
    connection.onControlMessage({
      type: "ask_user_question",
      tid,
      tool_use_id: null,
    });
  });
  const correlation_id = connection.sendAskUserResponse.mock.calls[0]![3];
  await act(() => {
    connection.onControlMessage({
      type: "task_write_result",
      tid,
      correlation_id,
    });
  });
  expect(root.querySelector(".ask-user-form")).toBeNull();
  const textarea = root.querySelector<HTMLTextAreaElement>(".input-textarea");
  expect(textarea).not.toBeNull();
  expect(document.activeElement).toBe(textarea);
  expect(takeCounts()).toMatchObject({ SessionViewInner: 0, ComposerArea: 1 });
  expect(setup.SessionViewInner).toBeGreaterThan(0);
  expect(setup.ComposerArea).toBeGreaterThan(0);
  expect(setup.AskUserFormHost).toBeGreaterThan(0);
  expect(root.querySelector(".suggestion-chip")).toBe(chip);
  expect(chip.getAttribute("aria-disabled")).toBe("true");

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: taskEntry(tid, { isProcessing: false }),
    });
  });
  expect(root.querySelector(".suggestion-chip")).toBe(chip);
  expect(chip.getAttribute("aria-disabled")).toBe("false");
});

async function mountTwoTranscripts() {
  const app = await mountTranscript("Active answer", undefined, false, {
    ask: false,
  });
  const { root, flushPublication } = app;
  const openTask = (id: number) =>
    act(() => {
      root
        .querySelector<HTMLElement>(`.sidebar-item[data-tid="${id}"]`)!
        .click();
    });
  const pane = (id: number) =>
    root.querySelector<HTMLDivElement>(`div[data-tid="${id}"]`)!;
  await openTask(backgroundTid);
  expect(connection.requestHistory.mock.calls.map(([id]) => id)).toEqual([
    tid,
    backgroundTid,
  ]);
  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_history_start",
      outline: [],
      tid: backgroundTid,
      total: 1,
      window_start: 0,
      history_length: 1,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
    deliver(
      backgroundTid,
      {
        type: "item/started",
        item_type: "text",
        item_id: "background-answer",
        text: "Streaming",
      },
      0,
    );
    connection.onControlMessage({
      type: "task_history_end",
      tid: backgroundTid,
    });
  });
  const hidden = pane(backgroundTid);
  expect(hidden.style.display).toBe("contents");
  expect(hidden.querySelector(".message-list")?.textContent).toContain(
    "Streaming",
  );
  await openTask(tid);
  expect(pane(backgroundTid)).toBe(hidden);
  expect(hidden.style.display).toBe("none");
  const active = pane(tid);
  expect(active.style.display).toBe("contents");
  const activeList = active.querySelector(".message-list")!;
  expect(activeList.textContent).toContain("Active answer");
  return { ...app, active, activeList, hidden };
}

it("renders only the changed row in a hidden mounted transcript", async () => {
  const {
    active,
    activeList,
    hidden,
    flushPublication,
    takeCounts,
    takeTranscriptRenders,
  } = await mountTwoTranscripts();
  expect(takeTranscriptRenders().listTids).toEqual(
    expect.arrayContaining([tid, backgroundTid]),
  );
  const setup = takeCounts();

  await flushPublication(streamBackgroundDelta);

  expect(hidden.querySelector(".message-list")?.textContent).toContain(
    "Streaming quietly",
  );
  expect(active.querySelector(".message-list")).toBe(activeList);
  expect(activeList.textContent).toContain("Active answer");
  expect(takeCounts()).toEqual({ ...idlePaneCounts, MessageView: 1 });
  expect(takeTranscriptRenders()).toEqual({
    listTids: [],
    nested: 0,
    rowBuilds: 0,
  });
  for (const component of [
    "SessionViewInner",
    "TranscriptHost",
    "ComposerArea",
    "MessageView",
    "rowBuilds",
  ] as const) {
    expect(setup[component], component).toBeGreaterThan(0);
  }
});

it("renders only the affected task's list for an outbox-only change", async () => {
  const {
    activeList,
    hidden,
    flushPublication,
    takeCounts,
    takeTranscriptRenders,
  } = await mountTwoTranscripts();
  const backgroundList = hidden.querySelector(".message-list")!;
  expect(takeTranscriptRenders().listTids).toEqual(
    expect.arrayContaining([tid, backgroundTid]),
  );
  const content = "Queued transcript message";
  const background = "Queued background message";
  expect(activeList.textContent).not.toContain(content);

  await flushPublication(() => {
    publishQueuedMessage(backgroundTid, "background-outbox", background);
  });
  expect(backgroundList.textContent).toContain(background);
  takeCounts();
  takeTranscriptRenders();

  await flushPublication(() => {
    publishQueuedMessage(tid, "active-outbox", content);
  });
  expect(activeList.textContent).toContain(content);
  expect(backgroundList.textContent).toContain(background);
  expect(backgroundList.textContent).not.toContain(content);
  expect(takeTranscriptRenders().listTids).toEqual([tid]);
});

it("updates the draft creator when the draft's keyed snapshot changes", async () => {
  const draft = taskEntry(tid, {
    status: "pending",
    alive: false,
    draft: "Draft text",
    task_type: "blank",
    entry_point: "entry",
    agent_name: "agent",
    creator_tid: backgroundTid,
  });
  const { root, flushPublication, takeCounts } = await mountProjectTask(tid, [
    draft,
    taskEntry(backgroundTid),
    taskEntry(44),
  ]);
  const creatorLink = () =>
    root.querySelector('[data-testid="banner-created-by"]');
  expect(
    root.querySelector<HTMLTextAreaElement>(".input-textarea")?.value,
  ).toBe("Draft text");
  await act(() => {
    root.querySelector<HTMLButtonElement>(".task-bar-panel-toggle")!.click();
  });
  expect(
    root.querySelectorAll('[data-testid="banner-created-by"]'),
  ).toHaveLength(1);
  expect(creatorLink()?.textContent).toContain(`Task ${backgroundTid}`);
  expect(takeCounts().DraftSessionView).toBeGreaterThan(0);

  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: { ...draft, creator_tid: 44 },
    });
  });

  expect(
    root.querySelectorAll('[data-testid="banner-created-by"]'),
  ).toHaveLength(1);
  expect(creatorLink()?.textContent).toContain("Task 44");
  expect(takeCounts()).toMatchObject({
    ...idlePaneCounts,
    AppContent: 1,
    DraftSessionHost: 1,
    DraftSessionView: 1,
    SystemBanner: 1,
    TaskLink: 1,
  });
});

it("canonicalizes an ownership change even when route fields contain delimiters", async () => {
  const alternateWorkspace = "source|/source";
  const oldPath = "/other";
  const newPath = "/source|/other";
  const { flushPublication } = await mountProjectTask(tid, []);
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
            { name: "other", path: newPath, virtual: false, exists: true },
          ],
        },
        {
          name: alternateWorkspace,
          projects: [],
          default_agent: "",
          default_task_type: "",
          discovery: "ready",
        },
      ],
    });
    connection.onControlMessage({
      type: "task_updated",
      task: taskEntry(tid, {
        workspace: alternateWorkspace,
        project_path: oldPath,
      }),
    });
  });
  expect(location.pathname).toBe(`/source/project/task/${tid}`);
  const previous = store.getByTid(tid)!;
  expect(previous.workspace).toBe(alternateWorkspace);
  expect(previous.projectPath).toBe(oldPath);
  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_updated",
      task: taskEntry(tid, { project_path: newPath }),
    });
  });
  const updated = store.getByTid(tid)!;
  expect(updated.uuid).toBe(previous.uuid);
  expect(updated.workspace).toBe("source");
  expect(updated.projectPath).toBe(newPath);
  expect(location.pathname).toBe(`/source/other/task/${tid}`);
});

it("leaves an owner row idle when a later top-level row completes", async () => {
  const { root, flushPublication, takeTranscriptRenders, takeRowRenders } =
    await mountProjectTask(tid, [taskEntry(tid)]);
  const events: AgnosticEvent[] = [
    {
      type: "item/started",
      item_type: "tool_use",
      item_id: "agent",
      name: "Agent",
    },
    { type: "item/completed", item_id: "agent" },
    {
      type: "item/started",
      item_type: "text",
      item_id: "child",
      parent_tool_use_id: "agent",
      text: "Completed child output",
    },
    { type: "item/completed", item_id: "child" },
    { type: "turn/stop" },
    {
      type: "item/started",
      item_type: "text",
      item_id: "later",
      text: "Later answer",
    },
  ];
  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_history_start",
      outline: [],
      tid,
      total: events.length,
      window_start: 0,
      history_length: events.length,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
    for (const [seq, event] of events.entries()) {
      deliver(tid, event, seq);
    }
    connection.onControlMessage({ type: "task_history_end", tid });
  });

  const transcript = root.querySelector(".message-list")!;
  expect(
    transcript.querySelector(".sub-agent-messages")?.textContent,
  ).toContain("Completed child output");
  expect(transcript.textContent).toContain("Later answer");
  const [owner, later] = store
    .getByTid(tid)!
    .messages.filter(
      (message) => message.type === "assistant" && !message.parentToolUseId,
    );
  const setup = takeRowRenders();
  expect(setup.get(owner!.id)).toBeGreaterThan(0);
  expect(setup.get(later!.id)).toBeGreaterThan(0);
  takeTranscriptRenders();

  await flushPublication(() => {
    deliver(
      tid,
      { type: "item/completed", item_id: "later", text: "Final answer" },
      events.length,
    );
  });

  expect(transcript.textContent).toContain("Final answer");
  const completion = takeTranscriptRenders();
  expect(completion.listTids).toEqual([tid]);
  expect(completion.nested).toBe(0);
  const rows = takeRowRenders();
  expect(rows.get(owner!.id) ?? 0).toBe(0);
  expect(rows.get(later!.id)).toBe(1);
});

const defaultUnrenderAfter = 5 * 60 * 1000;
const defaultIdleDelay = 2000;
const paneTaskIds = [tid, backgroundTid, 44, 45, 46, 47];

async function mountPaneCapApp({ editable = false, taskCount = 5 } = {}) {
  vi.useFakeTimers({
    toFake: ["Date", "performance", "setTimeout", "clearTimeout"],
  });
  const originalRequestIdle = globalThis.requestIdleCallback;
  const originalCancelIdle = globalThis.cancelIdleCallback;
  const pendingIdle = new Map<number, IdleRequestCallback>();
  let idleId = 0;
  vi.stubGlobal(
    "requestIdleCallback",
    (callback: IdleRequestCallback, options?: IdleRequestOptions) => {
      expect(options?.timeout).toBeUndefined();
      pendingIdle.set(++idleId, callback);
      return idleId;
    },
  );
  vi.stubGlobal("cancelIdleCallback", (id: number) => pendingIdle.delete(id));
  onTestFinished(() => {
    vi.stubGlobal("requestIdleCallback", originalRequestIdle);
    vi.stubGlobal("cancelIdleCallback", originalCancelIdle);
    vi.useRealTimers();
  });

  const ids = paneTaskIds.slice(0, taskCount);
  const app = await mountProjectTask(
    tid,
    ids.map((id) =>
      taskEntry(
        id,
        editable && id === tid ? { alive: false, status: "completed" } : {},
      ),
    ),
  );
  const { root, flushPublication } = app;
  const pane = (id: number) =>
    root.querySelector<HTMLDivElement>(`div[data-tid="${id}"]`);
  const list = (id: number) =>
    pane(id)?.querySelector<HTMLElement>(".message-list");
  const expectMounted = (...expected: number[]) => {
    expect(ids.filter((id) => pane(id) !== null)).toEqual(expected);
  };
  const openTask = (id: number) =>
    act(() => {
      root
        .querySelector<HTMLElement>(`.sidebar-item[data-tid="${id}"]`)!
        .click();
    });
  const loadHistory = (id: number) =>
    flushPublication(() => {
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid: id,
        total: 1,
        window_start: 0,
        history_length: 1,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
      const event: AgnosticEvent =
        editable && id === tid
          ? {
              type: "item/started",
              item_type: "user_message",
              item_id: "original",
              uuid: "original",
              content: [{ type: "text", text: "Original message" }],
            }
          : {
              type: "item/started",
              item_type: "text",
              item_id: "answer",
              text: `Answer for ${id}`,
            };
      deliver(id, event, 0);
      connection.onControlMessage({ type: "task_history_end", tid: id });
      if (editable && id === tid) {
        connection.onControlMessage({
          type: "history_operations",
          tid: id,
          history_operations: { fork: {}, undo: {}, edit_message: true },
        });
      }
    });
  const visitLoadedTask = async (id: number) => {
    await openTask(id);
    await loadHistory(id);
    expect(pane(id)?.style.display).toBe("contents");
    expect(list(id)?.textContent).toContain(`Answer for ${id}`);
  };
  const visitOtherTasks = async () => {
    for (const id of ids.slice(1)) await visitLoadedTask(id);
  };
  const advance = (ms: number) =>
    act(() => {
      vi.advanceTimersByTime(ms);
    });
  const runIdle = async () => {
    const next = pendingIdle.entries().next().value;
    assert(next, "expected a pending browser idle callback");
    const [id, callback] = next;
    pendingIdle.delete(id);
    await act(() => {
      callback({ didTimeout: false, timeRemaining: () => 50 });
    });
  };
  const scroll = (id: number, scrollTop: number) =>
    act(() => {
      const element = list(id)!;
      element.scrollTop = scrollTop;
      element.dispatchEvent(new Event("scroll"));
    });
  const revisitEvicted = async (id: number) => {
    await openTask(id);
    expect(root.querySelector(".session-loading")?.textContent).toContain(
      "Loading session",
    );
    expect(list(id)).toBeNull();
    await app.stepFrame();
    expect(list(id)).toBeNull();
    await advance(0);
    expect(pane(id)?.style.display).toBe("contents");
    expect(list(id)).not.toBeNull();
  };

  await loadHistory(tid);
  expect(pane(tid)?.style.display).toBe("contents");
  return {
    ...app,
    pane,
    list,
    expectMounted,
    openTask,
    visitLoadedTask,
    visitOtherTasks,
    advance,
    runIdle,
    pendingIdle,
    scroll,
    revisitEvicted,
  };
}

it("waits for the grace period and evicts one pane per idle callback down to four", async () => {
  const {
    advance,
    expectMounted,
    pendingIdle,
    pane,
    runIdle,
    visitOtherTasks,
  } = await mountPaneCapApp({ taskCount: 6 });
  await visitOtherTasks();

  await advance(defaultUnrenderAfter - 1);
  if (pendingIdle.size) await runIdle();
  expectMounted(...paneTaskIds);

  await advance(1);
  expectMounted(...paneTaskIds);
  await runIdle();
  expectMounted(...paneTaskIds.slice(1));
  expect(pane(47)?.style.display).toBe("contents");
  await runIdle();
  expectMounted(...paneTaskIds.slice(2));
  expect(pane(47)?.style.display).toBe("contents");
  expect(pendingIdle.size).toBe(0);
});

it.each([
  { unrenderAfter: 1500, idleDelay: 500, evictionAt: 1500 },
  { unrenderAfter: 1000, idleDelay: 1000, evictionAt: 1750 },
])(
  "reschedules mounted panes with $unrenderAfter ms before unrendering and a $idleDelay ms idle delay",
  async ({ unrenderAfter, idleDelay, evictionAt }) => {
    const {
      advance,
      expectMounted,
      flushPublication,
      pane,
      pendingIdle,
      runIdle,
      visitLoadedTask,
    } = await mountPaneCapApp({ taskCount: 2 });
    await visitLoadedTask(backgroundTid);
    await advance(750);
    await act(() => {
      pane(backgroundTid)!.dispatchEvent(new Event("input"));
    });
    await advance(250);

    await flushPublication(() => {
      publishServerStatus({
        performance: {
          rendered_tasks: {
            target: 1,
            unrender_after_ms: unrenderAfter,
            idle_delay_ms: idleDelay,
          },
        },
      });
    });
    // The visit was at t=0 and the input was at t=750, before the reload.
    await advance(evictionAt - 1000 - 1);
    if (pendingIdle.size) await runIdle();
    expectMounted(tid, backgroundTid);

    await advance(1);
    await runIdle();
    expectMounted(backgroundTid);
  },
);

it("keeps a warm revisit mounted and evicts the least recently visited pane", async () => {
  const {
    advance,
    expectMounted,
    openTask,
    pane,
    runIdle,
    visitLoadedTask,
    list,
  } = await mountPaneCapApp();
  const firstPane = pane(tid);
  const firstList = list(tid);
  for (const id of [backgroundTid, 44, 45]) await visitLoadedTask(id);
  await openTask(tid);
  expect(pane(tid)).toBe(firstPane);
  expect(list(tid)).toBe(firstList);
  await visitLoadedTask(46);

  await advance(defaultUnrenderAfter);
  await runIdle();
  expectMounted(tid, 44, 45, 46);
});

it("gives a warm pane a fresh grace period when revisited", async () => {
  const {
    advance,
    expectMounted,
    openTask,
    pendingIdle,
    runIdle,
    scroll,
    visitLoadedTask,
  } = await mountPaneCapApp();
  await advance(1000);
  await visitLoadedTask(backgroundTid);
  await scroll(backgroundTid, -500);
  await openTask(tid);
  for (const id of [44, 45, 46]) await visitLoadedTask(id);

  await advance(defaultUnrenderAfter - 1000);
  if (pendingIdle.size) await runIdle();
  expectMounted(...paneTaskIds.slice(0, 5));
  await advance(1000);
  await runIdle();
  expectMounted(backgroundTid, 44, 45, 46);
});

it("keeps retained panes and the sidebar mounted across a Home round trip", async () => {
  const {
    advance,
    expectMounted,
    list,
    pane,
    pendingIdle,
    root,
    runIdle,
    visitOtherTasks,
  } = await mountPaneCapApp();
  await visitOtherTasks();
  const mountedIds = paneTaskIds.slice(0, 5);
  const lastActiveId = mountedIds.at(-1)!;
  const taskUrl = location.href;
  const panes = mountedIds.map((id) => pane(id)!);
  const lastActivePane = panes.at(-1)!;
  const lastActiveList = list(lastActiveId);
  const sidebar = root.querySelector(".sidebar");
  expect(lastActivePane.style.display).toBe("contents");
  expect(lastActiveList?.textContent).toContain(`Answer for ${lastActiveId}`);
  expect(sidebar).not.toBeNull();

  await advance(defaultUnrenderAfter);
  expect(pendingIdle.size).toBe(1);
  await act(() => {
    // Match pointer navigation, which moves focus to the Home link.
    root.querySelector<HTMLAnchorElement>(".sidebar-back-btn")!.focus();
    history.pushState(null, "", "/");
    window.dispatchEvent(new PopStateEvent("popstate"));
  });
  expect(root.querySelector(".app.welcome-page-container")).not.toBeNull();
  expect(root.querySelector(".app.welcome-page-container > .sidebar")).toBe(
    sidebar,
  );
  expectMounted(...mountedIds);
  for (const element of panes) {
    expect(element.isConnected).toBe(true);
    expect(element.style.display).toBe("none");
    expect(element.contains(document.activeElement)).toBe(false);
  }

  await advance(defaultUnrenderAfter);
  await runIdle();
  expectMounted(...mountedIds.slice(1));
  expect(pendingIdle.size).toBe(0);

  connection.requestHistory.mockClear();
  await act(() => {
    history.pushState(null, "", taskUrl);
    window.dispatchEvent(new PopStateEvent("popstate"));
  });
  expect(pane(lastActiveId)).toBe(lastActivePane);
  expect(lastActivePane.style.display).toBe("contents");
  expect(list(lastActiveId)).toBe(lastActiveList);
  expect(lastActivePane.querySelector(".session-loading")).toBeNull();
  expect(connection.requestHistory).not.toHaveBeenCalled();
  expect(root.querySelector(".sidebar")).toBe(sidebar);
});

it.each(["task", "animation frame"])(
  "paints the remount placeholder once when navigation starts in a %s",
  async (navigation) => {
    const {
      advance,
      flushPublication,
      list,
      openTask,
      pane,
      root,
      runIdle,
      stepFrame,
      visitOtherTasks,
    } = await mountPaneCapApp();
    await visitOtherTasks();
    await advance(defaultUnrenderAfter);
    await runIdle();
    expect(pane(tid)).toBeNull();

    if (navigation === "task") {
      await openTask(tid);
      expect(list(tid)).toBeNull();
      await stepFrame();
    } else {
      await stepFrame(() => {
        root
          .querySelector<HTMLElement>(`.sidebar-item[data-tid="${tid}"]`)!
          .click();
      });
    }
    expect(pane(tid)?.querySelector(".session-loading")).not.toBeNull();
    expect(list(tid)).toBeNull();
    await flushPublication(() => {
      connection.onControlMessage({ type: "task_deleted", tid: 44 });
    });
    expect(pane(44)).toBeNull();
    await advance(0);
    expect(list(tid)?.textContent).toContain(`Answer for ${tid}`);
  },
);

it.each(["keydown", "pointerdown", "wheel", "input"])(
  "waits for two quiet seconds after %s before evicting",
  async (eventType) => {
    const {
      advance,
      expectMounted,
      pendingIdle,
      pane,
      runIdle,
      visitOtherTasks,
    } = await mountPaneCapApp();
    await visitOtherTasks();
    await advance(defaultUnrenderAfter);

    await act(() => {
      // The window listener must see activity even when it does not bubble.
      pane(46)!.dispatchEvent(new Event(eventType));
    });
    await advance(500);
    await runIdle();
    expectMounted(...paneTaskIds.slice(0, 5));
    await advance(defaultIdleDelay - 500 - 1);
    expect(pendingIdle.size).toBe(0);
    expectMounted(...paneTaskIds.slice(0, 5));
    await advance(1);
    expectMounted(...paneTaskIds.slice(0, 5));
    await runIdle();
    expectMounted(...paneTaskIds.slice(1, 5));
  },
);

it("waits for held-button movement to stop and ignores hover", async () => {
  const {
    advance,
    expectMounted,
    pane,
    pendingIdle,
    runIdle,
    visitOtherTasks,
  } = await mountPaneCapApp();
  await visitOtherTasks();
  await advance(defaultUnrenderAfter);

  const pointerMove = (buttons: number) =>
    act(() => {
      pane(46)!.dispatchEvent(new MouseEvent("pointermove", { buttons }));
    });
  await pointerMove(1);
  await runIdle();
  expectMounted(...paneTaskIds.slice(0, 5));

  await advance(defaultIdleDelay - 1);
  await pointerMove(1);
  await advance(1);
  await runIdle();
  expectMounted(...paneTaskIds.slice(0, 5));

  await advance(defaultIdleDelay - 2);
  expect(pendingIdle.size).toBe(0);
  await pointerMove(0);
  await advance(1);
  await runIdle();
  expectMounted(...paneTaskIds.slice(1, 5));
});

it.each([false, true])(
  "retains an actively scrolled-up pane (hidden bottom sample: %s)",
  async (hiddenSample) => {
    const { advance, expectMounted, pane, runIdle, scroll, visitOtherTasks } =
      await mountPaneCapApp();
    const firstPane = pane(tid);
    await scroll(tid, -500);
    await visitOtherTasks();
    if (hiddenSample) {
      expect(firstPane?.style.display).toBe("none");
      await scroll(tid, 0);
    }

    await advance(defaultUnrenderAfter);
    await runIdle();
    expect(pane(tid)).toBe(firstPane);
    expectMounted(tid, 44, 45, 46);
  },
);

it("keeps five panes mounted when only the scrolled-up pane is old enough to evict", async () => {
  const {
    advance,
    expectMounted,
    pendingIdle,
    runIdle,
    scroll,
    visitLoadedTask,
  } = await mountPaneCapApp();
  await scroll(tid, -2);
  await visitLoadedTask(backgroundTid);
  await advance(1000);
  for (const id of paneTaskIds.slice(2, 5)) await visitLoadedTask(id);

  await advance(defaultUnrenderAfter - 1000);
  if (pendingIdle.size) await runIdle();
  expectMounted(...paneTaskIds.slice(0, 5));
  await advance(1000);
  await runIdle();
  expectMounted(tid, 44, 45, 46);
});

it("allows eviction after scrolling back to the bottom threshold", async () => {
  const { advance, expectMounted, runIdle, scroll, visitOtherTasks } =
    await mountPaneCapApp();
  await scroll(tid, -2);
  await scroll(tid, -1);
  await visitOtherTasks();
  await advance(defaultUnrenderAfter);
  await runIdle();
  expectMounted(backgroundTid, 44, 45, 46);
});

it("focus follows a fresh hint after scroll release, eviction and remount", async () => {
  const {
    advance,
    flushPublication,
    list,
    pane,
    runIdle,
    scroll,
    visitOtherTasks,
    revisitEvicted,
  } = await mountPaneCapApp();
  const originalList = list(tid);
  const hint = () => {
    connection.onControlMessage({
      type: "focus_hint",
      from_tid: tid,
      to_tid: backgroundTid,
    });
  };
  const sourcePath = location.pathname;
  await scroll(tid, -2);
  await flushPublication(hint);
  expect(location.pathname).toBe(sourcePath);
  await scroll(tid, -1);
  expect(location.pathname).toBe(sourcePath);
  await visitOtherTasks();
  await advance(defaultUnrenderAfter);
  await runIdle();
  expect(pane(tid)).toBeNull();
  await revisitEvicted(tid);
  expect(list(tid)).not.toBe(originalList);
  expect(list(tid)?.scrollTop).toBe(0);
  expect(location.pathname).toBe(sourcePath);
  await flushPublication(hint);
  expect(location.pathname).toBe(`/source/project/task/${backgroundTid}`);
});

it("follows a fresh focus hint after a retained transcript reaches the bottom while hidden", async () => {
  const { flushPublication, list, openTask, pane, scroll, visitLoadedTask } =
    await mountPaneCapApp();
  const originalList = list(tid)!;
  await scroll(tid, -100);
  await visitLoadedTask(backgroundTid);
  expect(pane(tid)?.style.display).toBe("none");
  originalList.scrollTop = 0;
  await openTask(tid);
  expect(list(tid)).toBe(originalList);
  expect(pane(tid)?.style.display).toBe("contents");
  await flushPublication(() => {
    connection.onControlMessage({
      type: "focus_hint",
      from_tid: tid,
      to_tid: backgroundTid,
    });
  });
  expect(location.pathname).toBe(`/source/project/task/${backgroundTid}`);
});

it("welcome focus ignores a hidden scrolled-up task", async () => {
  const { flushPublication, pane, scroll } = await mountPaneCapApp();
  await scroll(tid, -2);
  await act(() => {
    history.pushState(null, "", "/");
    window.dispatchEvent(new PopStateEvent("popstate"));
  });
  expect(pane(tid)?.style.display).toBe("none");
  await flushPublication(() => {
    connection.onControlMessage({
      type: "focus_hint",
      from_tid: 0,
      to_tid: backgroundTid,
    });
  });
  expect(location.pathname).toBe(`/source/project/task/${backgroundTid}`);
});

it("focus follows a fresh hint after the active transcript remounts at the bottom", async () => {
  const { flushPublication, list, pane, scroll } = await mountPaneCapApp();
  const originalPane = pane(tid);
  const originalList = list(tid);
  await scroll(tid, -2);
  await flushPublication(() => {
    connection.onControlMessage({ type: "task_reload", tid, reason: "edit" });
  });
  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_history_start",
      outline: [],
      tid,
      total: 1,
      window_start: 0,
      history_length: 1,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 2,
    });
  });
  expect(pane(tid)).toBe(originalPane);
  expect(list(tid)).toBeNull();
  await flushPublication(() => {
    deliver(
      tid,
      {
        type: "item/started",
        item_type: "text",
        item_id: "answer",
        text: "Replayed answer",
      },
      0,
    );
    connection.onControlMessage({ type: "task_history_end", tid });
  });
  expect(list(tid)).not.toBe(originalList);
  expect(list(tid)?.textContent).toContain("Replayed answer");
  expect(list(tid)?.scrollTop).toBe(0);
  await flushPublication(() => {
    connection.onControlMessage({
      type: "focus_hint",
      from_tid: tid,
      to_tid: backgroundTid,
    });
  });
  expect(location.pathname).toBe(`/source/project/task/${backgroundTid}`);
});

it("keeps an inline message edit until the user cancels it", async () => {
  const {
    advance,
    expectMounted,
    openTask,
    pane,
    runIdle,
    visitOtherTasks,
    revisitEvicted,
  } = await mountPaneCapApp({ editable: true });
  const firstPane = pane(tid)!;
  await act(() => {
    firstPane
      .querySelector<HTMLButtonElement>('[title="Edit message"]')!
      .click();
  });
  const edit = firstPane.querySelector<HTMLTextAreaElement>(".edit-textarea")!;
  await act(() => {
    edit.value = "Unsaved message edit";
    edit.dispatchEvent(new Event("input", { bubbles: true }));
  });
  await visitOtherTasks();
  await advance(defaultUnrenderAfter);
  await runIdle();
  expect(pane(tid)).toBe(firstPane);
  expect(edit.isConnected).toBe(true);
  expect(edit.value).toBe("Unsaved message edit");

  await openTask(tid);
  await act(() => {
    const cancel = Array.from(
      firstPane.querySelectorAll<HTMLButtonElement>(".edit-actions button"),
    ).find((button) => button.textContent === "Cancel");
    assert(cancel);
    cancel.click();
  });
  // Refresh the other four visits so the released pane is the oldest.
  await revisitEvicted(backgroundTid);
  for (const id of [44, 45, 46]) await openTask(id);
  await advance(defaultUnrenderAfter);
  await runIdle();
  expectMounted(backgroundTid, 44, 45, 46);
});

it("remounts the evicted transcript and requests its history suffix", async () => {
  const { advance, list, pane, runIdle, visitOtherTasks, revisitEvicted } =
    await mountPaneCapApp();
  const originalList = list(tid);
  expect(originalList?.textContent).toContain(`Answer for ${tid}`);
  await visitOtherTasks();
  await advance(defaultUnrenderAfter);
  await runIdle();
  expect(pane(tid)).toBeNull();

  const checkpoint = store.getByTid(tid)!.historyCheckpoint;
  assert(checkpoint);
  expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(tid);
  connection.requestHistory.mockClear();
  await revisitEvicted(tid);
  expect(list(tid)).not.toBe(originalList);
  expect(list(tid)?.textContent).toContain(`Answer for ${tid}`);
  expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
    tid,
    "",
    expect.any(Number),
    0,
    checkpoint,
  );
});

it("restores raw editing on the unchanged row after a same-socket resume", async () => {
  const {
    advance,
    flushPublication,
    list,
    runIdle,
    visitOtherTasks,
    revisitEvicted,
  } = await mountPaneCapApp({ editable: true });
  let deliverRaw!: (response: Response) => void;
  const response = new Promise<Response>((resolve) => {
    deliverRaw = resolve;
  });
  const fetch = vi.spyOn(globalThis, "fetch").mockReturnValue(response);
  onTestFinished(() => {
    fetch.mockRestore();
  });
  const checkpoint = store.getByTid(tid)!.historyCheckpoint!;
  const message = store.getByTid(tid)!.messages[0];
  await visitOtherTasks();
  await advance(defaultUnrenderAfter);
  await runIdle();
  await revisitEvicted(tid);

  const row = list(tid)!.querySelector(".message-wrapper")!;
  const editRaw = () => row.querySelector('button[title="Edit raw event"]');
  await act(() => {
    row.querySelector<HTMLButtonElement>(".view-source-btn")!.click();
  });
  await act(() => {
    row.querySelector<HTMLElement>(".source-event-header")!.click();
  });
  await act(() => {
    [...row.querySelectorAll<HTMLButtonElement>(".tabs button")]
      .find((button) => button.textContent === "Raw")!
      .click();
  });
  await act(async () => {
    deliverRaw(Response.json({ type: "user", message: "Original message" }));
    await vi.advanceTimersByTimeAsync(0);
  });
  expect(row.querySelector(".source-event-body pre")?.textContent).toContain(
    "Original message",
  );
  await flushPublication(() => {
    connection.onControlMessage({
      type: "task_history_resume",
      tid,
      outline: [],
      epoch: checkpoint.epoch,
      generation: checkpoint.generation,
      from_length: checkpoint.length,
      history_length: checkpoint.length,
    });
    connection.onControlMessage({
      type: "task_state",
      tid,
      mcp_status: null,
      status_file: null,
      history_operations: { fork: {}, undo: {}, edit_raw_event: true },
      agent_dialog: null,
      ask_user_question: null,
      permission_prompt: null,
      permission_mode: null,
      session_status: null,
      session_status_ts: null,
      turn_working_ts: null,
    });
  });
  expect(editRaw()).toBeNull();

  await flushPublication(() => {
    connection.onControlMessage({ type: "task_history_end", tid });
  });
  expect(store.getByTid(tid)!.messages[0]).toBe(message);
  expect(list(tid)!.querySelector(".message-wrapper")).toBe(row);
  expect(editRaw()).not.toBeNull();
});

it("drops a delta that arrives for an evicted pane", async () => {
  const {
    advance,
    list,
    pane,
    runIdle,
    stepFrame,
    takeCounts,
    visitOtherTasks,
    revisitEvicted,
  } = await mountPaneCapApp();
  await visitOtherTasks();
  await advance(defaultUnrenderAfter);
  await runIdle();
  expect(pane(tid)).toBeNull();
  const checkpoint = store.getByTid(tid)!.historyCheckpoint;
  assert(checkpoint);
  takeCounts();

  const renderHook = vi.spyOn(
    options as { __r: (vnode: VNode) => void },
    "__r",
  );
  try {
    await act(() => {
      deliver(
        tid,
        {
          type: "item/delta",
          delta_type: "text_delta",
          item_id: "answer",
          content: " updated offscreen",
        },
        1,
      );
    });
    await stepFrame();
    expect(renderHook).not.toHaveBeenCalled();
    expect(takeCounts()).toEqual(idlePaneCounts);
  } finally {
    renderHook.mockRestore();
  }
  expect(
    [...store.getByTid(tid)!.blocks.values()].find(
      (block) => block.itemId === "answer",
    )?.text,
  ).toBe(`Answer for ${tid}`);

  expect(store.getByTid(tid)!.historyCheckpoint).toEqual(checkpoint);
  await revisitEvicted(tid);
  expect(list(tid)?.textContent).toContain(`Answer for ${tid}`);
});

it("restores the ordinary composer draft after eviction", async () => {
  const { advance, pane, runIdle, visitOtherTasks, revisitEvicted } =
    await mountPaneCapApp();
  const composer = () =>
    pane(tid)?.querySelector<HTMLTextAreaElement>(".input-textarea");
  const text = "Draft before eviction";
  await act(() => {
    composer()!.value = text;
    composer()!.dispatchEvent(new Event("input", { bubbles: true }));
  });

  await visitOtherTasks();
  // The save debounce elapses during the eviction grace period.
  await advance(defaultUnrenderAfter);
  expect(
    connection.writeComposer.mock.calls.map(([request]) =>
      request.type === "set_draft" ? [request.tid, request.content] : null,
    ),
  ).toContainEqual([tid, text]);
  await runIdle();
  expect(pane(tid)).toBeNull();

  await revisitEvicted(tid);
  expect(composer()?.value).toBe(text);
});

it("flushes a pending composer draft save on eviction", async () => {
  const {
    advance,
    flushPublication,
    pane,
    runIdle,
    visitOtherTasks,
    revisitEvicted,
  } = await mountPaneCapApp();
  const idleDelay = 100;
  await flushPublication(() => {
    publishServerStatus({
      performance: {
        rendered_tasks: {
          target: 4,
          // Evict after leaving the pane while its draft save is still pending.
          unrender_after_ms: idleDelay,
          idle_delay_ms: idleDelay,
        },
      },
    });
  });
  const composer = () =>
    pane(tid)?.querySelector<HTMLTextAreaElement>(".input-textarea");
  const text = "Draft awaiting its debounce";
  await act(() => {
    // Leave the composer unfocused so switching does not flush on blur.
    composer()!.blur();
    composer()!.value = text;
    composer()!.dispatchEvent(new Event("input", { bubbles: true }));
  });
  await visitOtherTasks();
  await advance(idleDelay);
  expect(connection.writeComposer).not.toHaveBeenCalled();

  await runIdle();
  expect(pane(tid)).toBeNull();
  expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
    expect.objectContaining({
      type: "set_draft",
      tid,
      content: text,
      trigger: "unmount",
    }),
  );

  await revisitEvicted(tid);
  expect(composer()?.value).toBe(text);
});

it.each([false, true])(
  "preserves a suggestion draft through eviction and applies remote edits (%s)",
  async (remoteEdit) => {
    const {
      advance,
      flushPublication,
      pane,
      runIdle,
      visitOtherTasks,
      revisitEvicted,
    } = await mountPaneCapApp();
    const text = "Suggested reply";
    await flushPublication(() => {
      publishServerStatus({}, true);
      deliver(
        tid,
        {
          type: "item/started",
          item_type: "text",
          item_id: "suggested-reply",
          text: `Try <suggestion>${text}</suggestion>.`,
        },
        1,
      );
      deliver(tid, { type: "item/completed", item_id: "suggested-reply" }, 2);
    });
    await act(() => {
      pane(tid)!
        .querySelector(".suggestion-chip")!
        .dispatchEvent(
          new MouseEvent("click", { bubbles: true, shiftKey: true }),
        );
    });
    await visitOtherTasks();
    await advance(defaultUnrenderAfter);
    await runIdle();
    expect(pane(tid)).toBeNull();

    const sentText = remoteEdit ? "Changed on another client" : text;
    const draftWrite = connection.writeComposer.mock.lastCall?.[0];
    assert(draftWrite?.type === "set_draft");
    await flushPublication(() => {
      connection.onControlMessage(
        draftUpdatedMessage(tid, 1, text, draftWrite.correlation_id),
      );
      if (remoteEdit)
        connection.onControlMessage(draftUpdatedMessage(tid, 2, sentText));
    });
    await revisitEvicted(tid);
    const checkpoint = store.getByTid(tid)!.historyCheckpoint!;
    await flushPublication(() => {
      connection.onControlMessage({
        type: "task_history_resume",
        tid,
        outline: [],
        epoch: checkpoint.epoch,
        generation: checkpoint.generation,
        from_length: checkpoint.length,
        history_length: checkpoint.length,
      });
      connection.onControlMessage({ type: "task_history_end", tid });
    });
    expect(
      pane(tid)?.querySelector<HTMLTextAreaElement>(".input-textarea")?.value,
    ).toBe(sentText);
    await act(() => {
      pane(tid)!.querySelector<HTMLButtonElement>(".btn-send")!.click();
    });
    expect(connection.writeComposer).toHaveBeenLastCalledWith(
      expect.objectContaining({ type: "seal_draft", tid, text: sentText }),
    );
  },
);

it("wakes eviction when a hidden pane's editor closes on peer history reload", async () => {
  const {
    advance,
    expectMounted,
    flushPublication,
    pane,
    pendingIdle,
    runIdle,
    scroll,
    visitLoadedTask,
  } = await mountPaneCapApp({ editable: true });
  const firstPane = pane(tid)!;
  await act(() => {
    firstPane
      .querySelector<HTMLButtonElement>('[title="Edit message"]')!
      .click();
  });
  expect(firstPane.querySelector(".edit-textarea")).not.toBeNull();
  for (const id of [backgroundTid, 44, 45]) {
    await visitLoadedTask(id);
    await scroll(id, -500);
  }
  await visitLoadedTask(46);
  await advance(defaultUnrenderAfter);
  expectMounted(...paneTaskIds.slice(0, 5));
  expect(pendingIdle.size).toBe(0);
  expect(firstPane.style.display).toBe("none");

  await flushPublication(() => {
    connection.onControlMessage({ type: "task_reload", tid, reason: "edit" });
  });
  expect(firstPane.querySelector(".edit-textarea")).toBeNull();
  expectMounted(...paneTaskIds.slice(0, 5));
  await runIdle();
  expectMounted(...paneTaskIds.slice(1, 5));
});
