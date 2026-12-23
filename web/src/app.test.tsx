import { sidebarRow } from "./taskProjections";
import { agentInfoEntry } from "./testFixtures/controlMessages";
import { testTaskActionRefusals } from "./testFixtures/taskActionRefusals";
import {
  deliverTaskList,
  tasksListFixture,
  taskUpdateFixture,
  type TaskSnapshotFixture,
} from "./test-support/taskSnapshots";
/** @vitest-environment jsdom */

import { useContext } from "preact/hooks";
import { useTaskProjection, useTidProjection } from "./useTaskStore";
import { paneIdentity, taskUsageAgent } from "./taskProjections";

import { TaskStore } from "./taskStore";
import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import type {
  Connection,
  ConnectionStatus,
  ConnectionWait,
} from "./connection";
import {
  h,
  options,
  render,
  toChildArray,
  type ComponentChildren,
  type VNode,
} from "preact";
import renderToString from "preact-render-to-string";
import { act } from "preact/test-utils";
import { beforeEach, describe, expect, it, onTestFinished, vi } from "vitest";
import { actPoll, actStep, ownedRoots } from "./test-support/preactAct";
import { waitFor } from "./test-support/waitFor";
import type { ControlledImageStore } from "./controlledImageStore";
import { applyTaskControl } from "./taskFrames";
import { resetTaskForReload } from "./historyReplayReset";
import { BROWSE_ONLY_REASON } from "./browseOnly";
import type { ControlMessage } from "./protocol";
import type {
  DraftView,
  DraftViewSnapshot,
  TaskManager,
} from "./useSessionManager";
import {
  makeTaskState as makeBaseTaskState,
  type TaskState,
  type UndoPending,
} from "./types";
import { createOrdinaryDraftStore } from "./ordinaryDraftStore";

import type { ScopeContext } from "./taskScope";

const state = vi.hoisted(() => ({
  realNavigation: false,
  realSidebar: false,
  dismissUndo: vi.fn(),
  serverError: null as TaskManager["serverError"],
  dismissServerError: vi.fn(),
  toggleTheme: vi.fn(),
  agentUsage: {} as TaskManager["agentUsage"],
  sendAskUserResponse: vi.fn<TaskManager["sendAskUserResponse"]>(),
  sendPermissionPromptResponse:
    vi.fn<TaskManager["sendPermissionPromptResponse"]>(),
  setArchived: vi.fn(),
  closeStdin: vi.fn(),
  editPermissionDraft: vi.fn<TaskManager["editPermissionDraft"]>(),
  draftView: null as DraftView | null,
  activeTaskId: null as string | null,
  browserTaskId: undefined as string | null | undefined,
  retainHistory: vi.fn<TaskManager["retainHistory"]>(),
  activeWorkspace: null as string | null,
  activeProject: null as string | null,
  workspaces: [] as TaskManager["workspaces"],
  tasks: new Map<string, TaskState>(),
  entryPoints: [] as TaskManager["entryPoints"],
  agents: [] as TaskManager["agents"],
  ui: {} as TaskManager["ui"],
  customCss: undefined as string | undefined,
  attention: new Set<number>(),
  readInputDraft: () => "",
  setActiveTaskId: vi.fn(),
  navigateToProject: vi.fn(),
  hasNewTaskRow: true,
  navigateHome: vi.fn(),
  localNotices: {} as TaskManager["localNotices"],
  connected: true,
  signedOut: false,
  connectionStatus: undefined as ConnectionStatus | undefined,
  connectionWait: null as ConnectionWait | null,
  tasksLoaded: true,
  getByTid: vi.fn(),
  ordinaryDraftStore: null as
    | import("./ordinaryDraftStore").OrdinaryDraftStore
    | null,
}));

const componentProps = vi.hoisted(() => ({
  sidebar: [] as Array<{
    tasksLoading: boolean;
    propNames: string[];
    accountUsage?: TaskManager["agentUsage"][string];
  }>,
  sessionView: [] as Array<{ tasksLoading: boolean; tid: number | null }>,
  draftSessionView: [] as Array<{ tasksLoading: boolean }>,
  searchPopup: [] as Array<{
    tasksLoaded: boolean;
    scopeContext: ScopeContext | null;
  }>,
  welcomePage: [] as Array<{ tasksLoaded: boolean }>,
}));

const controlledImageStore = vi.hoisted(() => ({
  current: null as ControlledImageStore | null,
}));

vi.hoisted(() => {
  Object.defineProperty(globalThis, "CSS", {
    value: { supports: () => false, escape: (value: string) => value },
    configurable: true,
  });
  vi.stubGlobal("matchMedia", () => ({
    matches: false,
    addEventListener: () => {},
    removeEventListener: () => {},
  }));
});

const liveManager = vi.hoisted(() => ({
  enabled: false,
  manager: null as TaskManager | null,
  receive: null as ((message: ControlMessage) => void) | null,
  receiveTaskMessage: null as Connection["onTaskMessage"],
  setStatus: null as Connection["onStatusChange"],
  route: vi.fn(),
  undoTask: vi.fn(),
  createTask: vi.fn<Connection["createTask"]>(),
  promoteTask: vi.fn<Connection["promoteTask"]>(),
}));

vi.mock("./draftImages", async (importOriginal) => ({
  ...(await importOriginal<typeof import("./draftImages")>()),
  uploadDraftImage: () => new Promise<never>(() => {}),
}));

vi.mock("./connection", () => ({
  Connection: class {
    onControlMessage?: (message: ControlMessage) => void;
    onTaskMessage: Connection["onTaskMessage"] = null;
    onStatusChange?: Connection["onStatusChange"];

    connect() {
      this.onStatusChange?.("connected");
      liveManager.setStatus = (status) => this.onStatusChange?.(status);
      liveManager.receive = (message) => {
        this.onControlMessage?.(message);
      };
      liveManager.receiveTaskMessage = (...args) => {
        this.onTaskMessage!(...args);
      };
    }

    disconnect() {}
    requestTaskTypes() {}
    requestTaskSettings() {}
    writeComposer() {
      return true;
    }
    requestHistory() {
      return true;
    }
    unsubscribeHistory() {
      return true;
    }
    undoTask = liveManager.undoTask;
    createTask = liveManager.createTask;
    promoteTask = liveManager.promoteTask;
    setTaskTitle() {}
  },
}));

vi.mock("./useSessionManager", async (importOriginal) => {
  const actual = await importOriginal<typeof import("./useSessionManager")>();
  const { useLocation } = await import("preact-iso");
  const { useState } = await import("preact/hooks");
  const { PaneRetention } = await import("./mountedPanes");
  const undoDismiss = (tid: number) => {
    const task = Array.from(state.tasks.values()).find(
      (task) => task.tid === tid,
    );
    if (!task?.undoPending) return;
    state.dismissUndo(tid);
    state.tasks = new Map(state.tasks).set(task.uuid, {
      ...task,
      undoPending: null,
    });
  };
  return {
    ...actual,
    useTaskManager: (...args: Parameters<typeof actual.useTaskManager>) => {
      if (liveManager.enabled) {
        liveManager.manager = actual.useTaskManager(...args);
        return liveManager.manager;
      }
      const { path, route } = useLocation();
      const [paneRetention] = useState(() => new PaneRetention());
      const store = new TaskStore();
      store.publish(
        [...state.tasks].map(([uuid, task]) => [
          uuid,
          {
            ...task,
            needsAttention:
              task.needsAttention ||
              (task.tid !== null && state.attention.has(task.tid)),
          },
        ]),
        "always",
      );
      return {
        store,
        paneRetention,
        agentUsage: state.agentUsage,
        readInputDraft: state.readInputDraft,
        ordinaryDraftStore: (state.ordinaryDraftStore ??=
          createOrdinaryDraftStore()),
        activeTaskId: state.realNavigation
          ? path.split("/").at(-1) || null
          : state.activeTaskId,
        automaticSelection: false,
        getActiveTaskId: () =>
          state.realNavigation
            ? location.pathname.split("/").at(-1) || null
            : state.browserTaskId === undefined
              ? state.activeTaskId
              : state.browserTaskId,
        retainHistory: state.retainHistory,
        setActiveTaskId: state.realNavigation
          ? (id: string) => {
              state.setActiveTaskId(id);
              route("/task/" + id);
            }
          : state.setActiveTaskId,
        connected: state.connected,
        isCatalogTaskConfirmed: () => true,
        signedOut: state.signedOut,
        connectionStatus:
          state.connectionStatus ??
          (state.connected ? "connected" : "disconnected"),
        connectionWait: state.connectionWait,
        tasksLoaded: state.tasksLoaded,
        canActivateSuggestion: () => false,
        send: vi.fn(),
        interrupt: vi.fn(),
        kill: vi.fn(),
        closeStdin: state.closeStdin,
        resume: vi.fn(),
        setPaused: vi.fn(),
        checkConditionWait: vi.fn(),
        promote: vi.fn(),
        fork: vi.fn(),
        undo: vi.fn(),
        undoPreview: vi.fn(),
        compactTask: vi.fn(),
        expandHistory: vi.fn(),
        loadMoreHistory: vi.fn(),
        loadAllHistory: vi.fn(),
        unsendMessage: vi.fn(),
        sendNow: vi.fn(),
        pendingSendNow: new Set<string>(),
        backgroundToolCall: vi.fn(),
        approveRetry: vi.fn(),
        undoConfirm: vi.fn(),
        undoDismiss,
        dismissAttention: vi.fn(),
        setArchived: state.setArchived,
        taskSettings: new Map(),
        taskPrompts: {},
        requestTaskSettings: () => {},
        requestMcpStatus: vi.fn(),
        mcpReconnect: vi.fn(),
        mcpToggle: vi.fn(),
        onExistingOverridesChange: () => {},
        onExistingAgentChange: () => undefined,
        createSettingsDraft: vi.fn(),
        settingsCreatePending: false,
        settingsCreateError: null,
        clearSettingsCreateError: vi.fn(),
        onExistingTaskTypeChange: () => {},
        pendingTitleSaves: new Set<number>(),
        setTaskTitle: vi.fn(),
        saveDraft: vi.fn(),
        editAskUserDraft: vi.fn(),
        saveAskUserDraft: vi.fn(),
        sendAgentDialogResponse: vi.fn(),
        sendAskUserResponse: state.sendAskUserResponse,
        editPermissionDraft: state.editPermissionDraft,
        savePermissionDraft: vi.fn(),
        sendPermissionPromptResponse: state.sendPermissionPromptResponse,
        sendPermissionPromptCancelTimeout: vi.fn(),
        editMessage: vi.fn(),
        editRawEvent: vi.fn(),
        draftRoute: state.draftView,
        draftComposer: state.draftView
          ? { subscribe: () => () => {}, getSnapshot: () => state.draftView }
          : null,
        showNewTask: state.hasNewTaskRow,
        hasNewTaskRow: () => state.hasNewTaskRow,
        projectBrowseOnly: false,
        routeProjectNotFound: null,
        workspaces: state.workspaces,
        entryPoints: state.entryPoints,
        typeInfo: [],
        taskTypesFor: () => [],
        taskTypeInfo: () => undefined,
        agents: state.agents,
        defaultTaskType: "",
        activeWorkspace: state.activeWorkspace,
        activeProject: state.activeProject,
        notices: {},
        localNotices: state.localNotices,
        serverError: state.serverError,
        dismissServerError: state.dismissServerError,
        devMode: false,
        ui: state.ui,
        customCss: state.customCss,
        heicConversion: { available: false, reason: "not configured" },
        getHeicConversion: () => ({
          available: false,
          reason: "not configured",
        }),
        navigateHome: state.navigateHome,
        navigateToProject: state.navigateToProject,
        navigateToNewTask: () => {
          if (
            state.hasNewTaskRow &&
            state.activeWorkspace &&
            state.activeProject
          ) {
            state.navigateToProject(state.activeWorkspace, state.activeProject);
          } else {
            state.navigateHome();
          }
        },
        getProjectHref: vi.fn(),
        getTaskHref: state.realNavigation
          ? (id: string) => "/task/" + id
          : vi.fn(),
        getByTid: state.getByTid,
        locateQuestionEvent: vi.fn(() => false),
        questionEventLocation: null,
        questionEventSearch: "",
        consumeQuestionEvent: vi.fn(),
        refreshWorkspaces: vi.fn(),
        scanState: "idle",
        recallOutboxItem: vi.fn(),
        requestDiskUsage: vi.fn(),
        requestDiskCleanup: vi.fn(),
        sendAgentDialogCancelTimeout: vi.fn(),
        loadingOtherTasks: false,
        editAgentDialogDraft: vi.fn(),
        saveAgentDialogDraft: vi.fn(),
      } satisfies ReturnType<typeof actual.useTaskManager>;
    },
  };
});

vi.mock("./controlledImageStore", async (importOriginal) => {
  const actual =
    await importOriginal<typeof import("./controlledImageStore")>();
  return {
    ...actual,
    createControlledImageStore: () => {
      const store = actual.createControlledImageStore();
      controlledImageStore.current = store;
      return store;
    },
  };
});

vi.mock("preact-iso", async (importOriginal) => {
  const actual = await importOriginal<typeof import("preact-iso")>();
  return {
    useLocation: () =>
      state.realNavigation
        ? actual.useLocation()
        : { route: liveManager.route, path: "/" },
    Router: ({ children }: Parameters<typeof actual.Router>[0]) => {
      if (state.realNavigation)
        return h(actual.LocationProvider, {}, h(actual.Router, { children }));
      const firstRoute = toChildArray(children)[0] as VNode<{
        component: () => VNode;
      }>;
      return h(firstRoute.props.component, {});
    },
    Route: (props: Parameters<typeof actual.Route>[0]) =>
      state.realNavigation ? h(actual.Route, props) : null,
  };
});

vi.mock("./components/Sidebar", async (importOriginal) => {
  const actual = await importOriginal<typeof import("./components/Sidebar")>();
  const { AgentUsageContext } =
    await import("./components/SidebarAccountUsage");
  return {
    ...actual,
    Sidebar: (
      props: Parameters<typeof import("./components/Sidebar").Sidebar>[0],
    ) => {
      const agentUsage = useContext(AgentUsageContext);
      const agent = useTidProjection(
        props.activeTaskId === null ? null : Number(props.activeTaskId),
        taskUsageAgent,
      );
      componentProps.sidebar.push({
        tasksLoading: props.tasksLoading,
        propNames: Object.keys(props),
        accountUsage: agent ? agentUsage[agent] : undefined,
      });
      return state.realSidebar ? h(actual.Sidebar, props) : null;
    },
  };
});

vi.mock("./components/SessionView", async (importOriginal) => {
  const actual =
    await importOriginal<typeof import("./components/SessionView")>();
  return {
    ...actual,
    SessionView: (props: Parameters<typeof actual.SessionView>[0]) => {
      const task = useTaskProjection(props.uuid, paneIdentity)!;
      componentProps.sessionView.push({
        tasksLoading: props.tasksLoading,
        tid: task.tid,
      });
      return h(actual.SessionView, props);
    },
    DraftSessionView: (
      props: Parameters<typeof actual.DraftSessionView>[0],
    ) => {
      componentProps.draftSessionView.push({
        tasksLoading: props.tasksLoading,
      });
      return h(actual.DraftSessionView, props);
    },
  };
});

vi.mock("./components/SearchPopup", async (importOriginal) => {
  const actual =
    await importOriginal<typeof import("./components/SearchPopup")>();
  return {
    ...actual,
    SearchPopup: (props: Parameters<typeof actual.SearchPopup>[0]) => {
      componentProps.searchPopup.push({
        tasksLoaded: props.tasksLoaded,
        scopeContext: props.scopeContext,
      });
      return h(actual.SearchPopup, props);
    },
  };
});

vi.mock("./components/WelcomePage", () => ({
  WelcomePage: (props: { tasksLoaded: boolean }) => {
    componentProps.welcomePage.push({ tasksLoaded: props.tasksLoaded });
    return null;
  },
}));

vi.mock("./useTheme", () => ({
  ThemeContext: {
    Provider: ({ children }: { children: ComponentChildren }) => children,
  },
  useTheme: () => ({ theme: "dark", toggleTheme: state.toggleTheme }),
  useCurrentTheme: () => "dark",
}));

vi.mock("./useToast", () => ({
  useToast: () => ({
    toasts: [],
    addToast: vi.fn(),
    dismissToast: vi.fn(),
    clearToasts: vi.fn(),
  }),
}));

vi.mock("./useNotifications", () => ({
  NotificationEffects: () => null,
  requestNotificationPermissionFromGesture: vi.fn(),
}));

vi.mock("./useErrorOverlay", () => ({
  useErrorCapture: () => {},
}));

import { App } from "./app";

function makeTaskState(
  ...args: Parameters<typeof makeBaseTaskState>
): ReturnType<typeof makeBaseTaskState> {
  return {
    ...makeBaseTaskState(...args),
    actionRefusals: testTaskActionRefusals,
  };
}

beforeEach(() => {
  liveManager.enabled = false;
  liveManager.manager = null;
  liveManager.receive = null;
  liveManager.receiveTaskMessage = null;
  liveManager.undoTask.mockClear();
  liveManager.createTask.mockClear();
  liveManager.promoteTask.mockClear();
  state.realNavigation = false;
  state.realSidebar = false;
  state.dismissUndo.mockReset();
  state.serverError = null;
  state.dismissServerError.mockReset();
  state.draftView = null;
  state.toggleTheme.mockClear();
  state.agentUsage = {};
  state.activeTaskId = null;
  state.browserTaskId = undefined;
  state.retainHistory.mockClear();
  state.activeWorkspace = null;
  state.activeProject = null;
  state.workspaces = [];
  state.tasks = new Map();
  state.entryPoints = [];
  state.agents = [];
  state.localNotices = {};
  state.connected = true;
  state.signedOut = false;
  state.connectionStatus = undefined;
  state.connectionWait = null;
  state.tasksLoaded = true;
  state.ui = {};
  state.customCss = undefined;
  state.attention = new Set();
  state.setActiveTaskId.mockClear();
  state.navigateToProject.mockClear();
  state.navigateHome.mockClear();
  state.hasNewTaskRow = true;
  state.sendAskUserResponse.mockClear();
  state.sendPermissionPromptResponse.mockClear();
  state.editPermissionDraft.mockClear();
  state.setArchived.mockClear();
  state.closeStdin.mockClear();
  state.getByTid.mockReset();
  state.getByTid.mockImplementation((tid: number) =>
    Array.from(state.tasks.values()).find((task) => task.tid === tid),
  );
  controlledImageStore.current = null;
  componentProps.sidebar.length = 0;
  componentProps.sessionView.length = 0;
  componentProps.draftSessionView.length = 0;
  componentProps.searchPopup.length = 0;
  componentProps.welcomePage.length = 0;
  state.ordinaryDraftStore?.clear();
});

function latest<T>(calls: T[]): T {
  const call = calls.at(-1);
  if (call === undefined) throw new Error("Expected the component to render");
  return call;
}

function makeAgentUsage(agent: string, utilization: number, updatedAt = 1) {
  return {
    type: "agent_usage" as const,
    agent,
    provider_account_label: agent,
    updated_at: updatedAt,
    rows: [
      {
        id: "five_hour",
        label: "5h",
        period_seconds: 18_000,
        observed_at: 1,
        measure: { kind: "percent" as const, utilization },
      },
    ],
  };
}

function makeDraftView(): DraftViewSnapshot {
  return {
    kind: "resolved",
    title: "",
    overrides: {},
    settingsLocked: false,
    titleLocked: false,
    errors: [],
    serverSettings: { title: "", overrides: {}, entryPoint: null, agent: null },
    onTitleChange: vi.fn(),
    onOverridesChange: vi.fn(),
    requestPrompts: vi.fn(),
    editorId: "composition:test" as const,
    viewKey: "composition:test",
    workspace: "workspace",
    projectName: "project",
    projectPath: "/project",
    remoteTid: null,
    text: "",
    entryPoint: "",
    agent: "",
    lifecycle: "idle",
    disabled: false,
    metadataReady: true,
    submitReady: true,
    composerResetToken: 0,
    onTextChange: vi.fn(),
    onRemoveAttachment: vi.fn(),
    onEntryPointChange: vi.fn(),
    onAgentChange: vi.fn(),
    onSubmit: vi.fn(),
  };
}

function expectPlaceholderFrame(
  html: string,
  connection:
    | "connecting"
    | "connected"
    | "loading"
    | "disconnected" = "connected",
): void {
  const root = document.createElement("div");
  root.innerHTML = html;
  const bars = root.querySelectorAll(".task-bar");
  expect(bars).toHaveLength(1);
  expect(bars[0]?.getAttribute("data-connection")).toBe(connection);
  expect(bars[0]?.querySelector(".task-bar-agent")).toBeNull();
  expect(bars[0]?.querySelector(".task-bar-title")?.textContent ?? "").toBe(
    {
      connecting: "Connecting…",
      connected: "",
      loading: "",
      disconnected: "Disconnected",
    }[connection],
  );
  expect(bars[0]?.querySelector(".task-bar-loading")?.textContent).toBe(
    connection === "loading" ? "Loading…" : undefined,
  );
  expect(bars[0]?.lastElementChild?.matches(".theme-toggle")).toBe(true);
  expect(root.querySelectorAll(".session-empty")).toHaveLength(
    connection === "disconnected" || connection === "connecting" ? 0 : 1,
  );
}

describe("project route discovery", () => {
  const roots = ownedRoots();
  const project = {
    name: "project",
    path: "/work/project",
    exists: true,
    virtual: false,
  };

  async function mountProjectRoute() {
    const previousState: unknown = history.state;
    const previousUrl = location.href;
    onTestFinished(() => {
      history.replaceState(previousState, "", previousUrl);
    });
    history.replaceState(null, "", "/workspace/project");
    state.realNavigation = true;
    liveManager.enabled = true;
    const root = roots.create();
    await act(() => {
      render(h(App, {}), root);
    });
    return root;
  }

  async function publishWorkspace(
    discovery: "pending" | "ready",
    projects: (typeof project)[] = [],
  ) {
    await actStep(() => {
      liveManager.receive!({
        type: "workspaces_list",
        workspaces: [
          {
            name: "workspace",
            discovery,
            projects,
            default_agent: "",
            default_task_type: "",
          },
        ],
      });
    });
    await actPoll({
      description: `the ${discovery} workspace snapshot`,
      ready: () => liveManager.manager?.workspaces[0]?.discovery === discovery,
    });
  }

  it("enables the composer when discovery finds the requested project", async () => {
    const root = await mountProjectRoute();
    const composer = () => root.querySelector<HTMLTextAreaElement>("textarea");
    await publishWorkspace("pending");

    expect(root.textContent).toContain("Scanning projects…");
    expect(root.textContent).not.toContain("Project not found");
    expect(composer()?.disabled).toBe(true);

    await publishWorkspace("ready", [project]);

    expect(composer()?.disabled).toBe(false);
    expect(root.textContent).not.toContain("Scanning projects…");
  });

  it("shows a not-found message when discovery finishes without the requested project", async () => {
    const root = await mountProjectRoute();
    await publishWorkspace("ready");

    expect(root.textContent).toContain(
      "Project project not found in workspace workspace",
    );
  });
});

describe("custom CSS", () => {
  const roots = ownedRoots();
  const initialCss = "body { --custom-css-test: initial; }";
  const updatedCss = "body { --custom-css-test: updated; }";
  const customStyles = () =>
    Array.from(document.head.querySelectorAll("style")).filter((style) =>
      style.textContent.includes("--custom-css-test:"),
    );

  it("updates a single stylesheet and removes it when cleared", () => {
    const root = roots.create();

    state.customCss = initialCss;
    roots.render(h(App, {}), root);
    expect(customStyles().map((style) => style.textContent)).toEqual([
      initialCss,
    ]);

    state.customCss = updatedCss;
    roots.render(h(App, {}), root);
    expect(customStyles().map((style) => style.textContent)).toEqual([
      updatedCss,
    ]);

    state.customCss = undefined;
    roots.render(h(App, {}), root);
    expect(customStyles()).toHaveLength(0);
  });

  it("keeps the stylesheet last when another stylesheet is added", async () => {
    const builtIn = document.createElement("style");
    const addedLater = document.createElement("style");
    document.head.append(builtIn);
    try {
      state.customCss = initialCss;
      roots.render(h(App, {}), roots.create());
      expect(document.head.lastElementChild?.textContent).toBe(initialCss);

      await actStep(() => {
        document.head.append(addedLater);
      });
      expect(document.head.lastElementChild?.textContent).toBe(initialCss);
      expect(addedLater.nextElementSibling).toBe(
        document.head.lastElementChild,
      );
    } finally {
      builtIn.remove();
      addedLater.remove();
    }
  });
});

describe.each(["question", "permission"] as const)(
  "%s prompt responses",
  (kind) => {
    const roots = ownedRoots();
    const tid = 42;
    const toolUseId = "toolu_visible";
    const selector =
      kind === "question" ? ".ask-user-form" : ".permission-prompt-form";
    const controls =
      kind === "question"
        ? (["Submit", "Dismiss"] as const)
        : (["Allow", "Deny"] as const);
    const sender = () =>
      kind === "question"
        ? state.sendAskUserResponse
        : state.sendPermissionPromptResponse;

    function prompt(
      id: string,
    ): Pick<TaskState, "pendingAskUser" | "pendingPermission"> {
      return kind === "question"
        ? {
            pendingPermission: null,
            pendingAskUser: {
              toolUseId: id,
              questions: [
                {
                  header: "Region",
                  question: "Which region?",
                  options: [{ label: "East", description: "" }],
                  multiSelect: false,
                },
              ],
              draft: {
                answers: [
                  { selectedOptions: [], other: true, customText: "West" },
                ],
                comment: "",
              },
            },
          }
        : {
            pendingAskUser: null,
            pendingPermission: {
              allowForSession: false,
              denyReason: true,
              draft: { reasonOpen: false, reason: "" },
              toolUseId: id,
              toolName: "Bash",
              input: { command: "echo example" },
            },
          };
    }

    async function renderPrompt() {
      const task = {
        actionRefusals: testTaskActionRefusals,
        ...makeTaskState(tid, true, false, "Prompt task", true),
        status: "active" as const,
        ...prompt(toolUseId),
      };
      state.tasks.set(task.uuid, task);
      state.activeTaskId = String(tid);
      const container = roots.create();
      const update = async (pending: ReturnType<typeof prompt>) => {
        state.tasks.set(task.uuid, { ...task, ...pending });
        await act(() => {
          render(h(App, {}), container);
        });
      };
      await update(prompt(toolUseId));
      return {
        update,
        form: () => container.querySelector(selector),
        button: (label: string) => {
          if (label === "Allow" || label === "Deny")
            return container.querySelector<HTMLButtonElement>(
              label === "Allow"
                ? ".permission-allow-btn"
                : ".permission-deny-btn",
            )!;
          return [
            ...container.querySelectorAll<HTMLButtonElement>(
              `${selector} button`,
            ),
          ].find((button) => button.textContent.trim() === label)!;
        },
      };
    }

    it.each([...controls])(
      "shows Sending on the clicked button and disables controls after %s",
      async (label) => {
        const { form, button, update } = await renderPrompt();
        if (label === "Deny") {
          await act(() => {
            button(label).click();
          });
          expect(sender()).not.toHaveBeenCalled();
          const [editedTid, editedTool, draft] =
            state.editPermissionDraft.mock.lastCall!;
          expect([editedTid, editedTool]).toEqual([tid, toolUseId]);
          expect(draft.reasonOpen).toBe(true);
          const pending = prompt(toolUseId);
          await update({
            ...pending,
            pendingPermission: { ...pending.pendingPermission!, draft },
          });
        }
        const target = button(label);
        expect(target.disabled).toBe(false);
        await act(() => {
          target.click();
        });

        expect(sender()).toHaveBeenCalledOnce();
        const [answeredTid, answeredTool, content, onSettled] =
          sender().mock.lastCall!;
        expect([answeredTid, answeredTool]).toEqual([tid, toolUseId]);
        expect(JSON.parse(content)).toEqual(
          {
            Submit: { answers: [{ selectedOptions: [], customText: "West" }] },
            Dismiss: { error: "User refused to answer questions" },
            Allow: { behavior: "allow" },
            Deny: { behavior: "deny" },
          }[label],
        );
        expect(onSettled).toEqual(expect.any(Function));
        const sending = [...form()!.querySelectorAll("button")].filter(
          (candidate) => candidate.textContent.trim() === "Sending…",
        );
        expect(sending).toHaveLength(1);
        expect(sending[0]).toBe(target);
        expect(target.disabled).toBe(true);
        expect(
          form()?.querySelector(
            "button:enabled:not(.markdown-toggle-btn), textarea:enabled",
          ),
        ).toBeNull();

        await act(onSettled);
        expect(form()?.textContent).not.toContain("Sending…");
        expect(button(label).disabled).toBe(false);
      },
    );

    it("keeps a newer prompt independent of an earlier answer's settlement", async () => {
      const { form, button, update } = await renderPrompt();
      await act(() => {
        button(controls[0]).click();
      });
      const settleFirst = sender().mock.lastCall![3];

      await update(prompt("next-tool"));
      expect(form()?.textContent).not.toContain("Sending…");
      await act(() => {
        button(controls[0]).click();
      });
      expect(sender().mock.lastCall?.[1]).toBe("next-tool");
      expect(form()?.textContent).toContain("Sending…");

      await act(settleFirst);
      expect(form()?.textContent).toContain("Sending…");
      expect(button("Sending…").disabled).toBe(true);

      await update({ pendingPermission: null, pendingAskUser: null });
      expect(form()).toBeNull();
    });
  },
);

describe("server command errors", () => {
  const roots = ownedRoots();

  it("renders the server error dialog and dismisses it", () => {
    state.serverError = { message: "Undo target is no longer valid", tid: 7 };

    let dismiss: (() => void) | undefined;
    const previousVNode = options.vnode?.bind(options);
    options.vnode = (vnode: VNode) => {
      previousVNode?.(vnode);
      if (vnode.type === "button" && vnode.props.children === "Dismiss") {
        dismiss = (vnode.props as unknown as { onClick: () => void }).onClick;
      }
    };
    try {
      const html = renderToString(h(App, {}));
      expect(html).toContain("Command failed");
      expect(html).toContain("Undo target is no longer valid");
      expect(dismiss).toBe(state.dismissServerError);

      dismiss?.();
      expect(state.dismissServerError).toHaveBeenCalledOnce();
    } finally {
      options.vnode = previousVNode;
    }
  });

  async function renderTaskWithCommandErrors() {
    liveManager.enabled = true;
    const root = roots.create();
    await act(() => {
      render(h(App, {}), root);
    });

    const tid = 7;
    const receive = liveManager.receive!;
    const currentTask = () => liveManager.manager!.getByTid(tid);
    await actStep(() => {
      deliverTaskList(
        receive,
        [
          {
            action_refusals: testTaskActionRefusals,
            tid,
            alive: false,
            resumable: false,
            agent_bound: false,
            isProcessing: false,
            child_count: 0,
            browse_only: false,
          },
        ],
        true,
      );
    });
    await actPoll({
      description: "task snapshot received",
      ready: () => currentTask() !== undefined,
    });
    return { root, tid, receive, currentTask };
  }

  function latestUndoRequestId(): string {
    const requestId: unknown = liveManager.undoTask.mock.lastCall?.[6];
    expect(requestId).toEqual(expect.any(String));
    return requestId as string;
  }

  it("shows a rejected title edit without clearing a pending undo preview", async () => {
    const { root, tid, receive, currentTask } =
      await renderTaskWithCommandErrors();
    await act(() => {
      liveManager.manager!.undoPreview(tid, "before:message");
      liveManager.manager!.setTaskTitle(tid, "", () => {});
    });
    expect(currentTask()!.undoPending).toMatchObject({
      kind: "requesting",
      anchor: "before:message",
    });

    const reason = "Title cannot be empty after a task has started";
    await actStep(() => {
      receive({ type: "error", message: reason, tid });
    });
    await actPoll({
      description: "title error dialog rendered",
      ready: () => root.querySelector(".command-error-dialog") !== null,
    });
    const dialog = root.querySelector(".command-error-dialog")!;
    expect(dialog.textContent).toContain(reason);
    expect(currentTask()!.undoPending).toMatchObject({
      kind: "requesting",
      anchor: "before:message",
    });
    await actStep(() => {
      receive({
        type: "undo_preview",
        tid,
        correlation_id: latestUndoRequestId(),
        messages_removed: 2,
        scope: "scope-2",
        count_unit: "history_entries",
        can_revert_files: false,
      });
    });
    await actPoll({
      description: "undo preview arrived with its anchor",
      ready: () => currentTask()?.undoPending?.kind === "history_entries",
    });
    expect(currentTask()!.undoPending?.anchor).toBe("before:message");
  });

  it("clears a failed current preview and shows the command error", async () => {
    const { root, tid, receive, currentTask } =
      await renderTaskWithCommandErrors();
    await act(() => {
      liveManager.manager!.undoPreview(tid, "before:message");
    });
    expect(currentTask()?.undoPending?.kind).toBe("requesting");

    const reason = "Undo preview refused";
    await actStep(() => {
      receive({
        type: "error",
        message: reason,
        tid,
        operation: "undo_preview",
        correlation_id: latestUndoRequestId(),
      });
    });

    await actPoll({
      description: "undo preview error dialog rendered",
      ready: () => root.querySelector(".command-error-dialog") !== null,
    });
    expect(currentTask()?.undoPending).toBeNull();
    expect(root.querySelector(".command-error-dialog")?.textContent).toContain(
      reason,
    );
  });

  it.each(["replaced", "dismissed"] as const)(
    "ignores a late failure for a %s preview",
    async (scenario) => {
      const { root, tid, receive, currentTask } =
        await renderTaskWithCommandErrors();
      await act(() => {
        liveManager.manager!.undoPreview(tid, "before:first");
      });
      const firstId = latestUndoRequestId();

      await act(() => {
        if (scenario === "replaced") {
          liveManager.manager!.undoPreview(tid, "before:second");
        } else {
          liveManager.manager!.undoDismiss(tid);
        }
      });
      const pending = currentTask()?.undoPending;
      if (scenario === "replaced") {
        expect(pending).toMatchObject({
          kind: "requesting",
          anchor: "before:second",
          requestId: latestUndoRequestId(),
        });
      } else {
        expect(pending).toBeNull();
      }

      await actStep(() => {
        receive({
          type: "error",
          message: "The first preview failed",
          tid,
          operation: "undo_preview",
          correlation_id: firstId,
        });
        // Wait for a message behind the error in the same connection queue.
        receive(makeAgentUsage("/profiles/undo-test", 42));
      });

      await actPoll({
        description:
          "the connection processed the batch containing the late error",
        ready: () =>
          liveManager.manager!.agentUsage["/profiles/undo-test"] !== undefined,
      });

      expect(currentTask()?.undoPending).toEqual(pending);
      expect(root.querySelector(".command-error-dialog")).toBeNull();
    },
  );

  it("hides the dialog after its error state is cleared", () => {
    state.serverError = { message: "Undo failed" };
    expect(renderToString(h(App, {}))).toContain("Command failed");

    state.serverError = null;
    expect(renderToString(h(App, {}))).not.toContain("Command failed");
  });

  it("shows the missing resource in the task placeholder pane", () => {
    const owner = {
      ...makeTaskState(1, false, false, "Original session"),
      status: "completed" as const,
    };
    const task = {
      ...makeTaskState(2),
      status: "completed" as const,
      parentTid: 1,
      resourceKind: "codex_thread" as const,
      resourceMissing: true,
      historyLoaded: true,
    };
    state.activeTaskId = "2";
    state.tasks = new Map([
      [owner.uuid, owner],
      [task.uuid, task],
    ]);
    state.getByTid.mockImplementation((tid: number) =>
      tid === 1 ? owner : task,
    );

    const root = document.createElement("div");
    root.innerHTML = renderToString(h(App, {}));
    const pane = root.querySelector(".session-empty");
    expect(pane?.textContent).toContain(
      "This child thread no longer exists in Codex.",
    );
    expect(
      pane?.querySelector('[data-testid="resource-owner-link"]')?.textContent,
    ).toContain("Original session");
    expect(componentProps.sessionView.some(({ tid }) => tid === 2)).toBe(false);
  });

  it.each([false, true])(
    "renders the attached draft and reflects worker killability %s",
    (canKill) => {
      const pending = {
        ...makeTaskState(
          71,
          false,
          false,
          undefined,
          false,
          "workspace",
          "/project",
        ),
        uuid: "pending-draft",
        canKill,
        killScope: canKill ? "test process" : undefined,
        status: "pending" as const,
        serverDraft: "controlled draft",
        entryPoint: "entry",
        agentName: "agent",
      };
      state.tasks = new Map([[pending.uuid, pending]]);
      state.activeWorkspace = "workspace";
      state.activeProject = "project";
      state.draftView = {
        kind: "resolved",
        title: "",
        overrides: {},
        settingsLocked: false,
        errors: [],
        serverSettings: {
          title: "",
          overrides: {},
          entryPoint: null,
          agent: null,
        },
        onTitleChange: vi.fn(),
        onOverridesChange: vi.fn(),
        requestPrompts: vi.fn(),
        editorId: "composition:test" as const,
        viewKey: "composition:test",
        workspace: "workspace",
        projectName: "project",
        projectPath: "/project",
        remoteTid: 71,
        text: "controlled draft",
        entryPoint: "entry",
        agent: "agent",
        lifecycle: "present",
        disabled: false,
        metadataReady: true,
        submitReady: true,
        composerResetToken: 0,
        onTextChange: vi.fn(),
        onRemoveAttachment: vi.fn(),
        onEntryPointChange: vi.fn(),
        onAgentChange: vi.fn(),
        onSubmit: vi.fn(),
      } satisfies DraftViewSnapshot;

      const html = renderToString(h(App, {}));

      expect(html).toContain(">controlled draft</textarea>");
      expect(html).not.toContain("Loading task");
      expect(html.match(/input-textarea/g) ?? []).toHaveLength(1);
      expect(html.includes("btn-banner-stop")).toBe(canKill);
      expect(html.includes('title="test process"')).toBe(canKill);
    },
  );

  function setupNumericRouteDraft(manage: boolean) {
    const pending = {
      ...makeTaskState(
        95,
        false,
        false,
        undefined,
        false,
        "workspace",
        "/project",
      ),
      actionRefusals: {
        ...testTaskActionRefusals,
        manage: manage ? null : "Task management is unavailable",
        archive: manage ? null : "Archiving is unavailable",
      },
      uuid: "pending-draft",
      status: "pending" as const,
      serverDraft: "controlled draft",
      entryPoint: "entry",
      agentName: "agent",
    };
    state.tasks = new Map([[pending.uuid, pending]]);
    state.activeTaskId = "95";
    state.entryPoints = [
      {
        name: "listed",
        task_type: "blank",
        default_agent: "claude",
        allowed_agents: ["claude", "codex"],
        description: "",
        model_class: "",
        read_only: false,
      },
    ];
    state.activeWorkspace = "workspace";
    state.activeProject = "project";
    state.draftView = {
      kind: "resolved",
      title: "",
      overrides: {},
      settingsLocked: false,
      titleLocked: false,
      errors: [],
      serverSettings: {
        title: "",
        overrides: {},
        entryPoint: null,
        agent: null,
      },
      onTitleChange: vi.fn(),
      onOverridesChange: vi.fn(),
      requestPrompts: vi.fn(),
      editorId: "task:95" as const,
      viewKey: "task:95",
      workspace: "workspace",
      projectName: "project",
      projectPath: "/project",
      remoteTid: 95,
      text: "controlled draft",
      entryPoint: "entry",
      agent: "agent",
      lifecycle: "present",
      disabled: false,
      metadataReady: true,
      submitReady: false,
      composerResetToken: 0,
      onTextChange: vi.fn(),
      onRemoveAttachment: vi.fn(),
      onEntryPointChange: vi.fn(),
      onAgentChange: vi.fn(),
      onSubmit: vi.fn(),
    } satisfies DraftViewSnapshot;
  }

  const barCases = [
    {
      name: "paused sleeping",
      task: { paused: true, status: "sleeping" },
      taskEnd: true,
      taskArchive: false,
      draftArchive: false,
      archiveRefusal: "Task is paused",
    },
    {
      name: "paused waiting",
      task: { paused: true, alive: true, status: "waiting" },
      taskEnd: true,
      taskArchive: false,
      draftArchive: false,
      archiveRefusal: "Task is paused",
    },
    {
      name: "paused with Stop refused",
      task: { paused: true, alive: true },
      stopRefusal: "Task is paused",
      taskEnd: false,
      taskArchive: false,
      draftArchive: false,
      archiveRefusal: "Task is paused",
    },
    {
      name: "running without Stop",
      task: { alive: true },
      stopRefusal: "This agent does not support ending sessions",
      taskEnd: false,
      taskArchive: false,
      draftArchive: false,
    },
    {
      name: "ending",
      stopRefusal: "The session is already ending",
      task: { alive: true, ending: true },
      taskEnd: false,
      taskArchive: false,
      draftArchive: false,
    },
    {
      name: "stopped with loaded history",
      task: {},
      taskEnd: null,
      taskArchive: true,
      draftArchive: true,
    },
    {
      name: "stopped with unloaded history",
      task: { historyLoaded: false },
      taskEnd: null,
      taskArchive: false,
      draftArchive: true,
    },
    {
      name: "stopped with a killable child",
      task: {},
      child: true,
      taskEnd: null,
      taskArchive: null,
      draftArchive: null,
    },
    {
      name: "empty pending task",
      task: { status: "pending" },
      taskEnd: null,
      taskArchive: null,
      draftArchive: true,
    },
    {
      name: "archive refused",
      task: {},
      archiveRefusal: "Archiving is unavailable",
      taskEnd: null,
      taskArchive: false,
      draftArchive: false,
    },
  ] satisfies Array<{
    name: string;
    task: Partial<TaskState>;
    taskEnd: boolean | null;
    taskArchive: boolean | null;
    draftArchive: boolean | null;
    stopRefusal?: string;
    archiveRefusal?: string;
    child?: boolean;
  }>;

  it.each(
    (["task", "draft"] as const).flatMap((pane) =>
      barCases.map((scenario) => ({ pane, ...scenario })),
    ),
  )(
    "checks End and Archive buttons and shortcuts on the $pane pane with $name",
    async (scenario) => {
      const { pane } = scenario;
      const draft = pane === "draft";
      const tid = draft ? 95 : 7;
      const previousUrl = location.href;
      const previousState: unknown = history.state;
      onTestFinished(() => {
        history.replaceState(previousState, "", previousUrl);
      });
      history.replaceState(null, "", `/task/${tid}`);
      state.realNavigation = true;

      if (draft) setupNumericRouteDraft(true);
      else state.hasNewTaskRow = false;
      const task = {
        ...(draft
          ? state.tasks.get("pending-draft")!
          : { ...makeTaskState(tid), status: "completed" as const }),
        historyLoaded: true,
        ...scenario.task,
        actionRefusals: {
          ...testTaskActionRefusals,
          stop: scenario.stopRefusal ?? null,
          archive: scenario.archiveRefusal ?? null,
        },
      };
      state.tasks = new Map([[task.uuid, task]]);
      if (scenario.child) {
        const child = {
          ...makeTaskState(8),
          parentTid: tid,
          alive: true,
          canKill: true,
        };
        state.tasks.set(child.uuid, child);
      }
      const root = roots.create();
      roots.render(h(App, {}), root);

      const enabled = (selector: string) => {
        const button = root.querySelector<HTMLButtonElement>(selector);
        return button === null ? null : !button.disabled;
      };
      const end = enabled(".btn-banner-end");
      const archive = enabled(".btn-banner-archive");
      expect(end).toBe(draft ? null : scenario.taskEnd);
      expect(archive).toBe(
        draft ? scenario.draftArchive : scenario.taskArchive,
      );
      if (scenario.child) {
        expect(root.querySelector(".btn-banner-stop")).not.toBeNull();
      }

      await act(() => {
        for (const key of ["E", "A"]) {
          document.dispatchEvent(
            new KeyboardEvent("keydown", {
              key,
              ctrlKey: true,
              shiftKey: true,
              bubbles: true,
            }),
          );
        }
      });
      if (scenario.taskEnd === true)
        expect(state.closeStdin).toHaveBeenCalledExactlyOnceWith(task.uuid);
      else expect(state.closeStdin).not.toHaveBeenCalled();
      if (scenario.archiveRefusal === undefined)
        expect(state.setArchived).toHaveBeenCalledExactlyOnceWith(tid, true);
      else expect(state.setArchived).not.toHaveBeenCalled();
    },
  );

  it.each([false, true])(
    "gates the persisted draft Archive action when manage is %s",
    async (manage) => {
      setupNumericRouteDraft(manage);
      const container = roots.create();
      await act(() => {
        render(h(App, {}), container);
      });
      const archive = container.querySelector<HTMLButtonElement>(
        ".btn-banner-archive",
      );
      if (manage) {
        expect(archive?.getAttribute("aria-label")).toBe("Archive");
        await act(() => {
          archive!.click();
        });
        expect(state.setArchived).toHaveBeenCalledExactlyOnceWith(95, true);
      } else {
        expect(archive).toMatchObject({ disabled: true });
      }
    },
  );

  it("keeps the numeric-route draft editable with Submit disabled by the catalog", async () => {
    setupNumericRouteDraft(true);
    const container = roots.create();
    await act(() => {
      render(h(App, {}), container);
    });
    const inputs =
      container.querySelectorAll<HTMLTextAreaElement>(".input-textarea");
    expect(inputs).toHaveLength(1);
    expect(inputs[0]?.value).toBe("controlled draft");
    expect(inputs[0]?.disabled).toBe(false);
    expect(
      container.querySelector<HTMLButtonElement>(".btn-send")?.disabled,
    ).toBe(true);
    expect(container.querySelector(".task-type-row.selected")).toBeNull();
    expect(container.textContent).not.toContain("Loading task");
  });

  it("does not hydrate an ordinary composer from a submitted controlled peer update", async () => {
    const controlledSubmit = vi.fn();
    const controlledTask = {
      actionRefusals: testTaskActionRefusals,
      ...makeTaskState(
        71,
        false,
        false,
        undefined,
        false,
        "workspace",
        "/project",
      ),
      uuid: "controlled-task",
      status: "pending" as const,
      serverDraft: "peer B",
      entryPoint: "entry",
      agentName: "agent",
    };
    state.tasks = new Map([[controlledTask.uuid, controlledTask]]);
    state.activeTaskId = "71";
    state.activeWorkspace = "workspace";
    state.activeProject = "project";
    state.draftView = {
      kind: "resolved",
      title: "",
      overrides: {},
      settingsLocked: false,
      titleLocked: false,
      errors: [],
      serverSettings: {
        title: "",
        overrides: {},
        entryPoint: null,
        agent: null,
      },
      onTitleChange: vi.fn(),
      onOverridesChange: vi.fn(),
      requestPrompts: vi.fn(),
      editorId: "composition:test" as const,
      viewKey: "composition:test",
      workspace: "workspace",
      projectName: "project",
      projectPath: "/project",
      remoteTid: 71,
      text: "peer B",
      entryPoint: "entry",
      agent: "agent",
      lifecycle: "present",
      disabled: false,
      metadataReady: true,
      submitReady: true,
      composerResetToken: 0,
      onTextChange: vi.fn(),
      onRemoveAttachment: vi.fn(),
      onEntryPointChange: vi.fn(),
      onAgentChange: vi.fn(),
      onSubmit: controlledSubmit,
    } satisfies DraftViewSnapshot;
    const container = roots.create();

    await act(() => {
      render(h(App, {}), container);
    });
    expect(
      container.querySelector<HTMLTextAreaElement>("textarea")?.value,
    ).toBe("peer B");
    await act(() => {
      container.querySelector<HTMLButtonElement>(".btn-send")!.click();
    });
    expect(controlledSubmit).toHaveBeenCalledWith([]);

    const ordinaryTask = {
      actionRefusals: testTaskActionRefusals,
      ...makeTaskState(
        71,
        true,
        false,
        undefined,
        true,
        "workspace",
        "/project",
        undefined,
        undefined,
        "active",
      ),
      uuid: "ordinary-task",
    };
    state.tasks = new Map([[ordinaryTask.uuid, ordinaryTask]]);
    state.draftView = null;
    await act(() => {
      render(h(App, {}), container);
    });
    expect(
      container.querySelector<HTMLTextAreaElement>("textarea")?.value,
    ).toBe("");

    await act(() => {
      render(null, container);
      render(h(App, {}), container);
    });
    expect(
      container.querySelector<HTMLTextAreaElement>("textarea")?.value,
    ).toBe("");
  });

  it("shows numeric loading while a known pending task is not renderable", () => {
    const pending = {
      actionRefusals: testTaskActionRefusals,
      ...makeTaskState(
        72,
        false,
        false,
        undefined,
        false,
        "workspace",
        "/project",
      ),
      uuid: "deferred-pending-draft",
      status: "pending" as const,
      serverDraft: "persisted draft",
      entryPoint: "entry",
      agentName: "agent",
    };
    state.tasks = new Map([[pending.uuid, pending]]);
    state.activeTaskId = "72";
    state.activeWorkspace = "workspace";
    state.activeProject = "project";

    const html = renderToString(h(App, {}));

    expect(html).toContain("Loading task…");
    expect(html).not.toContain("input-textarea");
  });

  it("stops retaining an evicted pane while keeping both route tasks", async () => {
    state.ui = {
      performance: {
        rendered_tasks: { target: 2, unrender_after_ms: 0, idle_delay_ms: 0 },
      },
    };
    const tasks = [71, 72, 73].map((tid) => ({
      ...makeTaskState(tid),
      historyLoaded: true,
      status: "completed" as const,
    }));
    state.tasks = new Map(tasks.map((task) => [task.uuid, task]));
    const container = roots.create();

    state.activeTaskId = "71";
    await act(() => {
      render(h(App, {}), container);
    });
    expect(state.retainHistory.mock.lastCall?.[0]).toEqual(new Set([71]));

    state.activeTaskId = "72";
    state.browserTaskId = "73";
    await act(() => {
      render(h(App, {}), container);
    });
    expect(state.retainHistory).toHaveBeenCalledWith(new Set([71, 72, 73]));
    await actPoll({
      description: "evicted pane removed from retained history",
      ready: () => !state.retainHistory.mock.lastCall?.[0].has(71),
    });
    expect(state.retainHistory.mock.lastCall?.[0]).toEqual(new Set([72, 73]));
  });

  it("keeps the same controlled editor mounted through numeric promotion", async () => {
    const readers: FileReader[] = [];
    const readAsDataURL = vi
      .spyOn(FileReader.prototype, "readAsDataURL")
      .mockImplementation(function (this: FileReader) {
        readers.push(this);
      });
    const completeNextReader = () => {
      const reader = readers.shift();
      reader?.onload?.({
        target: { result: "data:image/png;base64,aW1hZ2U=" },
      } as ProgressEvent<FileReader>);
    };
    const pasteImage = (textarea: HTMLTextAreaElement) => {
      const file = new File(["image"], "image.png", { type: "image/png" });
      const event = new Event("paste", { bubbles: true }) as ClipboardEvent;
      Object.defineProperty(event, "clipboardData", {
        value: {
          items: [
            {
              kind: "file",
              type: "image/png",
              getAsFile: () => file,
            },
          ],
        },
        enumerable: true,
      });
      textarea.dispatchEvent(event);
    };
    const rootDraft = {
      kind: "resolved",
      title: "",
      overrides: {},
      settingsLocked: false,
      titleLocked: false,
      errors: [],
      serverSettings: {
        title: "",
        overrides: {},
        entryPoint: null,
        agent: null,
      },
      onTitleChange: vi.fn(),
      onOverridesChange: vi.fn(),
      requestPrompts: vi.fn(),
      editorId: "composition:test" as const,
      viewKey: "composition:test",
      workspace: "workspace",
      projectName: "project",
      projectPath: "/project",
      remoteTid: null,
      text: "draft A",
      entryPoint: "entry",
      agent: "agent",
      lifecycle: "creating",
      disabled: false,
      metadataReady: true,
      submitReady: true,
      composerResetToken: 11,
      onTextChange: vi.fn(),
      onRemoveAttachment: vi.fn(),
      onEntryPointChange: vi.fn(),
      onAgentChange: vi.fn(),
      onSubmit: vi.fn(),
    } satisfies DraftViewSnapshot;

    try {
      state.activeWorkspace = "workspace";
      state.activeProject = "project";
      state.draftView = rootDraft;
      const container = roots.create();
      await act(() => {
        render(h(App, {}), container);
      });

      const beforeInputBox =
        container.querySelector<HTMLElement>(".input-box")!;
      const beforeTextarea =
        container.querySelector<HTMLTextAreaElement>("textarea")!;
      await act(() => {
        pasteImage(beforeTextarea);
      });
      await waitFor(() => {
        expect(readers.length).toBeGreaterThan(0);
      });
      await actStep(() => {
        completeNextReader();
      });
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
      });
      await act(() => {
        pasteImage(beforeTextarea);
      });
      await waitFor(() => {
        expect(readers.length).toBeGreaterThan(0);
      });

      const pending = {
        actionRefusals: testTaskActionRefusals,
        ...makeTaskState(
          71,
          false,
          false,
          undefined,
          false,
          "workspace",
          "/project",
        ),
        uuid: "pending-draft",
        status: "pending" as const,
        serverDraft: "draft A",
        entryPoint: "entry",
        agentName: "agent",
      };
      state.tasks = new Map([[pending.uuid, pending]]);
      state.activeTaskId = "71";
      state.draftView = {
        ...rootDraft,
        remoteTid: 71,
        lifecycle: "present",
      };
      await act(() => {
        render(h(App, {}), container);
      });

      expect(state.retainHistory.mock.lastCall?.[0]).toEqual(new Set([71]));
      expect(container.querySelector(".input-box")).toBe(beforeInputBox);
      expect(container.querySelector("textarea")).toBe(beforeTextarea);
      expect(container.querySelectorAll("textarea")).toHaveLength(1);
      expect(container.querySelector(".session-empty")).toBeNull();
      expect(container.textContent).not.toContain("Loading task…");
      expect(container.querySelectorAll(".image-preview")).toHaveLength(1);

      await actStep(() => {
        completeNextReader();
      });
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(2);
      });

      state.activeTaskId = null;
      state.draftView = {
        ...rootDraft,
        editorId: "composition:successor",
        viewKey: "composition:successor",
        lifecycle: "idle",
        text: "",
      };
      await act(() => {
        render(h(App, {}), container);
      });
      expect(container.querySelector("textarea")).not.toBe(beforeTextarea);
      expect(
        container.querySelector<HTMLTextAreaElement>("textarea")?.value,
      ).toBe("");
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
    } finally {
      readAsDataURL.mockRestore();
    }
  });

  it("keeps the project composer editable through temporary metadata loss", async () => {
    const readers: FileReader[] = [];
    const readAsDataURL = vi
      .spyOn(FileReader.prototype, "readAsDataURL")
      .mockImplementation(function (this: FileReader) {
        readers.push(this);
      });
    const completeNextReader = () => {
      const reader = readers.shift();
      reader?.onload?.({
        target: { result: "data:image/png;base64,aW1hZ2U=" },
      } as ProgressEvent<FileReader>);
    };
    const pasteImage = (textarea: HTMLTextAreaElement) => {
      const file = new File(["image"], "image.png", { type: "image/png" });
      const event = new Event("paste", { bubbles: true }) as ClipboardEvent;
      Object.defineProperty(event, "clipboardData", {
        value: {
          items: [
            {
              kind: "file",
              type: "image/png",
              getAsFile: () => file,
            },
          ],
        },
        enumerable: true,
      });
      textarea.dispatchEvent(event);
    };
    const projectDraft = {
      kind: "resolved" as const,
      title: "",
      overrides: {},
      settingsLocked: false,
      titleLocked: false,
      errors: [],
      serverSettings: {
        title: "",
        overrides: {},
        entryPoint: null,
        agent: null,
      },
      onTitleChange: vi.fn(),
      onOverridesChange: vi.fn(),
      requestPrompts: vi.fn(),
      editorId: "composition:test" as const,
      viewKey: "composition:test",
      workspace: "workspace",
      projectName: "project",
      projectPath: "/project",
      remoteTid: null,
      text: "retain B",
      entryPoint: "entry",
      agent: "agent",
      lifecycle: "creating" as const,
      disabled: false,
      metadataReady: true,
      submitReady: true,
      composerResetToken: 15,
      onTextChange: vi.fn(),
      onRemoveAttachment: vi.fn(),
      onEntryPointChange: vi.fn(),
      onAgentChange: vi.fn(),
      onSubmit: vi.fn(),
    } satisfies DraftViewSnapshot;

    try {
      state.activeWorkspace = "workspace";
      state.activeProject = "project";
      state.entryPoints = [
        {
          name: "entry",
          task_type: "entry",
          default_agent: "claude",
          allowed_agents: ["claude", "codex"],
          description: "Project entry",
          model_class: "general",
          read_only: false,
        },
      ];
      state.agents = [
        agentInfoEntry({
          name: "agent",
          driver: "claude",
          supports_steering: true,
          availability: "available",
        }),
      ];
      state.draftView = projectDraft;
      const container = roots.create();
      await act(() => {
        render(h(App, {}), container);
      });

      const beforeInputBox =
        container.querySelector<HTMLElement>(".input-box")!;
      const beforeTextarea =
        container.querySelector<HTMLTextAreaElement>("textarea")!;
      await act(() => {
        pasteImage(beforeTextarea);
      });
      await waitFor(() => {
        expect(readers.length).toBeGreaterThan(0);
      });
      await actStep(() => {
        completeNextReader();
        pasteImage(beforeTextarea);
      });
      await waitFor(() => {
        expect(readers.length).toBeGreaterThan(0);
      });
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
      });

      state.draftView = {
        ...projectDraft,
        metadataReady: false,
        submitReady: false,
      };
      await act(() => {
        render(h(App, {}), container);
      });

      expect(container.querySelector(".input-box")).toBe(beforeInputBox);
      expect(container.querySelector("textarea")).toBe(beforeTextarea);
      expect(container.querySelectorAll("textarea")).toHaveLength(1);
      expect(beforeTextarea.disabled).toBe(false);
      expect(
        container.querySelector<HTMLButtonElement>(".btn-send")?.disabled,
      ).toBe(true);
      expect(
        container.querySelector<HTMLSelectElement>(".agent-picker")?.disabled,
      ).toBe(true);
      expect(container.querySelector(".session-empty")).toBeNull();
      expect(container.textContent).not.toContain("Loading task…");
      expect(
        container.querySelector(".task-type-row.selected .task-type-name")
          ?.textContent,
      ).toBe("entry");
      expect(
        container.querySelector<HTMLSelectElement>(".agent-picker")?.value,
      ).toBe("agent");
      await actStep(() => {
        completeNextReader();
      });
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(2);
      });

      state.draftView = projectDraft;
      await act(() => {
        render(h(App, {}), container);
      });

      expect(container.querySelector(".input-box")).toBe(beforeInputBox);
      expect(container.querySelector("textarea")).toBe(beforeTextarea);
      expect(beforeTextarea.disabled).toBe(false);
      expect(container.querySelectorAll(".image-preview")).toHaveLength(2);
    } finally {
      readAsDataURL.mockRestore();
    }
  });

  it("detaches a cached draft for unrelated metadata-gap routes", async () => {
    const readers: FileReader[] = [];
    const readAsDataURL = vi
      .spyOn(FileReader.prototype, "readAsDataURL")
      .mockImplementation(function (this: FileReader) {
        readers.push(this);
      });
    const completeNextReader = () => {
      const reader = readers.shift();
      reader?.onload?.({
        target: { result: "data:image/png;base64,aW1hZ2U=" },
      } as ProgressEvent<FileReader>);
    };
    const pasteImage = (textarea: HTMLTextAreaElement) => {
      const file = new File(["image"], "image.png", { type: "image/png" });
      const event = new Event("paste", { bubbles: true }) as ClipboardEvent;
      Object.defineProperty(event, "clipboardData", {
        value: {
          items: [
            {
              kind: "file",
              type: "image/png",
              getAsFile: () => file,
            },
          ],
        },
        enumerable: true,
      });
      textarea.dispatchEvent(event);
    };
    const cachedDraft = {
      kind: "resolved" as const,
      title: "",
      overrides: {},
      settingsLocked: false,
      titleLocked: false,
      errors: [],
      serverSettings: {
        title: "",
        overrides: {},
        entryPoint: null,
        agent: null,
      },
      onTitleChange: vi.fn(),
      onOverridesChange: vi.fn(),
      requestPrompts: vi.fn(),
      editorId: "composition:test" as const,
      viewKey: "composition:test",
      workspace: "workspace",
      projectName: "project",
      projectPath: "/project",
      remoteTid: null,
      text: "retain A across metadata-gap navigation",
      entryPoint: "entry A",
      agent: "agent A",
      lifecycle: "creating" as const,
      disabled: false,
      metadataReady: false,
      submitReady: false,
      composerResetToken: 19,
      onTextChange: vi.fn(),
      onRemoveAttachment: vi.fn(),
      onEntryPointChange: vi.fn(),
      onAgentChange: vi.fn(),
      onSubmit: vi.fn(),
    } satisfies DraftViewSnapshot;
    const realTaskB = {
      actionRefusals: testTaskActionRefusals,
      ...makeTaskState(
        72,
        true,
        false,
        undefined,
        true,
        "workspace",
        "/project",
        undefined,
        undefined,
        "active",
      ),
      uuid: "real-task-b",
    };
    const pendingTaskB = {
      actionRefusals: testTaskActionRefusals,
      ...makeTaskState(
        72,
        false,
        false,
        undefined,
        false,
        "workspace",
        "/project",
      ),
      uuid: "pending-task-b",
      status: "pending" as const,
      serverDraft: "unowned pending B",
      entryPoint: "entry B",
      agentName: "agent B",
    };

    try {
      state.activeWorkspace = "workspace";
      state.activeProject = "project";
      state.entryPoints = [
        {
          name: "entry A",
          task_type: "entry-a",
          default_agent: "claude",
          allowed_agents: ["claude", "codex"],
          description: "A entry point",
          model_class: "general",
          read_only: false,
        },
      ];
      state.agents = [
        agentInfoEntry({
          name: "agent A",
          driver: "claude",
          supports_steering: true,
          availability: "available",
        }),
      ];
      state.draftView = cachedDraft;
      const container = roots.create();
      await act(() => {
        render(h(App, {}), container);
      });

      const rootTextarea =
        container.querySelector<HTMLTextAreaElement>("textarea")!;
      await act(() => {
        pasteImage(rootTextarea);
      });
      await waitFor(() => {
        expect(readers.length).toBeGreaterThan(0);
      });
      await actStep(() => {
        completeNextReader();
        pasteImage(rootTextarea);
      });
      await waitFor(() => {
        expect(readers.length).toBeGreaterThan(0);
      });
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
      });

      state.activeTaskId = "72";
      state.tasks = new Map([[realTaskB.uuid, realTaskB]]);
      state.draftView = null;
      await actStep(() => {
        render(h(App, {}), container);
        completeNextReader();
      });

      expect(container.querySelectorAll(".input-box")).toHaveLength(1);
      expect(container.querySelectorAll("textarea")).toHaveLength(1);
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
      expect(container.textContent).not.toContain(
        "retain A across metadata-gap navigation",
      );
      expect(container.querySelector(".session-empty")).toBeNull();

      state.tasks = new Map([[pendingTaskB.uuid, pendingTaskB]]);
      await act(() => {
        render(h(App, {}), container);
      });

      expect(container.querySelectorAll(".input-box")).toHaveLength(0);
      expect(container.querySelectorAll("textarea")).toHaveLength(0);
      expect(container.querySelector(".session-empty")?.textContent).toContain(
        "Loading task…",
      );

      state.activeTaskId = null;
      state.draftView = cachedDraft;
      await act(() => {
        render(h(App, {}), container);
      });

      expect(container.querySelectorAll("textarea")).toHaveLength(1);
      expect(
        container.querySelector<HTMLTextAreaElement>("textarea")?.value,
      ).toBe("retain A across metadata-gap navigation");
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(2);
      });
      expect(
        container.querySelector(".task-type-row.selected .task-type-name")
          ?.textContent,
      ).toBe("entry A");
      expect(
        container.querySelector<HTMLSelectElement>(".agent-picker")?.value,
      ).toBe("agent A");
      expect(
        container.querySelector<HTMLTextAreaElement>("textarea")?.disabled,
      ).toBe(false);
      expect(
        container.querySelector<HTMLButtonElement>(".btn-send")?.disabled,
      ).toBe(true);

      state.draftView = {
        ...cachedDraft,
        disabled: false,
        metadataReady: true,
        submitReady: true,
      };
      await act(() => {
        render(h(App, {}), container);
      });

      expect(
        container.querySelector<HTMLTextAreaElement>("textarea")?.disabled,
      ).toBe(false);
      expect(container.querySelectorAll(".image-preview")).toHaveLength(2);
    } finally {
      readAsDataURL.mockRestore();
    }
  });

  it("eagerly clears controlled images on connection reset", async () => {
    const readers: FileReader[] = [];
    const readAsDataURL = vi
      .spyOn(FileReader.prototype, "readAsDataURL")
      .mockImplementation(function (this: FileReader) {
        readers.push(this);
      });
    const complete = (reader: FileReader) => {
      reader.onload?.({
        target: { result: "data:image/png;base64,aW1hZ2U=" },
      } as ProgressEvent<FileReader>);
    };
    const pasteImage = (textarea: HTMLTextAreaElement) => {
      const file = new File(["image"], "image.png", { type: "image/png" });
      const event = new Event("paste", { bubbles: true }) as ClipboardEvent;
      Object.defineProperty(event, "clipboardData", {
        value: {
          items: [
            {
              kind: "file",
              type: "image/png",
              getAsFile: () => file,
            },
          ],
        },
        enumerable: true,
      });
      textarea.dispatchEvent(event);
    };
    const submitA = vi.fn();
    const draftA = {
      kind: "resolved" as const,
      title: "",
      overrides: {},
      settingsLocked: false,
      titleLocked: false,
      errors: [],
      serverSettings: {
        title: "",
        overrides: {},
        entryPoint: null,
        agent: null,
      },
      onTitleChange: vi.fn(),
      onOverridesChange: vi.fn(),
      requestPrompts: vi.fn(),
      editorId: "composition:test" as const,
      viewKey: "composition:test",
      workspace: "workspace",
      projectName: "project-a",
      projectPath: "/project-a",
      remoteTid: null,
      text: "draft A",
      entryPoint: "entry",
      agent: "agent",
      lifecycle: "creating" as const,
      disabled: false,
      metadataReady: true,
      submitReady: true,
      composerResetToken: 0,
      onTextChange: vi.fn(),
      onRemoveAttachment: vi.fn(),
      onEntryPointChange: vi.fn(),
      onAgentChange: vi.fn(),
      onSubmit: submitA,
    } satisfies DraftViewSnapshot;
    const draftB = {
      ...draftA,
      editorId: "composition:test-b" as const,
      viewKey: "composition:test-b",
      projectName: "project-b",
      projectPath: "/project-b",
      text: "draft B",
      onSubmit: vi.fn(),
    } satisfies DraftViewSnapshot;

    const container = roots.create();
    const renderApp = async () => {
      await act(() => {
        render(h(App, {}), container);
      });
    };

    try {
      state.activeWorkspace = "workspace";
      state.activeProject = "project-a";
      state.entryPoints = [
        {
          name: "entry",
          task_type: "entry",
          default_agent: "claude",
          allowed_agents: ["claude", "codex"],
          description: "Project entry",
          model_class: "general",
          read_only: false,
        },
      ];
      state.agents = [
        agentInfoEntry({
          name: "agent",
          driver: "claude",
          supports_steering: true,
          availability: "available",
        }),
      ];
      state.draftView = draftA;
      await renderApp();

      const imageStore = controlledImageStore.current!;
      expect(imageStore.entries.size).toBe(1);
      const aEntry = imageStore.entries.get(draftA.editorId)!;

      const aTextarea =
        container.querySelector<HTMLTextAreaElement>("textarea")!;
      await act(() => {
        pasteImage(aTextarea);
      });
      await waitFor(() => {
        expect(readers).toHaveLength(1);
      });
      await actStep(() => {
        complete(readers[0]!);
        pasteImage(aTextarea);
      });
      await waitFor(() => {
        expect(readers).toHaveLength(2);
      });
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
      });
      const heldAcrossHome = readers[1]!;
      expect(aEntry.images).toHaveLength(1);

      state.activeProject = null;
      state.draftView = null;
      await renderApp();
      expect(imageStore.entries.get(draftA.editorId)).toBe(aEntry);
      expect(aEntry.images).toHaveLength(1);

      state.activeProject = "project-a";
      state.draftView = draftA;
      await actStep(() => {
        render(h(App, {}), container);
        complete(heldAcrossHome);
      });
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(2);
      });
      expect(aEntry.images).toHaveLength(2);

      await act(() => {
        const current =
          container.querySelector<HTMLTextAreaElement>("textarea")!;
        pasteImage(current);
      });
      await waitFor(() => {
        expect(readers).toHaveLength(3);
      });
      const heldAcrossReset = readers[2]!;

      state.activeProject = "project-b";
      state.draftView = draftB;
      await renderApp();
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
      expect(imageStore.entries.get(draftA.editorId)).toBe(aEntry);
      expect(aEntry.images).toHaveLength(2);

      const bTextarea =
        container.querySelector<HTMLTextAreaElement>("textarea")!;
      await act(() => {
        pasteImage(bTextarea);
      });
      await waitFor(() => {
        expect(readers).toHaveLength(4);
      });
      await actStep(() => {
        complete(readers[3]!);
      });
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
      });
      const bEntry = imageStore.entries.get(draftB.editorId)!;
      expect(imageStore.entries.size).toBe(2);
      expect(bEntry.images).toHaveLength(1);

      state.draftView = {
        ...draftB,
        disabled: true,
        composerResetToken: 1,
      };
      state.connected = false;
      await renderApp();
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
      expect(imageStore.entries.size).toBe(0);
      expect(aEntry.images).toEqual([]);
      expect(bEntry.images).toEqual([]);

      const aResetGeneration = aEntry.generation;
      const bResetGeneration = bEntry.generation;
      await renderApp();
      expect(imageStore.entries.size).toBe(0);
      expect(aEntry.generation).toBe(aResetGeneration);
      expect(bEntry.generation).toBe(bResetGeneration);

      // No completion signal is exposed for the reset editor's stale read.
      await actStep(() => {
        complete(heldAcrossReset);
      });
      expect(imageStore.entries.size).toBe(0);
      expect(aEntry.images).toEqual([]);

      const freshSubmit = vi.fn();
      const freshDraft = {
        ...draftA,
        editorId: "composition:after-reset",
        viewKey: "composition:after-reset",
        text: "fresh A",
        composerResetToken: 1,
        onSubmit: freshSubmit,
      } satisfies DraftViewSnapshot;
      state.connected = true;
      state.activeProject = "project-a";
      state.draftView = freshDraft;
      await renderApp();
      const freshEntry = imageStore.entries.get(freshDraft.editorId)!;
      expect(freshEntry).not.toBe(aEntry);
      expect(freshEntry.resetToken).toBe(1);
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);

      await act(() => {
        container.querySelector<HTMLButtonElement>(".btn-send")!.click();
      });
      expect(freshSubmit).not.toHaveBeenCalled();

      await act(() => {
        const current =
          container.querySelector<HTMLTextAreaElement>("textarea")!;
        pasteImage(current);
      });
      await waitFor(() => {
        expect(readers).toHaveLength(5);
      });
      await actStep(() => {
        complete(readers[4]!);
      });
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
      });

      state.draftView = {
        ...state.draftView,
        disabled: true,
        composerResetToken: 2,
      };
      state.connected = false;
      await renderApp();
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
      expect(imageStore.entries.size).toBe(0);

      const freshResetGeneration = freshEntry.generation;
      await renderApp();
      expect(imageStore.entries.size).toBe(0);
      expect(freshEntry.generation).toBe(freshResetGeneration);
    } finally {
      readAsDataURL.mockRestore();
    }
  });

  it("keeps attachments scoped to each persisted numeric editor", async () => {
    const readers: FileReader[] = [];
    const readAsDataURL = vi
      .spyOn(FileReader.prototype, "readAsDataURL")
      .mockImplementation(function (this: FileReader) {
        readers.push(this);
      });
    const completeNextReader = () => {
      const reader = readers.shift();
      reader?.onload?.({
        target: { result: "data:image/png;base64,aW1hZ2U=" },
      } as ProgressEvent<FileReader>);
    };
    const pasteImage = (textarea: HTMLTextAreaElement) => {
      const file = new File(["image"], "image.png", { type: "image/png" });
      const event = new Event("paste", { bubbles: true }) as ClipboardEvent;
      Object.defineProperty(event, "clipboardData", {
        value: {
          items: [
            {
              kind: "file",
              type: "image/png",
              getAsFile: () => file,
            },
          ],
        },
        enumerable: true,
      });
      textarea.dispatchEvent(event);
    };
    const persistedA = {
      actionRefusals: testTaskActionRefusals,
      ...makeTaskState(
        71,
        false,
        false,
        undefined,
        false,
        "workspace",
        "/project",
      ),
      uuid: "persisted-a",
      status: "pending" as const,
      serverDraft: "persisted draft A",
      entryPoint: "entry A",
      agentName: "agent A",
    };
    const persistedB = {
      actionRefusals: testTaskActionRefusals,
      ...makeTaskState(
        72,
        false,
        false,
        undefined,
        false,
        "workspace",
        "/project",
      ),
      uuid: "persisted-b",
      status: "pending" as const,
      serverDraft: "persisted draft B",
      entryPoint: "entry B",
      agentName: "agent B",
    };
    const projectDraft = {
      kind: "resolved" as const,
      title: "",
      overrides: {},
      settingsLocked: false,
      titleLocked: false,
      errors: [],
      serverSettings: {
        title: "",
        overrides: {},
        entryPoint: null,
        agent: null,
      },
      onTitleChange: vi.fn(),
      onOverridesChange: vi.fn(),
      requestPrompts: vi.fn(),
      workspace: "workspace",
      projectName: "project",
      projectPath: "/project",
      lifecycle: "present" as const,
      disabled: false,
      metadataReady: true,
      submitReady: true,
      onTextChange: vi.fn(),
      onRemoveAttachment: vi.fn(),
      onEntryPointChange: vi.fn(),
      onAgentChange: vi.fn(),
      onSubmit: vi.fn(),
    };
    const draftA = {
      ...projectDraft,
      editorId: "task:71",
      viewKey: "task:71",
      remoteTid: 71,
      text: "persisted draft A",
      entryPoint: "entry A",
      agent: "agent A",
      composerResetToken: 11,
    } satisfies DraftViewSnapshot;
    const draftB = {
      ...projectDraft,
      editorId: "task:72",
      viewKey: "task:72",
      remoteTid: 72,
      text: "persisted draft B",
      entryPoint: "entry B",
      agent: "agent B",
      composerResetToken: 12,
    } satisfies DraftViewSnapshot;

    try {
      state.activeWorkspace = "workspace";
      state.activeProject = "project";
      state.activeTaskId = "71";
      state.tasks = new Map([
        [persistedA.uuid, persistedA],
        [persistedB.uuid, persistedB],
      ]);
      state.entryPoints = [
        {
          name: "entry A",
          task_type: "entry-a",
          default_agent: "claude",
          allowed_agents: ["claude", "codex"],
          description: "A entry point",
          model_class: "general",
          read_only: false,
        },
        {
          name: "entry B",
          task_type: "entry-b",
          default_agent: "claude",
          allowed_agents: ["claude", "codex"],
          description: "B entry point",
          model_class: "general",
          read_only: false,
        },
      ];
      state.agents = [
        agentInfoEntry({
          name: "agent A",
          driver: "claude",
          supports_steering: true,
          availability: "available",
        }),
        agentInfoEntry({
          name: "agent B",
          driver: "codex",
          supports_steering: true,
          availability: "available",
        }),
      ];
      state.draftView = draftA;
      const container = roots.create();
      await act(() => {
        render(h(App, {}), container);
      });

      const beforeInputBox =
        container.querySelector<HTMLElement>(".input-box")!;
      const beforeTextarea =
        container.querySelector<HTMLTextAreaElement>("textarea")!;
      await act(() => {
        pasteImage(beforeTextarea);
      });
      await waitFor(() => {
        expect(readers.length).toBeGreaterThan(0);
      });
      await actStep(() => {
        completeNextReader();
      });
      await waitFor(() => {
        expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
      });

      state.activeTaskId = "72";
      state.draftView = draftB;
      await act(() => {
        render(h(App, {}), container);
      });

      expect(container.querySelector(".input-box")).not.toBe(beforeInputBox);
      expect(container.querySelector("textarea")).not.toBe(beforeTextarea);
      expect(container.querySelectorAll("textarea")).toHaveLength(1);
      expect(
        container.querySelector<HTMLTextAreaElement>("textarea")?.value,
      ).toBe("persisted draft B");
      expect(
        container.querySelector(".task-type-row.selected .task-type-name")
          ?.textContent,
      ).toBe("entry B");
      expect(
        container.querySelector<HTMLSelectElement>(".agent-picker")?.value,
      ).toBe("agent B");
      expect(container.querySelectorAll(".image-preview")).toHaveLength(0);
      state.activeTaskId = "71";
      state.draftView = draftA;
      await act(() => {
        render(h(App, {}), container);
      });
      expect(
        container.querySelector<HTMLTextAreaElement>("textarea")?.value,
      ).toBe("persisted draft A");
      expect(container.querySelectorAll(".image-preview")).toHaveLength(1);
    } finally {
      readAsDataURL.mockRestore();
    }
  });
});

it("shows the CyDo logo, session-ended heading, and login link when signed out", () => {
  state.connected = false;
  state.signedOut = true;

  const root = document.createElement("div");
  root.innerHTML = renderToString(h(App, {}));

  expect(root.querySelector('img[alt="CyDo"]')).not.toBeNull();
  expect(root.querySelector("h1")?.textContent).toBe("Your session has ended.");
  const login = root.querySelector(".signed-out-screen a");
  expect(login?.textContent).toBe("Log in");
  expect(login?.getAttribute("href")).toBe(
    `/_/auth/login?next=${encodeURIComponent(location.pathname + location.search)}`,
  );
});

describe("project routes", () => {
  const roots = ownedRoots();

  function mountRoute(path: string) {
    liveManager.enabled = true;
    state.realNavigation = true;
    const initial = location.pathname;
    onTestFinished(() => {
      history.replaceState(null, "", initial);
    });
    history.replaceState(null, "", path);
    const root = roots.create();
    roots.render(h(App, {}), root);
    return root;
  }

  const resumeRefusal = "This session is outside your workspace";
  const stoppedTask: TaskSnapshotFixture = {
    action_refusals: { ...testTaskActionRefusals, resume: resumeRefusal },
    tid: 7,
    alive: false,
    resumable: true,
    agent_bound: true,
    isProcessing: false,
    child_count: 0,
    status: "completed",
    browse_only: true,
  };

  const serverStatus = {
    type: "server_status",
    protocol_fingerprint: PROTOCOL_FINGERPRINT,
    dev_mode: false,
    build_id: "",
    ui: {
      config_editor: {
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
    },
    heic_conversion: { available: false },
    auth_enabled: false,
  } satisfies ControlMessage;

  it("updates the composer and Resume in place on an unscoped task route", async () => {
    const root = mountRoute("/task/7");
    const receive = liveManager.receive!;
    await actStep(() => {
      receive({ type: "workspaces_list", workspaces: [] });
    });
    await actStep(() => {
      receive(serverStatus);
    });
    const composer = () => root.querySelector(".input-textarea");
    const resume = () =>
      root.querySelector<HTMLButtonElement>(".btn-banner-resume");

    await actStep(() => {
      deliverTaskList(receive, [stoppedTask], true);
    });
    await actPoll({
      description: "browse-only task snapshot published",
      ready: () =>
        liveManager.manager?.getByTid(stoppedTask.tid)?.browseOnly === true,
    });
    await actStep(() => {
      receive({
        type: "task_history_start",
        outline: [],
        tid: stoppedTask.tid,
        total: 1,
        window_start: 0,
        history_length: 1,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
      liveManager.receiveTaskMessage!(
        stoppedTask.tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "first-prompt",
          content: [{ type: "text", text: "Review project" }],
        },
        0,
        undefined,
        { base: null },
      );
      receive({ type: "task_history_end", tid: stoppedTask.tid });
    });
    await actPoll({
      description: "stopped task history loaded",
      ready: () =>
        liveManager.manager?.getByTid(stoppedTask.tid)?.historyLoaded === true,
    });
    expect(root.querySelector(".resume-bar")?.textContent).toContain(
      BROWSE_ONLY_REASON,
    );
    expect(composer()).toBeNull();
    expect(resume()).toMatchObject({ disabled: true, title: resumeRefusal });

    await actStep(() => {
      receive(
        taskUpdateFixture({
          ...stoppedTask,
          browse_only: false,
          action_refusals: testTaskActionRefusals,
        }),
      );
    });
    await actPoll({
      description: "launchable task snapshot published",
      ready: () =>
        liveManager.manager?.getByTid(stoppedTask.tid)?.browseOnly === false,
    });
    expect(composer()).not.toBeNull();
    expect(resume()?.disabled).toBe(false);

    await actStep(() => {
      receive(taskUpdateFixture(stoppedTask));
    });
    await actPoll({
      description: "browse-only task snapshot published",
      ready: () =>
        liveManager.manager?.getByTid(stoppedTask.tid)?.browseOnly === true,
    });
    expect(root.querySelector(".resume-bar")?.textContent).toContain(
      BROWSE_ONLY_REASON,
    );
    expect(composer()).toBeNull();
    expect(resume()).toMatchObject({ disabled: true, title: resumeRefusal });
    expect(location.pathname).toBe("/task/7");
  });

  it.each(["list", "resume"] as const)(
    "shows retained task titles while the pane waits for the reconnect %s",
    async (kind) => {
      state.realSidebar = true;
      const root = mountRoute("/task/7");
      const receive = liveManager.receive!;
      const task = { ...stoppedTask, title: "Kept on reconnect" };
      await actStep(() => {
        receive(serverStatus);
        receive({ type: "workspaces_list", workspaces: [] });
        deliverTaskList(receive, [task]);
      });
      await actPoll({
        steps: 100,
        description: "task pane before disconnect",
        ready: () => root.querySelector(".session-body") !== null,
      });

      await actPoll({
        steps: 100,
        description: "original history requested",
        ready: () =>
          liveManager.manager?.getByTid(task.tid)?.historyRequests.length === 1,
      });
      const history = {
        tid: task.tid,
        outline: [],
        history_length: 1,
        epoch: "test-epoch",
        generation: 1,
      };
      await actStep(() => {
        receive({
          type: "task_history_start",
          ...history,
          total: 1,
          window_start: 0,
          user_before_window: false,
        });
        liveManager.receiveTaskMessage!(
          task.tid,
          {
            type: "item/started",
            item_type: "user_message",
            item_id: "retained-prompt",
            content: [{ type: "text", text: "Prompt in the reconnect stash" }],
          },
          0,
          undefined,
          { base: null },
        );
        receive({ type: "task_history_end", tid: task.tid });
      });
      await actPoll({
        steps: 100,
        description: "original transcript loaded",
        ready: () => root.textContent.includes("Prompt in the reconnect stash"),
      });
      const uuid = liveManager.manager!.getByTid(task.tid)!.uuid;
      await actStep(() => {
        liveManager.setStatus!("disconnected");
        liveManager.manager!.ordinaryDraftStore.edit(
          uuid,
          "Typed while offline",
        );
      });
      expect(root.querySelector(".sidebar-list")?.textContent).toContain(
        task.title,
      );
      await actStep(() => {
        liveManager.setStatus!("connected");
        receive(serverStatus);
        receive({ type: "workspaces_list", workspaces: [] });
      });
      await actPoll({
        steps: 100,
        description: "workspaces applied before any catalog frame",
        ready: () => liveManager.manager?.connected === true,
      });
      expect(root.querySelector(".sidebar-list")?.textContent).toContain(
        task.title,
      );
      expect(root.textContent).toContain("Loading…");
      expect(root.querySelector(".session-empty")).not.toBeNull();
      expect(root.querySelector(".session-body")).toBeNull();

      await actStep(() => {
        if (kind === "list") {
          deliverTaskList(receive, [task], false);
        } else {
          const base = tasksListFixture([task], true);
          receive({
            type: "tasks_resume",
            catalog_epoch: base.catalog_epoch!,
            base_rev: base.catalog_rev!,
            catalog_rev: base.catalog_rev!,
            draft_images_seq: base.draft_images_seq,
            tasks: base.tasks,
            deleted: [],
          });
        }
      });
      await actPoll({
        steps: 100,
        description: "first reconnect packet confirms the task",
        ready: () => root.querySelector(".session-body") !== null,
      });
      expect(root.textContent).not.toContain("Loading task…");
      expect(liveManager.manager?.tasksLoaded).toBe(kind === "resume");
      expect(root.querySelector(".welcome-prompt")).toBeNull();
      expect(liveManager.manager?.ordinaryDraftStore.read(uuid)).toBe(
        "Typed while offline",
      );
      await actStep(() => {
        receive({ type: "task_history_resume", ...history, from_length: 1 });
        receive({ type: "task_history_end", tid: task.tid });
      });
      await actPoll({
        steps: 100,
        description: "validated transcript is visible",
        ready: () => root.textContent.includes("Prompt in the reconnect stash"),
      });
    },
  );

  it("shows a never-accepted task with a sealed item as starting", async () => {
    const root = mountRoute("/task/7");
    await actStep(() => {
      liveManager.receive!({ type: "workspaces_list", workspaces: [] });
      liveManager.receive!(
        tasksListFixture(
          [
            {
              ...stoppedTask,
              status: "pending",
              resumable: false,
              browse_only: false,
              first_submission_accepted: false,
              outbox: [
                {
                  id: "opening-prompt",
                  text: "First prompt",
                  images: [],
                  state: "queued",
                },
              ],
            },
          ],
          true,
        ),
      );
    });
    await actPoll({
      description: "starting queue renders in the conversation",
      ready: () =>
        root
          .querySelector(".user-message")
          ?.textContent.includes("First prompt") === true,
    });
    expect(
      liveManager.manager!.store.projectTid(7, sidebarRow)?.statusClass,
    ).toBe("starting");
    expect(root.querySelector(".task-type-picker")).toBeNull();
  });

  it("explains why an empty pending browse-only task cannot start", async () => {
    const root = mountRoute("/task/7");
    await actStep(() => {
      liveManager.receive!({ type: "workspaces_list", workspaces: [] });
    });
    await actStep(() => {
      liveManager.receive!(
        tasksListFixture(
          [{ ...stoppedTask, status: "pending", resumable: false }],
          true,
        ),
      );
    });
    await actPoll({
      description: "pending task snapshot published",
      ready: () =>
        liveManager.manager?.getByTid(stoppedTask.tid)?.status === "pending",
    });
    const placeholder = root.querySelector(".session-empty-inner")?.textContent;
    expect(placeholder).toContain(BROWSE_ONLY_REASON);
    expect(placeholder).not.toContain("Loading task…");
  });

  describe("import previews", () => {
    const projectPath = "/outside/project";
    const project = {
      name: projectPath,
      path: projectPath,
      virtual: false,
      exists: true,
    };
    const workspaceDefaults = {
      default_agent: "",
      default_task_type: "",
      discovery: "ready",
    } as const;
    const offer: TaskSnapshotFixture = {
      ...stoppedTask,
      status: "importable",
      action_refusals: { ...testTaskActionRefusals, promote: null },
      workspace: "",
      project_path: projectPath,
      import_workspaces: [],
    };

    function workspace(name: string, projectName: string) {
      return {
        ...workspaceDefaults,
        name,
        projects: [{ ...project, name: projectName }],
      };
    }

    function mountImportRoute(path: string) {
      const root = mountRoute(path);
      const importBar = () => root.querySelector(".resume-bar");
      const scrollTo = vi
        .spyOn(window, "scrollTo")
        .mockImplementation(() => {});
      onTestFinished(() => {
        scrollTo.mockRestore();
      });
      return {
        root,
        receive: liveManager.receive!,
        importBar,
        importButton: () =>
          importBar()?.querySelector<HTMLButtonElement>("button"),
      };
    }

    function importLinks(bar: Element | null) {
      return Array.from(bar!.querySelectorAll("a[href]"), (link) =>
        link.getAttribute("href"),
      ).sort();
    }

    it.each([
      [
        "profile_mismatch_only",
        "No configured workspace can import this session: the workspaces covering this project use a different agent history profile.",
      ],
      ["owned", "This conversation is already open in another task."],
      ["other", "No configured workspace can import this session."],
    ] as const)(
      "explains why a covered session cannot be imported for %s",
      async (reason, explanation) => {
        const { receive, importBar, importButton } = mountImportRoute(
          "/covered/Project/task/7",
        );

        await actStep(() => {
          receive({
            type: "workspaces_list",
            workspaces: [workspace("covered", "Project")],
          });
        });
        await actStep(() => {
          deliverTaskList(
            receive,
            [
              {
                ...offer,
                import_unavailable_reason: reason,
              },
            ],
            true,
          );
        });
        await actPoll({
          description: "import preview rendered",
          ready: () => importButton()?.textContent === "Import Session",
        });
        expect(importButton()?.disabled).toBe(true);
        expect(importBar()?.querySelector("span")?.textContent).toBe(
          explanation,
        );
        expect(importBar()?.textContent).not.toContain(BROWSE_ONLY_REASON);
        expect(importLinks(importBar())).toEqual([]);
      },
    );

    it.each([
      {
        scenario: "a workspace is added after opening the preview",
        otherWorkspaces: [],
        destinations: ["covered"],
        expectedLinks: ["/covered/Project/task/7"],
      },
      {
        scenario: "the first workspace listing the project is incompatible",
        otherWorkspaces: [
          workspace("incompatible", "Project"),
          workspace("another workspace", "another/project"),
        ],
        destinations: ["covered", "another workspace"],
        expectedLinks: [
          "/another%20workspace/another:project/task/7",
          "/covered/Project/task/7",
        ],
      },
    ])(
      "offers valid import destinations when $scenario",
      async ({ otherWorkspaces, destinations, expectedLinks }) => {
        const syntheticPath = "/-/:outside:project/task/7";
        const namedPath = "/covered/Project/task/7";
        const { receive, importBar, importButton } =
          mountImportRoute(syntheticPath);

        await actStep(() => {
          receive({
            type: "workspaces_list",
            workspaces: [workspace("", projectPath)],
          });
        });
        await actStep(() => {
          deliverTaskList(
            receive,
            [{ ...offer, import_unavailable_reason: "uncovered" }],
            true,
          );
        });
        await actPoll({
          description: "import preview rendered",
          ready: () => importButton()?.textContent === "Import Session",
        });
        expect(importButton()?.disabled).toBe(true);
        expect(importBar()?.querySelector("span")?.textContent).toBe(
          BROWSE_ONLY_REASON,
        );
        expect(importBar()?.querySelector("a")).toBeNull();

        await actStep(() => {
          receive({
            type: "workspaces_list",
            workspaces: [
              ...otherWorkspaces,
              workspace("covered", "Project"),
              { ...workspaceDefaults, name: "", projects: [] },
            ],
          });
        });
        await actStep(() => {
          receive(
            taskUpdateFixture({
              ...offer,
              browse_only: false,
              import_workspaces: destinations,
            }),
          );
        });
        await actPoll({
          description: "the workspace and updated import offer are published",
          ready: () =>
            liveManager.manager?.workspaces.some(
              (ws) => ws.name === "covered",
            ) === true &&
            liveManager.manager.getByTid(offer.tid)?.browseOnly === false,
        });
        expect(location.pathname).toBe(syntheticPath);
        expect(importButton()?.disabled).toBe(true);
        const link = importBar()?.querySelector<HTMLAnchorElement>(
          `a[href="${namedPath}"]`,
        );
        expect(link).not.toBeNull();
        expect(importLinks(importBar())).toEqual(expectedLinks);
        expect(liveManager.promoteTask).not.toHaveBeenCalled();

        await actStep(() => {
          link!.click();
        });
        expect(location.pathname).toBe(namedPath);
        expect(importButton()?.textContent).toBe("Import Session");
        expect(importButton()?.disabled).toBe(false);
        await actStep(() => {
          importButton()!.click();
        });
        expect(liveManager.promoteTask).toHaveBeenCalledExactlyOnceWith(
          offer.tid,
          "covered",
        );
      },
    );

    it("keeps the import preview open with Import disabled after a missing-history refusal", async () => {
      const path = "/covered/Project/task/7";
      const { root, receive, importButton } = mountImportRoute(path);
      const importableOffer = {
        ...offer,
        browse_only: false,
        import_workspaces: ["covered"],
      };

      await actStep(() => {
        receive({
          type: "workspaces_list",
          workspaces: [workspace("covered", "Project")],
        });
      });
      await actStep(() => {
        deliverTaskList(receive, [importableOffer], true);
      });
      await actPoll({
        description: "import is enabled in the covered workspace",
        ready: () => importButton()?.disabled === false,
      });
      await actStep(() => {
        importButton()!.click();
      });
      expect(liveManager.promoteTask).toHaveBeenCalledExactlyOnceWith(
        offer.tid,
        "covered",
      );

      const message = "The imported session history is no longer available";
      await actStep(() => {
        receive({ type: "error", message, tid: offer.tid });
      });
      await actStep(() => {
        receive(
          taskUpdateFixture({
            ...importableOffer,
            import_workspaces: [],
            browse_only: true,
            import_unavailable_reason: "other",
          }),
        );
      });
      const dialog = () => root.querySelector(".command-error-dialog");
      await actPoll({
        description: "the refusal dialog is shown",
        ready: () => dialog() !== null,
      });
      expect(dialog()?.textContent).toContain(message);
      expect(location.pathname).toBe(path);
      expect(importButton()?.textContent).toBe("Import Session");
      expect(importButton()?.disabled).toBe(true);

      await actStep(() => {
        dialog()!.querySelector<HTMLButtonElement>("button")!.click();
      });
      expect(dialog()).toBeNull();
      expect(location.pathname).toBe(path);
      expect(importButton()?.disabled).toBe(true);
      await actStep(() => {
        importButton()!.click();
      });
      expect(liveManager.promoteTask).toHaveBeenCalledTimes(1);
    });

    it("disables import on a removed workspace route and links to the remaining destination", async () => {
      const removedPath = "/removed/Project/task/7";
      const retainedPath = "/retained/Retained/task/7";
      const { receive, importBar, importButton } =
        mountImportRoute(removedPath);
      const removed = workspace("removed", "Project");
      const retained = workspace("retained", "Retained");
      const importableOffer = { ...offer, browse_only: false };

      await actStep(() => {
        receive({ type: "workspaces_list", workspaces: [removed, retained] });
      });
      await actStep(() => {
        deliverTaskList(
          receive,
          [{ ...importableOffer, import_workspaces: ["removed", "retained"] }],
          true,
        );
      });
      await actPoll({
        description: "import is enabled in the original workspace",
        ready: () => importButton()?.disabled === false,
      });

      await actStep(() => {
        receive({ type: "workspaces_list", workspaces: [retained] });
      });
      await actStep(() => {
        receive(
          taskUpdateFixture({
            ...importableOffer,
            import_workspaces: ["retained"],
          }),
        );
      });
      await actPoll({
        description: "the offer no longer lists the removed workspace",
        ready: () =>
          liveManager.manager
            ?.getByTid(offer.tid)
            ?.importWorkspaces?.includes("removed") === false,
      });
      expect(location.pathname).toBe(removedPath);
      expect(importButton()?.textContent).toBe("Import Session");
      expect(importButton()?.disabled).toBe(true);
      expect(importLinks(importBar())).toEqual([retainedPath]);
      expect(liveManager.promoteTask).not.toHaveBeenCalled();

      await actStep(() => {
        importBar()!.querySelector<HTMLAnchorElement>("a[href]")!.click();
      });
      expect(location.pathname).toBe(retainedPath);
      expect(importButton()?.disabled).toBe(false);
      await actStep(() => {
        importButton()!.click();
      });
      expect(liveManager.promoteTask).toHaveBeenCalledExactlyOnceWith(
        offer.tid,
        "retained",
      );
    });
  });

  it.each([
    { workspace: "", project: "/outside/project", path: "/-/:outside:project" },
    { workspace: "work", project: "project", path: "/work/project" },
  ])("controls New Task on $path", async ({ workspace, project, path }) => {
    state.realSidebar = true;
    const root = mountRoute(path);
    await actStep(() => {
      liveManager.receive!({
        type: "workspaces_list",
        workspaces: [
          {
            name: workspace,
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
            projects: [
              {
                name: project,
                path: "/outside/project",
                virtual: false,
                exists: true,
              },
            ],
          },
        ],
      });
    });
    await actPoll({
      description: "workspace list received",
      ready: () => liveManager.manager?.workspaces.length === 1,
    });
    expect(root.querySelector(".sidebar-list")).not.toBeNull();
    const row = root.querySelector(".sidebar-new-task");
    if (workspace) {
      expect(row?.textContent).toBe("New Task");
    } else {
      expect(row).toBeNull();
      const scrollTo = vi
        .spyOn(window, "scrollTo")
        .mockImplementation(() => {});
      onTestFinished(() => {
        scrollTo.mockRestore();
      });
      await actStep(() =>
        document.dispatchEvent(
          new KeyboardEvent("keydown", {
            bubbles: true,
            ctrlKey: true,
            shiftKey: true,
            key: "O",
          }),
        ),
      );
      expect(location.pathname).toBe("/");
    }
  });

  it.each(["cold", "scanning", "unknown"] as const)(
    "offers New Task on a named project route while %s",
    async (status) => {
      const projectRoute = "/work/project";
      state.realSidebar = true;
      const root = mountRoute(projectRoute + "/task/7");
      if (status !== "cold") {
        await actStep(() => {
          liveManager.receive!({
            type: "workspaces_list",
            workspaces: [
              {
                name: "work",
                default_agent: "",
                default_task_type: "",
                projects: [],
                discovery: status === "scanning" ? "pending" : "ready",
              },
            ],
          });
        });
        await actPoll({
          description: "workspace list received",
          ready: () => liveManager.manager?.workspaces.length === 1,
        });
      }
      const row = root.querySelector(".sidebar-new-task");
      expect(row?.textContent).toBe("New Task");
      expect(row?.getAttribute("href")).toBe(projectRoute);

      const scrollTo = vi
        .spyOn(window, "scrollTo")
        .mockImplementation(() => {});
      onTestFinished(() => {
        scrollTo.mockRestore();
      });
      await actStep(() =>
        document.dispatchEvent(
          new KeyboardEvent("keydown", {
            key: "O",
            ctrlKey: true,
            shiftKey: true,
          }),
        ),
      );
      expect(location.pathname).toBe(projectRoute);
    },
  );

  it("updates project launch controls when the workspace list changes", async () => {
    state.realSidebar = true;
    const root = mountRoute("/work/project");
    const receive = liveManager.receive!;
    const project = {
      name: "project",
      path: "/work-project",
      virtual: false,
      exists: true,
    };
    const composer = () =>
      root.querySelector<HTMLTextAreaElement>(".input-textarea");
    const newTask = () => root.querySelector(".sidebar-new-task");
    const text = "keep this draft during workspace reload";

    async function publishProjects(projects: (typeof project)[]) {
      await actStep(() => {
        receive({
          type: "workspaces_list",
          workspaces: [
            {
              name: "work",
              projects,
              default_agent: "",
              default_task_type: "",
              discovery: "ready",
            },
          ],
        });
      });
      await actPoll({
        description: "project membership updated",
        ready: () =>
          liveManager.manager?.workspaces[0]?.projects.length ===
          projects.length,
      });
    }

    await publishProjects([project]);
    expect(composer()?.disabled).toBe(false);
    expect(newTask()?.textContent).toBe("New Task");
    await actStep(() => {
      const input = composer()!;
      input.value = text;
      input.dispatchEvent(new Event("input", { bubbles: true }));
    });

    await publishProjects([]);
    expect(location.pathname).toBe("/work/project");
    expect(composer()?.value).toBe(text);
    expect(composer()?.disabled).toBe(false);
    expect(newTask()?.textContent).toBe("New Task");
    expect(root.textContent).not.toContain(BROWSE_ONLY_REASON);
    const send = root.querySelector<HTMLButtonElement>(".btn-send")!;
    expect(send.disabled).toBe(true);
    await actStep(() => {
      send.click();
    });

    const scrollTo = vi.spyOn(window, "scrollTo").mockImplementation(() => {});
    onTestFinished(() => {
      scrollTo.mockRestore();
    });
    const pressFromTask = async (event: KeyboardEvent) => {
      await actStep(() => {
        history.replaceState(null, "", "/work/project/task/7");
        window.dispatchEvent(new PopStateEvent("popstate"));
      });
      expect(location.pathname).toBe("/work/project/task/7");
      await actStep(() => document.dispatchEvent(event));
      expect(location.pathname).toBe("/work/project");
    };

    await pressFromTask(
      new KeyboardEvent("keydown", {
        bubbles: true,
        ctrlKey: true,
        shiftKey: true,
        key: "O",
      }),
    );

    Object.defineProperty(newTask()!, "scrollIntoView", { value: vi.fn() });
    for (const key of ["ArrowDown", "ArrowUp"]) {
      await pressFromTask(new KeyboardEvent("keydown", { key, altKey: true }));
    }
    expect(liveManager.createTask).not.toHaveBeenCalled();

    await publishProjects([project]);
    expect(composer()?.value).toBe(text);
    expect(composer()?.disabled).toBe(false);
    expect(newTask()?.textContent).toBe("New Task");
  });

  it("reads the current URL when Ctrl+Shift+O runs", async () => {
    const root = mountRoute("/work/project");
    await actStep(() => {
      liveManager.receive!({
        type: "workspaces_list",
        workspaces: [
          {
            name: "work",
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
            projects: [
              {
                name: "project",
                path: "/work-project",
                virtual: false,
                exists: true,
              },
            ],
          },
        ],
      });
    });
    await actPoll({
      description: "launchable project rendered",
      ready: () => root.querySelector(".input-textarea") !== null,
    });

    const scrollTo = vi.spyOn(window, "scrollTo").mockImplementation(() => {});
    onTestFinished(() => {
      scrollTo.mockRestore();
    });
    await actStep(() => {
      history.replaceState(null, "", "/work/unlisted/task/7");
      document.dispatchEvent(
        new KeyboardEvent("keydown", {
          bubbles: true,
          ctrlKey: true,
          shiftKey: true,
          key: "O",
        }),
      );
    });
    expect(location.pathname).toBe("/work/unlisted");
  });

  it("uses the current route for Alt+Up/Down before the sidebar rerenders", async () => {
    state.realSidebar = true;
    const root = mountRoute("/work/project");
    await actStep(() => {
      liveManager.receive!({
        type: "workspaces_list",
        workspaces: [
          {
            name: "work",
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
            projects: [
              {
                name: "project",
                path: "/work-project",
                virtual: false,
                exists: true,
              },
            ],
          },
        ],
      });
    });
    await actPoll({
      description: "New Task rendered",
      ready: () => root.querySelector(".sidebar-new-task") !== null,
    });
    Object.defineProperty(
      root.querySelector(".sidebar-new-task")!,
      "scrollIntoView",
      {
        value: vi.fn(),
      },
    );

    const scrollTo = vi.spyOn(window, "scrollTo").mockImplementation(() => {});
    onTestFinished(() => {
      scrollTo.mockRestore();
    });
    await actStep(() => {
      for (const key of ["ArrowDown", "ArrowUp"]) {
        expect(root.querySelector(".sidebar-new-task")).not.toBeNull();
        history.replaceState(null, "", "/-/:outside:project/task/7");
        document.dispatchEvent(
          new KeyboardEvent("keydown", { key, altKey: true }),
        );
        expect(location.pathname).toBe("/-/:outside:project/task/7");
        history.replaceState(null, "", "/work/unlisted/task/7");
        document.dispatchEvent(
          new KeyboardEvent("keydown", { key, altKey: true }),
        );
        expect(location.pathname).toBe("/work/unlisted");
      }
    });
  });

  it("shows a project outside configured workspaces as browse-only and keeps search scoped", async () => {
    liveManager.enabled = true;
    state.realNavigation = true;
    const initial = location.pathname;
    onTestFinished(() => {
      history.replaceState(null, "", initial);
    });
    const project = "/outside/Project #?:%2F%20 ";
    const sibling = "/elsewhere/sibling";
    history.replaceState(
      null,
      "",
      "/-/:outside:Project%20%23%3F%3A%252F%2520%20",
    );

    const root = roots.create();
    roots.render(h(App, {}), root);
    await actStep(() => {
      liveManager.receive!({
        type: "workspaces_list",
        workspaces: [
          {
            name: "",
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
            projects: [
              { name: project, path: project, virtual: false, exists: true },
              { name: sibling, path: sibling, virtual: false, exists: true },
            ],
          },
        ],
      });
    });

    await actPoll({
      description: "workspace list received",
      ready: () => liveManager.manager?.workspaces.length === 1,
    });
    expect(root.querySelector(".session-empty-inner")?.textContent).toContain(
      "This project is outside configured workspaces. Add a workspace in config.yaml to start tasks or import sessions.",
    );
    expect(root.querySelector(".input-textarea")).toBeNull();
    expect(liveManager.createTask).not.toHaveBeenCalled();
    await actStep(() => {
      document.dispatchEvent(
        new KeyboardEvent("keydown", {
          bubbles: true,
          ctrlKey: true,
          key: "k",
        }),
      );
    });
    expect(latest(componentProps.searchPopup).scopeContext).toEqual({
      workspace: "",
      projectPath: project,
      workspaceProjectPaths: [project, sibling],
    });
  });

  it("keeps New Task off a synthetic route when the project moves to a named workspace", async () => {
    const project = "/outside/project";
    const path = "/-/:outside:project";
    state.realSidebar = true;
    const root = mountRoute(path);
    await actStep(() => {
      liveManager.receive!({
        type: "workspaces_list",
        workspaces: [
          {
            name: "",
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
            projects: [
              { name: project, path: project, virtual: false, exists: true },
            ],
          },
        ],
      });
    });
    await actPoll({
      description: "browse-only placeholder rendered",
      ready: () =>
        root
          .querySelector(".session-empty-inner")
          ?.textContent.includes(BROWSE_ONLY_REASON) === true,
    });
    expect(root.querySelector(".sidebar-new-task")).toBeNull();

    await actStep(() => {
      liveManager.receive!({
        type: "workspaces_list",
        workspaces: [
          {
            name: "covered",
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
            projects: [
              { name: "Project", path: project, virtual: false, exists: true },
            ],
          },
          {
            name: "",
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
            projects: [],
          },
        ],
      });
    });
    await actPoll({
      description: "project moved to a configured workspace",
      ready: () =>
        liveManager.manager?.workspaces.some((ws) => ws.name === "covered") ===
        true,
    });
    expect(location.pathname).toBe(path);
    expect(root.querySelector(".sidebar-new-task")).toBeNull();
    expect(root.textContent).not.toContain(BROWSE_ONLY_REASON);
    const composer = root.querySelector<HTMLTextAreaElement>(".input-textarea");
    expect(composer?.disabled).toBe(true);
    expect(composer?.placeholder).toBe("Connecting...");
    expect(liveManager.manager?.draftComposer?.getSnapshot()).toMatchObject({
      kind: "unresolved",
      projectPath: project,
      metadataReady: false,
      submitReady: false,
    });
    expect(liveManager.createTask).not.toHaveBeenCalled();

    const scrollTo = vi.spyOn(window, "scrollTo").mockImplementation(() => {});
    onTestFinished(() => {
      scrollTo.mockRestore();
    });
    await actStep(() =>
      document.dispatchEvent(
        new KeyboardEvent("keydown", {
          key: "O",
          ctrlKey: true,
          shiftKey: true,
        }),
      ),
    );
    expect(location.pathname).toBe("/");
  });

  it.each([
    ["source", "missing"],
    ["nosuchws", "p"],
  ])("shows a home link on /%s/%s", async (workspace, project) => {
    liveManager.enabled = true;
    state.realNavigation = true;
    const initial = location.pathname;
    onTestFinished(() => {
      history.replaceState(null, "", initial);
    });
    history.replaceState(null, "", `/${workspace}/${project}`);

    const root = roots.create();
    roots.render(h(App, {}), root);
    await actStep(() => {
      liveManager.receive!({
        type: "workspaces_list",
        workspaces: [
          {
            name: "source",
            discovery: "ready",
            default_agent: "",
            default_task_type: "",
            projects: [
              {
                name: "project",
                path: "/source-project",
                exists: true,
                virtual: false,
              },
            ],
          },
        ],
      });
    });
    await actPoll({
      description: "workspace list received",
      ready: () => liveManager.manager?.workspaces.length === 1,
    });

    expect(root.querySelector(".session-empty-inner")?.textContent).toContain(
      `Project ${project} not found in workspace ${workspace}`,
    );
    expect(root.querySelector('a[href="/"]')?.textContent).toBe("Go to home");
    expect(root.textContent).not.toContain("Loading task…");
  });
});

describe("missing numeric tasks", () => {
  const tid = 123;

  it("renders the archive placeholder with the shared system banner", () => {
    state.activeTaskId = "archive-123";

    const html = renderToString(h(App, {}));

    expectPlaceholderFrame(html);
    expect(html).toContain("Archived tasks");
    expect(html).not.toContain("Loading task…");
  });

  it("shows a not-found message once the tasks list has loaded", () => {
    state.activeTaskId = String(tid);

    const html = renderToString(h(App, {}));

    expectPlaceholderFrame(html);
    expect(html).toContain(`Task ${tid} not found`);
    expect(html).not.toContain("Loading task…");
  });

  it("shows Connecting… on a fresh task deep link before workspace metadata arrives", () => {
    state.activeTaskId = String(tid);
    state.connected = false;
    state.connectionStatus = "connecting";
    state.tasksLoaded = false;

    expectPlaceholderFrame(renderToString(h(App, {})), "connecting");
  });

  it("shows the wait in the task page's top bar, the same one as the overlay", () => {
    state.activeTaskId = String(tid);
    state.connected = false;
    state.connectionStatus = "disconnected";
    state.connectionWait = { stage: "unreachable", since: performance.now() };

    const root = document.createElement("div");
    root.innerHTML = renderToString(h(App, {}));

    expect(root.querySelector(".task-bar-title")?.textContent).toBe(
      "Server not reachable, retrying…",
    );
    expect(root.querySelector(".connection-overlay")).toBeNull();
  });

  it.each(["signed out", "protocol mismatch"])(
    "leaves the top bar as it was behind the %s screen",
    (screen) => {
      state.activeTaskId = String(tid);
      state.connected = false;
      state.connectionStatus = "disconnected";
      state.connectionWait = { stage: "opening", since: performance.now() };
      if (screen === "signed out") state.signedOut = true;
      else
        state.localNotices = {
          protocol_mismatch: {
            level: "alert",
            description: "Reloading did not load a matching UI.",
            impact: "Sending is paused and unsent messages are kept.",
          },
        };

      const root = document.createElement("div");
      root.innerHTML = renderToString(h(App, {}));

      expect(root.querySelector(".task-bar-title")?.textContent).toBe(
        "Disconnected",
      );
    },
  );

  it.each([null, String(tid)])(
    "explains a delayed connection below the stage on route %s",
    (activeTaskId) => {
      state.activeTaskId = activeTaskId;
      state.connected = false;
      state.connectionStatus = "connecting";
      state.tasksLoaded = false;
      state.connectionWait = { stage: "delayed", since: performance.now() };

      const root = document.createElement("div");
      root.innerHTML = renderToString(h(App, {}));

      const overlay = root.querySelector(".connection-overlay")!;
      expect(overlay.querySelector(".connection-stage")?.textContent).toBe(
        "Server is up, opening the live connection…",
      );
      const notice = overlay.querySelector(".notice-warning")?.textContent;
      expect(notice).toContain(
        "CyDo is reachable, but the live connection is taking a long time to open.",
      );
      expect(notice).toContain("Closing other CyDo tabs can help.");
    },
  );

  it.each([null, String(tid)])(
    "shows only the protocol mismatch reload action while connecting on route %s",
    (activeTaskId) => {
      state.activeTaskId = activeTaskId;
      state.connected = false;
      state.connectionStatus = "connecting";
      state.tasksLoaded = false;
      state.connectionWait = { stage: "delayed", since: performance.now() };
      state.localNotices = {
        protocol_mismatch: {
          level: "alert",
          description: "Reloading did not load a matching UI.",
          impact: "Sending is paused and unsent messages are kept.",
          action: "Reload",
          action_kind: "reload",
        },
      };

      const root = document.createElement("div");
      root.innerHTML = renderToString(h(App, {}));

      const overlay = root.querySelector(".connection-overlay")!;
      expect(overlay.textContent).toContain(
        "Reloading did not load a matching UI.",
      );
      expect(overlay.querySelector(".notice-action-button")?.textContent).toBe(
        "Reload",
      );
      expect(root.textContent).not.toContain("CyDo is reachable");
      expect(root.querySelector(".connection-stage")).toBeNull();
    },
  );

  it("keeps loading while the tasks list has not loaded yet, even if connected", () => {
    state.activeTaskId = String(tid);
    state.connected = true;
    state.tasksLoaded = false;

    const html = renderToString(h(App, {}));

    expectPlaceholderFrame(html, "loading");
    expect(html).toContain("Loading task…");
    expect(html).not.toContain(`Task ${tid} not found`);
  });

  it.each([String(tid), "archive-123", "import", null])(
    "renders only the disconnected bar in the main area for route %s",
    (activeTaskId) => {
      state.activeTaskId = activeTaskId;
      state.activeWorkspace = "workspace";
      state.activeProject = "project";
      state.draftView = activeTaskId === null ? makeDraftView() : null;
      state.connected = false;
      state.tasksLoaded = false;

      const html = renderToString(h(App, {}));

      expectPlaceholderFrame(html, "disconnected");
      expect(html).not.toMatch(
        /Loading task…|Archived tasks|Importable sessions/,
      );
      expect(componentProps.draftSessionView).toHaveLength(0);
      expect(componentProps.sessionView).toHaveLength(0);
    },
  );

  it("shows a not-found message for a malformed task id", () => {
    const task = makeTaskState(tid, false, false, "Known task 123");
    state.tasks.set(task.uuid, task);
    state.activeTaskId = "123junk";

    const html = renderToString(h(App, {}));

    expect(html).toContain("Task 123junk not found");
    expect(html).not.toContain("Loading task…");
    expect(html).not.toContain("Known task 123");
    expect(state.getByTid).not.toHaveBeenCalled();
  });
});

it.each(["work", undefined])(
  "passes only the selected task's usage to the sidebar (%s)",
  (usageAgent) => {
    const workUsage = makeAgentUsage("work", 42);
    state.agentUsage = {
      claude: makeAgentUsage("claude", 71),
      work: workUsage,
    };
    const active = { ...makeTaskState(41), usageAgent };
    state.activeTaskId = "41";
    state.tasks = new Map([[active.uuid, active]]);

    renderToString(h(App, {}));

    expect(latest(componentProps.sidebar).accountUsage).toEqual(
      usageAgent ? workUsage : undefined,
    );
  },
);

describe("sidebar keyboard navigation", () => {
  const roots = ownedRoots();

  it.each([
    ["oldest_first", "ArrowDown", "1"],
    ["oldest_first", "ArrowUp", "5"],
    ["newest_first", "ArrowDown", "5"],
    ["newest_first", "ArrowUp", "2"],
  ] as const)(
    "jumps from New Task to attention in %s order with %s",
    async (order, key, next) => {
      state.ui = { sidebar: { order, sort: "creation" } };
      state.activeTaskId = null;
      state.attention = new Set(order === "oldest_first" ? [1, 5] : [5, 2]);
      roots.render(h(App, {}), roots.create());

      await act(() => {
        document.dispatchEvent(
          new KeyboardEvent("keydown", { key, altKey: true, shiftKey: true }),
        );
      });

      expect(state.setActiveTaskId).toHaveBeenCalledExactlyOnceWith(next);
      expect(state.navigateToProject).not.toHaveBeenCalled();
    },
  );

  beforeEach(() => {
    state.activeWorkspace = "workspace";
    state.activeProject = "project";
    state.workspaces = [
      {
        name: "workspace",
        default_agent: "",
        default_task_type: "",
        discovery: "ready",
        projects: [
          { name: "project", path: "/project", virtual: false, exists: true },
        ],
      },
    ];
    state.tasks = new Map(
      [1, 2, 3, 4, 5].map((tid) => {
        const task = {
          ...makeTaskState(tid),
          workspace: "workspace",
          projectPath: "/project",
          lastActive: [0, 5, 50, 10, 20, 40][tid],
          parentTid: tid === 2 || tid === 3 ? 1 : undefined,
          status: "completed" as const,
          childCount: tid === 1 ? 2 : 0,
        };
        return [task.uuid, task];
      }),
    );
  });

  it.each([
    ["creation", "oldest_first", [null, "1", "2", "3", "4", "5", null]],
    ["creation", "newest_first", [null, "5", "4", "1", "3", "2", null]],
    ["activity", "oldest_first", [null, "4", "5", "1", "3", "2", null]],
    ["activity", "newest_first", [null, "1", "2", "3", "5", "4", null]],
  ] as const)(
    "moves through New Task and hidden descendants without visiting the summary (%s, %s)",
    async (sort, order, cycle) => {
      state.ui = { sidebar: { sort, order } };
      const container = roots.create();
      for (const key of ["ArrowDown", "ArrowUp"]) {
        const route = key === "ArrowDown" ? cycle : [...cycle].reverse();
        for (const [index, next] of route.slice(1).entries()) {
          state.activeTaskId = route[index]!;
          state.setActiveTaskId.mockClear();
          state.navigateToProject.mockClear();
          roots.render(h(App, {}), container);
          await act(() => {
            document.dispatchEvent(
              new KeyboardEvent("keydown", { key, altKey: true }),
            );
          });

          if (next === null) {
            expect(state.navigateToProject).toHaveBeenCalledExactlyOnceWith(
              "workspace",
              "project",
            );
            expect(state.setActiveTaskId).not.toHaveBeenCalled();
          } else {
            expect(state.setActiveTaskId).toHaveBeenCalledExactlyOnceWith(next);
            expect(state.navigateToProject).not.toHaveBeenCalled();
          }
        }
      }
    },
  );

  it.each([
    ["oldest_first", "ArrowUp", false],
    ["newest_first", "ArrowUp", false],
    ["oldest_first", "ArrowDown", true],
  ] as const)(
    "navigates from the archive selection in %s order with %s and Shift=%s",
    async (order, key, shiftKey) => {
      Object.defineProperty(HTMLElement.prototype, "scrollIntoView", {
        configurable: true,
        value: vi.fn(),
      });
      onTestFinished(() => {
        Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView");
      });
      state.realSidebar = true;
      state.activeTaskId = "archive";
      state.ui = { sidebar: { sort: "creation", order } };
      state.tasks = new Map(
        [...state.tasks].filter(([, task]) => task.tid! >= 4),
      );
      state.attention = new Set([4, 5]);
      const container = roots.create();
      roots.render(h(App, {}), container);

      expect(container.querySelector(".sidebar-new-task")).not.toBeNull();
      expect(
        Array.from(
          container.querySelectorAll(".sidebar-item[data-tid]"),
          (row) => row.getAttribute("data-tid"),
        ).sort(),
      ).toEqual(["4", "5"]);

      await act(() => {
        document.dispatchEvent(
          new KeyboardEvent("keydown", { key, altKey: true, shiftKey }),
        );
      });

      expect(state.setActiveTaskId).toHaveBeenCalledExactlyOnceWith("5");
      expect(state.navigateToProject).not.toHaveBeenCalled();
      expect(state.navigateHome).not.toHaveBeenCalled();
    },
  );

  function selectOtherLocations() {
    const path = "/outside/project";
    state.activeWorkspace = "";
    state.activeProject = path;
    state.hasNewTaskRow = false;
    state.workspaces = [
      {
        ...state.workspaces[0]!,
        name: "",
        projects: [{ name: path, path, virtual: false, exists: true }],
      },
    ];
    state.tasks = new Map(
      [...state.tasks].map(([uuid, task]) => [
        uuid,
        { ...task, workspace: "", projectPath: path },
      ]),
    );
  }

  it("wraps between rendered task rows without New Task in Other locations", async () => {
    Object.defineProperty(HTMLElement.prototype, "scrollIntoView", {
      configurable: true,
      value: vi.fn(),
    });
    onTestFinished(() => {
      Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView");
    });
    state.realSidebar = true;
    selectOtherLocations();
    state.ui = { sidebar: { sort: "creation", order: "oldest_first" } };
    state.tasks = new Map(
      [...state.tasks].filter(([, task]) => task.tid! >= 4),
    );
    const container = roots.create();

    for (const [key, active, next] of [
      ["ArrowDown", "5", "4"],
      ["ArrowUp", "4", "5"],
    ] as const) {
      state.activeTaskId = active;
      state.setActiveTaskId.mockClear();
      roots.render(h(App, {}), container);
      expect(container.querySelector(".sidebar-new-task")).toBeNull();
      expect(
        Array.from(
          container.querySelectorAll(".sidebar-item[data-tid]"),
          (row) => row.getAttribute("data-tid"),
        ).sort(),
      ).toEqual(["4", "5"]);

      await act(() => {
        document.dispatchEvent(
          new KeyboardEvent("keydown", { key, altKey: true }),
        );
      });

      expect(state.setActiveTaskId).toHaveBeenCalledExactlyOnceWith(next);
      expect(state.navigateToProject).not.toHaveBeenCalled();
      expect(state.navigateHome).not.toHaveBeenCalled();
    }
  });

  it.each([
    ["oldest_first", "ArrowDown", "1", "1"],
    ["oldest_first", "ArrowUp", "5", "5"],
    ["newest_first", "ArrowDown", "5", "5"],
    ["newest_first", "ArrowUp", "2", "1"],
  ] as const)(
    "starts browse-only navigation with no selected task in %s order with %s",
    async (order, key, plainNext, attentionNext) => {
      selectOtherLocations();
      state.ui = { sidebar: { sort: "creation", order } };
      state.activeTaskId = null;
      state.attention = new Set([1, 5]);
      roots.render(h(App, {}), roots.create());

      for (const [shiftKey, next] of [
        [false, plainNext],
        [true, attentionNext],
      ] as const) {
        state.setActiveTaskId.mockClear();
        await act(() => {
          document.dispatchEvent(
            new KeyboardEvent("keydown", { key, altKey: true, shiftKey }),
          );
        });

        expect(state.setActiveTaskId).toHaveBeenCalledExactlyOnceWith(next);
      }
      expect(state.navigateToProject).not.toHaveBeenCalled();
      expect(state.navigateHome).not.toHaveBeenCalled();
    },
  );

  it.each([
    ["creation", "oldest_first", "2", "3"],
    ["activity", "oldest_first", "3", "2"],
    ["creation", "newest_first", "3", "2"],
    ["activity", "newest_first", "2", "3"],
  ] as const)(
    "jumps to attention in both directions with %s and %s",
    async (sort, order, down, up) => {
      state.ui = { sidebar: { sort, order } };
      state.activeTaskId = "4";
      state.attention = new Set([2, 3]);
      const container = roots.create();
      roots.render(h(App, {}), container);

      for (const [key, next] of [
        ["ArrowDown", down],
        ["ArrowUp", up],
      ]) {
        state.setActiveTaskId.mockClear();
        await act(() => {
          document.dispatchEvent(
            new KeyboardEvent("keydown", { key, altKey: true, shiftKey: true }),
          );
        });
        expect(state.setActiveTaskId).toHaveBeenCalledExactlyOnceWith(next);
      }
      expect(state.navigateToProject).not.toHaveBeenCalled();
    },
  );
});

describe("completion-aware task loading", () => {
  const roots = ownedRoots();

  it("passes live partial loading to Sidebar and both session view paths", () => {
    const active = {
      actionRefusals: testTaskActionRefusals,
      ...makeTaskState(41, false, false, "Known task"),
      status: "completed" as const,
    };
    state.activeTaskId = "41";
    state.tasks = new Map([[active.uuid, active]]);
    state.connected = true;
    state.tasksLoaded = false;

    renderToString(h(App, {}));

    expect(latest(componentProps.sidebar)).toMatchObject({
      tasksLoading: true,
    });
    expect(latest(componentProps.sidebar).propNames).toContain("tasksLoading");
    expect(latest(componentProps.sidebar).propNames).not.toContain("loading");
    expect(latest(componentProps.sessionView)).toEqual({
      tasksLoading: true,
      tid: 41,
    });

    state.tasksLoaded = true;
    renderToString(h(App, {}));

    expect(latest(componentProps.sidebar).tasksLoading).toBe(false);
    expect(latest(componentProps.sessionView)).toEqual({
      tasksLoading: false,
      tid: 41,
    });

    state.activeTaskId = null;
    state.tasks = new Map();
    state.activeWorkspace = "workspace";
    state.activeProject = "project";
    state.draftView = makeDraftView();
    state.tasksLoaded = false;
    renderToString(h(App, {}));

    expect(latest(componentProps.sidebar).tasksLoading).toBe(true);
    expect(latest(componentProps.draftSessionView)).toEqual({
      tasksLoading: true,
    });

    state.tasksLoaded = true;
    renderToString(h(App, {}));

    expect(latest(componentProps.sidebar).tasksLoading).toBe(false);
    expect(latest(componentProps.draftSessionView)).toEqual({
      tasksLoading: false,
    });
  });

  it("shows the task layout without a connection overlay when disconnected", () => {
    const active = {
      actionRefusals: testTaskActionRefusals,
      ...makeTaskState(42, false, false, "Disconnected task"),
      status: "completed" as const,
    };
    state.activeTaskId = "42";
    state.tasks = new Map([[active.uuid, active]]);
    state.connected = false;
    state.tasksLoaded = false;

    const html = renderToString(h(App, {}));

    expect(latest(componentProps.sidebar).tasksLoading).toBe(false);
    expect(componentProps.sessionView).toHaveLength(0);
    expectPlaceholderFrame(html, "disconnected");
    expect(html).not.toContain("connection-overlay");
    expect(html).not.toContain("Connecting…");
  });

  it.each([
    { draft: "empty", text: "", remount: false, closeKey: "Escape" },
    { draft: "typed", text: "draft text", remount: false, closeKey: "k" },
    { draft: "typed", text: "draft text", remount: true, closeKey: "Escape" },
  ])(
    "keeps search focused and restores the $draft draft on $closeKey (remount: $remount)",
    async ({ text, remount, closeKey }) => {
      const container = roots.create();
      state.activeWorkspace = "workspace";
      state.activeProject = "project";
      const draft = {
        ...makeDraftView(),
        text,
        metadataReady: false,
        submitReady: false,
      };
      state.draftView = draft;
      roots.render(h(App, {}), container);

      const composer =
        container.querySelector<HTMLTextAreaElement>("textarea")!;
      expect(composer.value).toBe(text);
      expect(document.activeElement).toBe(composer);
      await pressSearchKey("k");

      const search = container.querySelector(".search-input");
      expect(search).not.toBeNull();
      expect(document.activeElement).toBe(search);

      state.entryPoints = [
        {
          name: "implement",
          task_type: "implement",
          default_agent: "claude",
          allowed_agents: ["claude", "codex"],
          description: "Implement a change",
          model_class: "general",
          read_only: false,
        },
      ];
      state.draftView = {
        ...draft,
        viewKey: remount ? "composition:remounted" : draft.viewKey,
        metadataReady: true,
        entryPoint: "implement",
      };
      roots.render(h(App, {}), container);

      expect(container.querySelector(".search-input")).toBe(search);
      expect(container.querySelector("textarea") === composer).toBe(!remount);
      expect(document.activeElement).toBe(search);

      const target = container.querySelector(
        text ? "textarea" : ".task-type-picker",
      );
      expect(target).not.toBeNull();
      await pressSearchKey(closeKey);
      expect(container.querySelector(".search-input")).toBeNull();
      expect(document.activeElement).toBe(target);
    },
  );

  function pressSearchKey(key: string) {
    return act(() => {
      document.activeElement!.dispatchEvent(
        new KeyboardEvent("keydown", {
          bubbles: true,
          ctrlKey: key === "k",
          key,
        }),
      );
    });
  }

  it("defers focus when an active task mounts under search", async ({
    onTestFinished,
  }) => {
    Object.defineProperty(HTMLElement.prototype, "scrollIntoView", {
      configurable: true,
      value: vi.fn(),
    });
    onTestFinished(() => {
      Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView");
    });
    const container = roots.create();
    state.activeWorkspace = "workspace";
    state.activeProject = "project";
    state.draftView = makeDraftView();
    roots.render(h(App, {}), container);
    await pressSearchKey("k");
    const search = container.querySelector(".search-input");
    expect(search).not.toBeNull();
    expect(document.activeElement).toBe(search);

    const task = {
      ...makeTaskState(41, true, false, "Active task", true),
      status: "active" as const,
    };
    state.draftView = null;
    state.activeTaskId = "41";
    state.tasks = new Map([[task.uuid, task]]);
    roots.render(h(App, {}), container);
    const composer = container.querySelector("textarea");
    expect(composer).not.toBeNull();
    expect(document.activeElement).toBe(search);

    await pressSearchKey("Escape");
    expect(document.activeElement).toBe(composer);
  });

  it("defers draft focus until search and the command error both close", async () => {
    const container = roots.create();
    state.activeWorkspace = "workspace";
    state.activeProject = "project";
    const draft = { ...makeDraftView(), text: "draft text" };
    state.draftView = draft;
    roots.render(h(App, {}), container);
    await pressSearchKey("k");
    const search = container.querySelector(".search-input");
    expect(search).not.toBeNull();
    expect(document.activeElement).toBe(search);

    await act(() => {
      search!.dispatchEvent(
        new KeyboardEvent("keydown", {
          key: "Alt",
          altKey: true,
          bubbles: true,
        }),
      );
    });
    const popup = container.querySelector(".search-popup")!;
    expect(popup.classList.contains("alt-held")).toBe(true);

    state.serverError = { message: "Pending command error" };
    state.draftView = { ...draft, viewKey: "composition:remounted" };
    roots.render(h(App, {}), container);
    const dialog = container.querySelector(".command-error-dialog");
    const composer = container.querySelector("textarea");
    expect(dialog).not.toBeNull();
    expect(composer).not.toBeNull();
    expect(document.activeElement).toBe(dialog!.querySelector("button"));

    await act(() => {
      document.activeElement!.dispatchEvent(
        new KeyboardEvent("keyup", { key: "Alt", bubbles: true }),
      );
    });
    await pressSearchKey("Escape");
    expect(state.dismissServerError).toHaveBeenCalledOnce();
    state.serverError = null;
    roots.render(h(App, {}), container);
    expect(document.activeElement).toBe(search);
    expect(popup.classList.contains("alt-held")).toBe(false);

    await pressSearchKey("Escape");
    expect(container.querySelector(".search-input")).toBeNull();
    expect(document.activeElement).toBe(composer);
  });

  it("autofocuses the next cached task after leaving task details open", async () => {
    const container = roots.create();
    state.activeWorkspace = "workspace";
    state.activeProject = "project";
    const first = {
      ...makeTaskState(41, true, false, "First task", true),
      status: "active" as const,
      everLoaded: true,
    };
    const second = {
      ...makeTaskState(42, true, false, "Second task", true),
      status: "active" as const,
      everLoaded: true,
    };
    state.tasks = new Map([
      [first.uuid, first],
      [second.uuid, second],
    ]);
    state.activeTaskId = "41";
    roots.render(h(App, {}), container);

    const pane = container.querySelector('[data-tid="41"]')!;
    await act(() => {
      pane.querySelector<HTMLButtonElement>(".task-bar-panel-toggle")!.click();
    });
    expect(pane.querySelector(".task-panel")).not.toBeNull();

    state.activeTaskId = "42";
    roots.render(h(App, {}), container);

    expect(container.querySelector('[data-tid="41"]')).toBe(pane);
    expect(pane.querySelector(".task-panel")).toBeNull();
    const composer = container.querySelector<HTMLTextAreaElement>(
      '[data-tid="42"] textarea',
    )!;
    expect(document.activeElement).toBe(composer);
    composer.blur();
    await pressSearchKey("x");
    expect(document.activeElement).toBe(composer);
  });

  it("keeps the composer unfocused after search closes on a coarse pointer", async ({
    onTestFinished,
  }) => {
    const media = globalThis.matchMedia;
    const match = vi
      .spyOn(globalThis, "matchMedia")
      .mockImplementation((query) =>
        Object.assign(media(query), { matches: query === "(pointer: coarse)" }),
      );
    onTestFinished(() => {
      match.mockRestore();
    });

    const container = roots.create();
    state.activeWorkspace = "workspace";
    state.activeProject = "project";
    state.draftView = { ...makeDraftView(), text: "draft text" };
    roots.render(h(App, {}), container);
    const composer = container.querySelector("textarea");
    expect(composer).not.toBeNull();
    expect(document.activeElement).toBe(document.body);

    await pressSearchKey("k");
    expect(document.activeElement).toBe(
      container.querySelector(".search-input"),
    );
    await pressSearchKey("Escape");
    await act(async () => {
      await new Promise<void>((resolve) =>
        requestAnimationFrame(() => {
          resolve();
        }),
      );
    });
    expect(document.activeElement).toBe(document.body);
  });

  describe("search and cached task overlays", () => {
    const firstPane = '[data-tid="41"]';
    const secondPane = '[data-tid="42"]';
    const preview = {
      kind: "history_entries",
      anchor: "before:first",
      retainsPrompt: false,
      messagesRemoved: 1,
      scope: "scope-1",
      canRevertFiles: false,
    } satisfies UndoPending;

    beforeEach(() => {
      state.activeWorkspace = "workspace";
      state.activeProject = "project";
      state.agents = [
        agentInfoEntry({
          name: "claude",
          driver: "claude",
          supports_steering: true,
          availability: "available",
        }),
      ];
    });

    function mockScrolling(cleanup: (fn: () => void) => void) {
      Object.defineProperty(HTMLElement.prototype, "scrollIntoView", {
        configurable: true,
        value: vi.fn(),
      });
      cleanup(() => {
        Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView");
      });
    }

    function mount(undo?: UndoPending | true) {
      const first = {
        ...makeTaskState(41, true, false, "First task", true),
        status: "active" as const,
        agentName: "claude",
        everLoaded: true,
      };
      if (undo) {
        first.messages = [{ id: "first", type: "user", content: [], seq: 1 }];
        first.replacementEvents = new Map([
          [
            1,
            {
              type: "item/started",
              item_type: "user_message",
              item_id: "first",
              history_boundary: { anchor: "before:first", kind: "user" },
            },
          ],
        ]);
        first.historyOperations = { fork: {}, undo: { first_user: "jsonl" } };
        if (undo !== true) first.undoPending = undo;
      }
      const second = {
        ...makeTaskState(42, true, false, "Second task", true),
        status: "active" as const,
        agentName: "claude",
        everLoaded: true,
      };
      state.activeTaskId = "41";
      state.tasks = new Map([
        [first.uuid, first],
        [second.uuid, second],
      ]);
      const root = roots.create();
      roots.render(h(App, {}), root);
      return { root, first };
    }

    async function openUndo(
      root: HTMLDivElement,
      task: TaskState,
      pending: UndoPending,
    ) {
      await act(() => {
        root
          .querySelector<HTMLButtonElement>(firstPane + " .undo-btn")!
          .click();
      });
      state.tasks = new Map(state.tasks).set(task.uuid, {
        ...task,
        undoPending: pending,
      });
      roots.render(h(App, {}), root);
    }

    function setUpHistory(cleanup: (fn: () => void) => void) {
      state.realNavigation = true;
      const initial = location.pathname;
      cleanup(() => {
        history.replaceState(null, "", initial);
      });
      history.replaceState(null, "", "/task/41");
      history.pushState(null, "", "/task/42");
      history.back();
      return actPoll({
        description: "initial A history entry",
        ready: () => location.pathname === "/task/41",
      });
    }

    async function navigate(
      root: HTMLElement,
      direction: "back" | "forward",
      pane: string,
    ) {
      await actStep(() => {
        history[direction]();
      });
      await actPoll({
        description: "requested task pane is visible",
        ready: () =>
          root.querySelector<HTMLElement>(pane)?.style.display === "contents",
      });
    }

    async function editTitle(root: HTMLElement) {
      await act(() => {
        root
          .querySelector<HTMLButtonElement>(
            firstPane + " .task-bar-panel-toggle",
          )!
          .click();
      });
      await act(() => {
        root
          .querySelector<HTMLButtonElement>(
            firstPane + ' [aria-label="Edit title"]',
          )!
          .click();
      });
      const input = root.querySelector<HTMLInputElement>(
        firstPane + " .task-panel input",
      )!;
      expect(document.activeElement).toBe(input);
      await act(() => {
        input.value = "Unsaved title";
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });
      return input;
    }

    async function pasteText(target: Element) {
      const event = new Event("paste", { bubbles: true, cancelable: true });
      Object.defineProperty(event, "clipboardData", {
        value: { getData: () => "clipboard text" },
      });
      await act(() => {
        target.dispatchEvent(event);
      });
      return event;
    }

    it("shows undo progress and disables the undo trigger while applying", ({
      onTestFinished,
    }) => {
      mockScrolling(onTestFinished);
      const { root } = mount({
        kind: "applying",
        anchor: preview.anchor,
        retainsPrompt: preview.retainsPrompt,
        requestId: "apply-request",
      });

      expect(
        root.querySelector('.undo-progress-banner[role="status"]')?.textContent,
      ).toBe("Undoing…");
      expect(root.querySelector(".undo-result-banner")).toBeNull();
      expect(
        root.querySelector<HTMLButtonElement>(firstPane + " .undo-btn")
          ?.disabled,
      ).toBe(true);
    });

    it("keeps undo progress visible when history reload removes the target", ({
      onTestFinished,
    }) => {
      mockScrolling(onTestFinished);
      const { root, first } = mount({
        kind: "applying",
        anchor: preview.anchor,
        retainsPrompt: preview.retainsPrompt,
        requestId: "apply-request",
      });
      const indicator = () =>
        root.querySelector(firstPane + ' .undo-progress-banner[role="status"]');
      expect(indicator()?.textContent).toBe("Undoing…");

      const refusing = {
        ...first,
        actionRefusals: {
          ...testTaskActionRefusals,
          undo: "Native undo is already in progress",
        },
      };
      const reloading = resetTaskForReload(refusing, undefined);
      state.tasks = new Map(state.tasks).set(first.uuid, reloading);
      roots.render(h(App, {}), root);
      expect(root.querySelector(firstPane + " .undo-btn")).toBeNull();
      expect(indicator()?.textContent).toBe("Undoing…");

      const completed = applyTaskControl(reloading, {
        type: "undo_result",
        tid: first.tid!,
        correlation_id: "apply-request",
        output: "Undo complete",
      });
      state.tasks = new Map(state.tasks).set(first.uuid, completed);
      roots.render(h(App, {}), root);
      expect(indicator()).toBeNull();
      expect(
        root.querySelector(firstPane + " .undo-result-banner")?.textContent,
      ).toBe("Undo complete");
    });

    it("leaves paste on a focused Undo preview out of the active composer", async ({
      onTestFinished,
    }) => {
      mockScrolling(onTestFinished);
      const { root } = mount(preview);
      const menu = root.querySelector(".undo-menu")!;
      const composer = root.querySelector<HTMLTextAreaElement>(
        firstPane + " textarea",
      )!;
      expect(document.activeElement).toBe(menu);

      const paste = await pasteText(menu);

      expect.soft(paste.defaultPrevented).toBe(false);
      expect.soft(composer.value).toBe("");
      expect(document.activeElement).toBe(menu);
    });

    it.each(["draft", "active"])(
      "ignores a body paste behind a command error in the %s view",
      async (view) => {
        let root: HTMLDivElement;
        if (view === "draft") {
          state.draftView = { ...makeDraftView(), metadataReady: false };
          root = roots.create();
          roots.render(h(App, {}), root);
        } else {
          ({ root } = mount());
        }
        const composer = root.querySelector<HTMLTextAreaElement>("textarea")!;
        expect(document.activeElement).toBe(composer);

        state.serverError = { message: "Command failed" };
        roots.render(h(App, {}), root);
        const dismiss = root.querySelector<HTMLButtonElement>(
          ".command-error-dialog button",
        )!;
        expect(document.activeElement).toBe(dismiss);
        dismiss.blur();
        expect(document.activeElement).toBe(document.body);

        const paste = await pasteText(document.body);

        expect.soft(paste.defaultPrevented).toBe(false);
        expect.soft(composer.value).toBe("");
        expect(document.activeElement).toBe(document.body);
      },
    );

    it("does not record overlay-close focus restoration on coarse pointers", async ({
      onTestFinished,
    }) => {
      let coarse = false;
      const media = globalThis.matchMedia;
      const match = vi
        .spyOn(globalThis, "matchMedia")
        .mockImplementation((query) =>
          Object.assign(media(query), {
            matches: coarse && query === "(pointer: coarse)",
          }),
        );
      onTestFinished(() => {
        match.mockRestore();
      });
      const { root } = mount();
      const composer = root.querySelector(firstPane + " textarea");
      expect(composer).not.toBeNull();
      expect(document.activeElement).toBe(composer);

      const details = root.querySelector<HTMLButtonElement>(
        firstPane + " .task-bar-panel-toggle",
      )!;
      details.focus();
      expect(document.activeElement).toBe(details);

      mockScrolling(onTestFinished);
      coarse = true;
      await pressSearchKey("k");
      const search = root.querySelector(".search-input")!;
      expect(document.activeElement).toBe(search);
      await act(() => {
        search.dispatchEvent(
          new KeyboardEvent("keydown", { key: "Escape", bubbles: true }),
        );
        coarse = false;
      });
      expect(root.querySelector(".search-input")).toBeNull();
      expect(root.querySelector(firstPane + " textarea")).toBe(composer);
      expect(document.activeElement).toBe(details);
    });

    it("closes search before the Undo preview and preserves the Undo trigger", async ({
      onTestFinished,
    }) => {
      mockScrolling(onTestFinished);
      const { root, first } = mount(true);
      await openUndo(root, first, preview);
      const menu = root.querySelector(".undo-menu");
      expect(menu).not.toBeNull();
      expect(document.activeElement).toBe(menu);

      await pressSearchKey("k");
      expect(document.activeElement).toBe(root.querySelector(".search-input"));
      await act(() => {
        root.querySelector<HTMLElement>(".search-footer")!.click();
      });
      expect(root.querySelector(".undo-menu")).toBe(menu);
      expect(state.dismissUndo).not.toHaveBeenCalled();

      await pressSearchKey("Escape");
      roots.render(h(App, {}), root);
      expect(root.querySelector(".search-input")).toBeNull();
      expect(root.querySelector(".undo-menu")).toBe(menu);
      expect(state.dismissUndo).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(menu);

      const trigger = root.querySelector(".undo-btn");
      await pressSearchKey("Escape");
      roots.render(h(App, {}), root);
      expect(root.querySelector(".undo-menu")).toBeNull();
      expect(state.dismissUndo).toHaveBeenCalledExactlyOnceWith(41);
      expect(document.activeElement).toBe(trigger);
    });

    it("keeps the unsaved title editor open when Escape closes search", async ({
      onTestFinished,
    }) => {
      mockScrolling(onTestFinished);
      const { root } = mount();
      const input = await editTitle(root);
      await pressSearchKey("k");
      expect(document.activeElement).toBe(root.querySelector(".search-input"));
      await pressSearchKey("Escape");
      expect(root.querySelector(".search-input")).toBeNull();
      expect(root.querySelector(".task-panel input")).toBe(input);
      expect(input.value).toBe("Unsaved title");
    });

    it("discards the title editor when history leaves a cached pane", async ({
      onTestFinished,
    }) => {
      mockScrolling(onTestFinished);
      await setUpHistory(onTestFinished);
      const { root } = mount();
      await editTitle(root);
      await navigate(root, "forward", secondPane);
      await pressSearchKey("k");
      const search = root.querySelector(".search-input")!;
      expect(document.activeElement).toBe(search);

      await navigate(root, "back", firstPane);
      expect(document.activeElement).toBe(search);
      expect(root.querySelector(".task-panel")).toBeNull();
      await pressSearchKey("Escape");
      expect(root.querySelector(".search-input")).toBeNull();

      await navigate(root, "forward", secondPane);
      await navigate(root, "back", firstPane);
      expect(root.querySelector(".task-panel")).toBeNull();
    });

    const previews = [
      preview,
      {
        kind: "requesting",
        requestId: "pending",
        anchor: "before:first",
        retainsPrompt: false,
      },
    ] satisfies UndoPending[];

    it.each(previews)(
      "dismisses a $kind Undo preview when Back leaves the task pane for Home",
      async (pending) => {
        mockScrolling(onTestFinished);
        state.realNavigation = true;
        state.activeWorkspace = null;
        state.activeProject = null;
        const initial = location.pathname;
        onTestFinished(() => {
          history.replaceState(null, "", initial);
        });
        history.replaceState(null, "", "/");
        history.pushState(null, "", "/task/41");

        const { root } = mount(pending);
        const menu = root.querySelector(".undo-menu");
        expect(menu).not.toBeNull();
        expect(document.activeElement).toBe(menu);

        await actStep(() => {
          history.back();
        });
        await actPoll({
          description: "Home is visible and the task pane is hidden",
          ready: () =>
            root.querySelector(".welcome-page-container") !== null &&
            root.querySelector<HTMLElement>(firstPane)?.style.display ===
              "none",
        });
        await pressSearchKey("k");
        expect(document.activeElement).toBe(
          root.querySelector(".search-input"),
        );

        await navigate(root, "forward", firstPane);
        const search = root.querySelector(".search-input");
        expect(search).not.toBeNull();
        expect(root.querySelector(".undo-menu")).toBeNull();
        expect(document.activeElement).toBe(search);
        expect(state.dismissUndo).toHaveBeenCalledExactlyOnceWith(41);
      },
    );

    it.each(previews)(
      "dismisses a $kind Undo preview when history leaves a cached pane",
      async (pending) => {
        mockScrolling(onTestFinished);
        await setUpHistory(onTestFinished);
        const { root } = mount(pending);
        const menu = root.querySelector(".undo-menu");
        expect(menu).not.toBeNull();
        expect(document.activeElement).toBe(menu);

        await navigate(root, "forward", secondPane);
        await pressSearchKey("k");
        const search = root.querySelector(".search-input")!;
        expect(document.activeElement).toBe(search);

        await navigate(root, "back", firstPane);
        expect(root.querySelector(".undo-menu")).toBeNull();
        expect(state.dismissUndo).toHaveBeenCalledExactlyOnceWith(41);
        expect(document.activeElement).toBe(search);
        await pressSearchKey("Escape");
        expect(root.querySelector(".search-input")).toBeNull();
        expect(state.dismissUndo).toHaveBeenCalledTimes(1);
      },
    );
  });

  it("closes search on disconnect and ignores its shortcut until reconnect", async () => {
    const container = roots.create();
    state.activeWorkspace = "workspace";
    state.activeProject = "project";
    const pressSearch = () => {
      document.dispatchEvent(
        new KeyboardEvent("keydown", {
          bubbles: true,
          ctrlKey: true,
          key: "k",
        }),
      );
    };

    roots.render(h(App, {}), container);
    await act(pressSearch);
    expect(componentProps.searchPopup).toHaveLength(1);

    state.serverError = { message: "Pending command error" };
    roots.render(h(App, {}), container);
    expect(container.querySelector(".command-error-dialog")).not.toBeNull();

    state.connected = false;
    state.tasksLoaded = false;
    componentProps.searchPopup.length = 0;
    roots.render(h(App, {}), container);
    expectPlaceholderFrame(container.innerHTML, "disconnected");
    expect(container.querySelector(".command-error-dialog")).not.toBeNull();
    await act(pressSearch);
    expect(componentProps.searchPopup).toHaveLength(0);

    state.connected = true;
    state.serverError = null;
    roots.render(h(App, {}), container);
    expect(componentProps.searchPopup).toHaveLength(0);
    await act(pressSearch);
    expect(componentProps.searchPopup).toHaveLength(1);
  });

  it("updates search and welcome components from partial to complete task lists", async () => {
    const container = roots.create();
    state.connected = true;
    state.tasksLoaded = false;

    await act(() => {
      render(h(App, {}), container);
    });
    expect(latest(componentProps.welcomePage)).toEqual({ tasksLoaded: false });

    await act(() => {
      document.dispatchEvent(
        new KeyboardEvent("keydown", {
          bubbles: true,
          ctrlKey: true,
          key: "k",
        }),
      );
    });
    expect(latest(componentProps.searchPopup)).toEqual({
      tasksLoaded: false,
      scopeContext: null,
    });

    state.tasksLoaded = true;
    await act(() => {
      render(h(App, {}), container);
    });

    expect(latest(componentProps.welcomePage)).toEqual({ tasksLoaded: true });
    expect(latest(componentProps.searchPopup)).toEqual({
      tasksLoaded: true,
      scopeContext: null,
    });
  });

  it("passes the current project's workspace paths to search", async () => {
    const container = roots.create();
    state.activeWorkspace = "workspace";
    state.activeProject = "project";
    state.workspaces = [
      {
        name: "workspace",
        projects: [
          {
            name: "project",
            path: "/work/project",
            virtual: false,
            exists: true,
          },
          {
            name: "sibling",
            path: "/work/sibling",
            virtual: false,
            exists: true,
          },
        ],
        default_agent: "",
        default_task_type: "",
        discovery: "ready",
      },
      {
        name: "other",
        projects: [
          {
            name: "project",
            path: "/other/project",
            virtual: false,
            exists: true,
          },
        ],
        default_agent: "",
        default_task_type: "",
        discovery: "ready",
      },
    ];
    roots.render(h(App, {}), container);

    await act(() => {
      document.dispatchEvent(
        new KeyboardEvent("keydown", {
          bubbles: true,
          ctrlKey: true,
          key: "k",
        }),
      );
    });

    expect(latest(componentProps.searchPopup).scopeContext).toEqual({
      workspace: "workspace",
      projectPath: "/work/project",
      workspaceProjectPaths: ["/work/project", "/work/sibling"],
    });
  });

  it("keeps a late deep-link loading until it appears or the list completes", () => {
    const tid = 43;
    state.activeTaskId = String(tid);
    state.connected = true;
    state.tasksLoaded = false;

    expect(renderToString(h(App, {}))).toContain("Loading task…");
    expect(componentProps.sessionView).toHaveLength(0);

    const appeared = {
      actionRefusals: testTaskActionRefusals,
      ...makeTaskState(tid, false, false, "Late task"),
      status: "completed" as const,
    };
    state.tasks = new Map([[appeared.uuid, appeared]]);
    const partialHtml = renderToString(h(App, {}));

    expect(latest(componentProps.sessionView)).toEqual({
      tasksLoading: true,
      tid,
    });
    expect(partialHtml).not.toContain("Loading task…");
    expect(partialHtml).not.toContain(`Task ${tid} not found`);

    state.tasks = new Map();
    expect(renderToString(h(App, {}))).toContain("Loading task…");
    expect(renderToString(h(App, {}))).not.toContain(`Task ${tid} not found`);

    state.tasksLoaded = true;
    const completeHtml = renderToString(h(App, {}));

    expect(completeHtml).toContain(`Task ${tid} not found`);
    expect(completeHtml).not.toContain("Loading task…");
  });
});

describe("Home task shell", () => {
  const roots = ownedRoots();

  it.each([
    { name: "unloaded history", child: false, archiveRefusal: null },
    { name: "killable descendant", child: true, archiveRefusal: null },
    {
      name: "archive refused",
      child: false,
      archiveRefusal: "Archiving is unavailable",
    },
  ])(
    "uses catalog admission for sidebar Alt-click with $name",
    async ({ child, archiveRefusal }) => {
      state.realSidebar = true;
      const task = {
        ...makeTaskState(7),
        status: "completed" as const,
        historyLoaded: false,
        actionRefusals: { ...testTaskActionRefusals, archive: archiveRefusal },
      };
      const descendant = {
        ...makeTaskState(8),
        parentTid: 7,
        alive: true,
        canKill: true,
      };
      state.tasks = new Map([[task.uuid, task]]);
      if (child) state.tasks.set(descendant.uuid, descendant);
      const root = roots.create();
      roots.render(h(App, {}), root);
      const row = root.querySelector('.sidebar-item[data-tid="7"]')!;
      const event = new MouseEvent("click", {
        altKey: true,
        bubbles: true,
        cancelable: true,
      });
      await act(() => {
        row.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(archiveRefusal === null);
      if (archiveRefusal === null) {
        expect(state.setArchived).toHaveBeenCalledExactlyOnceWith(7, true);
      } else {
        expect(state.setArchived).not.toHaveBeenCalled();
      }
    },
  );

  it("Home ignores task shortcuts after leaving a task", async () => {
    const previousUrl = location.href;
    const previousState: unknown = history.state;
    onTestFinished(() => {
      history.replaceState(previousState, "", previousUrl);
    });
    history.replaceState(null, "", "/task/7");
    state.realNavigation = true;
    state.hasNewTaskRow = false;
    const task = { ...makeTaskState(7), alive: true, historyLoaded: true };
    state.tasks = new Map([[task.uuid, task]]);

    const root = roots.create();
    roots.render(h(App, {}), root);
    const pressShortcut = (key: string) =>
      document.dispatchEvent(
        new KeyboardEvent("keydown", {
          key,
          ctrlKey: true,
          shiftKey: true,
          bubbles: true,
        }),
      );
    await act(() => {
      pressShortcut("A");
      pressShortcut("E");
    });
    expect(state.setArchived).toHaveBeenCalledExactlyOnceWith(7, true);
    expect(state.closeStdin).toHaveBeenCalledExactlyOnceWith(task.uuid);
    state.setArchived.mockClear();
    state.closeStdin.mockClear();

    const welcomeState = { cydoWelcomeFilter: "retained filter" };
    await act(() => {
      // Commit the route synchronously while act still holds passive effects.
      const debounceRendering = vi
        .spyOn(options, "debounceRendering")
        .mockImplementation((commit) => {
          commit();
        });
      try {
        history.pushState(welcomeState, "", "/");
        window.dispatchEvent(new PopStateEvent("popstate"));
      } finally {
        debounceRendering.mockRestore();
      }
      expect(root.querySelector(".app.welcome-page-container")).not.toBeNull();
      pressShortcut("A");
      pressShortcut("E");
      for (const key of ["ArrowDown", "ArrowUp"]) {
        document.dispatchEvent(
          new KeyboardEvent("keydown", { key, altKey: true }),
        );
      }
    });
    expect(state.setArchived).not.toHaveBeenCalled();
    expect(state.closeStdin).not.toHaveBeenCalled();
    expect(state.setActiveTaskId).not.toHaveBeenCalled();
    expect(location.pathname).toBe("/");

    const historyLength = history.length;
    state.navigateHome.withImplementation(
      () => {
        history.pushState(null, "", "/");
      },
      () => {
        pressShortcut("H");
        pressShortcut("O");
      },
    );
    expect(history.length).toBe(historyLength);
    expect(history.state).toEqual(welcomeState);
  });

  it("mounts the sidebar without a task placeholder on cold Home", () => {
    state.realSidebar = true;
    const task = makeTaskState(7);
    state.tasks = new Map([[task.uuid, task]]);

    const root = roots.create();
    roots.render(h(App, {}), root);

    expect(
      root.querySelector(".app.welcome-page-container > .sidebar"),
    ).not.toBeNull();
    expect(root.querySelector(".session-empty, .task-bar")).toBeNull();
  });
});

describe("welcome theme toggle", () => {
  const roots = ownedRoots();

  it.each([true, false])(
    "offers theme switching without an account strip when connected is %s",
    async (connected) => {
      state.connected = connected;
      state.agentUsage = {
        claude: makeAgentUsage("claude", 42, 1_700_000_000),
      };
      const root = roots.create();
      roots.render(h(App, {}), root);

      const welcome = root.querySelector(".welcome-page-container")!;
      expect(welcome.querySelector(".sidebar-account")).toBeNull();
      const toggle = welcome.querySelector<HTMLButtonElement>(
        ".welcome-corner-controls .theme-toggle",
      )!;
      expect(toggle.title).toBe("Switch to light theme");
      await act(() => {
        toggle.click();
      });
      expect(state.toggleTheme).toHaveBeenCalledOnce();
    },
  );
});
