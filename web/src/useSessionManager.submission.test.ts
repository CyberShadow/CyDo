import {
  agentInfoEntry,
  taskCreatedMessage,
  draftUpdatedMessage,
} from "./testFixtures/controlMessages";
import { reduceTaskEvent } from "./taskFrames";
import { deliverFixtureEvent } from "./testing/isolatedEventFixtures";
import { diskUsageView } from "./testFixtures/diskUsage";
import { testTaskActionRefusals } from "./testFixtures/taskActionRefusals";
import {
  deliverTaskList,
  taskDetailsFixture,
  taskUpdateFixture,
  tasksListFixture,
  type TaskSnapshotFixture,
} from "./test-support/taskSnapshots";
/** @vitest-environment jsdom */

import {
  composer,
  draftBannerMetadata,
  sessionChrome,
  sidebarRow,
  taskComposerSendBlock,
} from "./taskProjections";
import { projectSidebarTasks } from "./sidebarLayout";
import { TaskStore } from "./taskStore";
import { TaskStoreContext, useTidProjection } from "./useTaskStore";

import {
  PROTOCOL_FINGERPRINT,
  type McpStatusSnapshot,
} from "./generated/protocol";
import { OverlayProvider } from "./overlay";
import type { Connection } from "./connection";
import {
  createDraftImageUploads,
  type DraftImageUploader,
  type DraftImageUploads,
} from "./draftImageUploads";
import { DraftImageUploadRefused } from "./draftImages";
import type { DraftImageUploadResponse } from "./protocol";
import { DraftSessionView } from "./components/SessionView";
import { TaskSettingsForm } from "./components/TaskSettingsForm";
import { McpServerList } from "./components/McpServerList";
import renderToString from "preact-render-to-string";
import { waitFor } from "./test-support/waitFor";
import * as draftReconciler from "./draftReconciler";
import { CREATE_DELAY_MS, DRAFT_SAVE_DELAY_MS } from "./draftReconciler";
import { createContext, h, render, type ComponentChildren } from "preact";
import { act } from "preact/test-utils";
import { useContext } from "preact/hooks";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  controlledImageEntry,
  createControlledImageStore,
  publishControlledImageEntry,
  type ControlledImageStore,
} from "./controlledImageStore";
import { actStep } from "./test-support/preactAct";
import type {
  TaskHistoryStartMessage,
  AgnosticEvent,
  ControlMessage,
} from "./protocol";
import { parseRoute } from "./routing";
import { replayStream, type ReplayOperation } from "./testing/replayStreams";
import type { TaskState } from "./types";
import { WriteBatch } from "./writeBatch";
import { deepFreeze } from "./testing/deepFreeze";
import type {
  DraftView,
  DraftViewSnapshot,
  TaskManager,
} from "./useSessionManager";

const fieldWriteId = (): unknown => expect.stringMatching(/^draft-write:.+$/);

function requireWriteId(value: unknown): string {
  if (typeof value !== "string") throw new Error("Expected a field write ID");
  return value;
}

const testState = vi.hoisted(() => {
  const state = {
    uuid: "submission-uuid",
    issuedUuids: new Set<string>(),
    nextUuid: 0,
    hidden: true,
    animationFrames: new Map<number, (timestamp: number) => void>(),
    nextAnimationFrame: 0,
    route: {
      workspace: "source" as string | null,
      project: "project" as string | null,
      tid: null as string | null,
    },
    navigate: vi.fn(),
    addToast: vi.fn(),
    autoConnect: true,
    reload: vi.fn<() => void>(),
    connection: null as {
      onTaskMessage: Connection["onTaskMessage"];
      onUnconfirmedUserMessage: Connection["onUnconfirmedUserMessage"];
      onControlMessage: ((message: ControlMessage) => void) | null;
      onStatusChange: Connection["onStatusChange"];
      onProtocolMismatch: Connection["onProtocolMismatch"];
      createTask: ReturnType<typeof vi.fn>;
      forkTask: ReturnType<typeof vi.fn<Connection["forkTask"]>>;
      deleteTask: ReturnType<typeof vi.fn>;
      sendKill: ReturnType<typeof vi.fn<Connection["sendKill"]>>;
      writeComposer: ReturnType<typeof vi.fn<Connection["writeComposer"]>>;
      recallOutboxItem: ReturnType<
        typeof vi.fn<Connection["recallOutboxItem"]>
      >;
      removeDraftImages: ReturnType<typeof vi.fn>;
      sendMessage: ReturnType<typeof vi.fn<() => never>>;
      requestTaskTypes: ReturnType<typeof vi.fn>;
      requestHistory: ReturnType<typeof vi.fn>;
      unsubscribeHistory: ReturnType<typeof vi.fn>;
      setTaskTitle: ReturnType<typeof vi.fn>;
      mcpReconnect: ReturnType<typeof vi.fn<Connection["mcpReconnect"]>>;
      setTaskOverrides: ReturnType<typeof vi.fn>;
      setDraftSelection: ReturnType<typeof vi.fn>;
      requestTaskPrompts: ReturnType<typeof vi.fn>;
      requestDiskCleanup: ReturnType<
        typeof vi.fn<Connection["requestDiskCleanup"]>
      >;
      requestDiskUsage: ReturnType<
        typeof vi.fn<Connection["requestDiskUsage"]>
      >;
      requestTaskSettings: ReturnType<typeof vi.fn>;
      setEntryPoint: ReturnType<typeof vi.fn>;
      setAgentName: ReturnType<typeof vi.fn>;
      setTaskType: ReturnType<typeof vi.fn<Connection["setTaskType"]>>;
    } | null,
  };
  // The browser location changes synchronously; the router's render may lag.
  const renderedRoute = state.route;
  let navigatedPath: string | null = null;
  state.route = new Proxy(renderedRoute, {
    set(target, key, value) {
      navigatedPath = null;
      return Reflect.set(target, key, value);
    },
  });
  const renderedPath = () => {
    const { workspace, project, tid } = renderedRoute;
    const scope = workspace && project ? `/${workspace}/${project}` : "";
    return tid === null ? scope || "/" : `${scope}/task/${tid}`;
  };
  vi.stubGlobal("location", {
    get pathname() {
      return navigatedPath ?? renderedPath();
    },
    reload: state.reload,
  });
  vi.stubGlobal("CSS", {
    supports: () => false,
    escape: (value: string) => value,
  });
  vi.stubGlobal("matchMedia", () =>
    Object.assign(new EventTarget(), { matches: false }),
  );
  vi.stubGlobal("crypto", {
    randomUUID: () => {
      if (state.issuedUuids.has(state.uuid))
        return `generated-${++state.nextUuid}`;
      state.issuedUuids.add(state.uuid);
      return state.uuid;
    },
  });
  Object.defineProperty(document, "hidden", {
    configurable: true,
    get: () => state.hidden,
  });
  vi.stubGlobal(
    "requestAnimationFrame",
    (callback: (timestamp: number) => void) => {
      const id = ++state.nextAnimationFrame;
      state.animationFrames.set(id, callback);
      return id;
    },
  );
  vi.stubGlobal("cancelAnimationFrame", (id: number) => {
    state.animationFrames.delete(id);
  });

  return Object.assign(state, {
    renderedPath,
    navigateBrowser: (path: string) => {
      navigatedPath = path;
    },
  });
});

const TestRoute = createContext<string | null>(null);

vi.mock("preact-iso", () => ({
  useLocation: () => ({
    route: testState.navigate,
    path: useContext(TestRoute) ?? testState.renderedPath(),
  }),
}));

vi.mock("./connection", () => {
  class MockConnection {
    onTaskMessage: Connection["onTaskMessage"] = null;
    onUnconfirmedUserMessage: ((...args: unknown[]) => void) | null = null;
    onControlMessage: ((message: ControlMessage) => void) | null = null;
    onStatusChange: Connection["onStatusChange"] = null;
    onProtocolMismatch: Connection["onProtocolMismatch"] = null;
    onClientError: ((message: string) => void) | null = null;

    readonly connect = vi.fn(() => {
      if (testState.autoConnect) this.onStatusChange?.("connected");
      this.onControlMessage?.(serverStatus());
    });
    readonly disconnect = vi.fn(() => {
      this.onStatusChange?.("disconnected");
    });
    readonly createTask = vi.fn<Connection["createTask"]>();
    readonly forkTask = vi.fn<Connection["forkTask"]>();
    readonly deleteTask = vi.fn();
    readonly sendKill = vi.fn<Connection["sendKill"]>();
    readonly setTaskTitle = vi.fn();
    readonly mcpReconnect = vi.fn<Connection["mcpReconnect"]>(() => true);
    readonly setTaskOverrides = vi.fn();
    readonly setDraftSelection = vi.fn();
    readonly requestTaskPrompts = vi.fn();
    readonly requestDiskCleanup = vi.fn<Connection["requestDiskCleanup"]>(
      () => true,
    );
    readonly requestDiskUsage = vi.fn<Connection["requestDiskUsage"]>(
      () => true,
    );
    readonly requestTaskSettings = vi.fn();
    readonly setEntryPoint = vi.fn();
    readonly setAgentName = vi.fn();
    readonly setTaskType = vi.fn<Connection["setTaskType"]>();
    readonly writeComposer = vi.fn<Connection["writeComposer"]>(() => true);
    readonly recallOutboxItem = vi.fn<Connection["recallOutboxItem"]>(
      () => true,
    );
    readonly removeDraftImages = vi.fn();
    readonly sendMessage = vi.fn(() => {
      throw new Error("Legacy message transport used");
    });
    readonly requestTaskTypes = vi.fn();
    readonly requestHistory = vi.fn(() => true);
    readonly unsubscribeHistory = vi.fn();
    readonly sendAgentDialogResponse = vi.fn();
    readonly sendAskUserResponse = vi.fn();

    constructor() {
      testState.connection = this;
    }
  }

  return { Connection: MockConnection };
});

import {
  getLiveTaskForTest,
  useDraftComposer,
  useTaskManager,
} from "./useSessionManager";

type ManagerUnderTest = ReturnType<typeof useTaskManager> & {
  draftView: DraftView | null;
};
let manager: ManagerUnderTest | null = null;
let root: HTMLDivElement;
let showDraftComposer: boolean;
let imageStore: ControlledImageStore;
let draftImageUploads: DraftImageUploads;

const storedDraftImage = {
  id: "image",
  name: "image.png",
  media_type: "image/png",
};

async function publishDraftImages(tid: number, images = [storedDraftImage]) {
  await act(() => {
    testState.connection!.onControlMessage?.({
      type: "draft_images_updated",
      tid,
      draft_images: { images, seq: 1 },
    });
  });
}

function seedEditorImage(editorId: string) {
  const entry = {
    resetToken: 0,
    generation: 0,
    reading: new Set<symbol>(),
    images: [
      {
        id: "image",
        dataURL: "data:image/png;base64,aQ==",
        file: new Blob(["i"], { type: "image/png" }),
        name: "image.png",
        mediaType: "image/png",
      },
    ],
    refusals: [],
    listeners: new Set<() => void>(),
  };
  imageStore.entries.set(editorId, entry);
  return entry;
}

function publishedTasks(store: TaskManager["store"]) {
  const tasks = new Map<
    string,
    NonNullable<ReturnType<typeof store.getTask>>
  >();
  store.forEachTask((task, uuid) => tasks.set(uuid, task));
  return tasks;
}

let renderOrdinaryComposer:
  | ((manager: TaskManager) => ComponentChildren)
  | undefined;

function ManagerProbe() {
  const taskManager = useTaskManager(
    testState.addToast,
    imageStore,
    draftImageUploads,
  );
  const draftView = useDraftComposer(taskManager.draftComposer);
  manager = { ...taskManager, draftView };
  const { tasksLoaded } = manager;
  const draftTask = useTidProjection(
    draftView?.remoteTid ?? null,
    draftBannerMetadata,
    manager.store,
  );
  if (renderOrdinaryComposer) return renderOrdinaryComposer(manager);
  if (!showDraftComposer || !draftView) return null;
  return h(
    TaskStoreContext.Provider,
    { value: manager.store },
    h(OverlayProvider, {
      children: h(DraftSessionView, {
        key: draftView.viewKey,
        draftView,
        imageStore,
        draftImageUploads,
        taskDriver: draftTask?.driver,
        draftReturn: draftTask?.draftReturn,
        savedTypeAllowedAgents:
          draftTask && manager.taskTypeInfo(draftTask)?.allowed_agents,
        serverDraftImages: draftTask?.serverDraftImages,
        heicConversion: manager.heicConversion,
        getHeicConversion: manager.getHeicConversion,
        connectionStatus: manager.connectionStatus,
        tasksLoading: !tasksLoaded,
        entryPoints: manager.entryPoints,
        agents: manager.agents,
        theme: "dark",
        onToggleTheme: () => {},
        onToggleSidebar: () => {},
      }),
    }),
  );
}

function serverStatus(
  initialEvents = 500,
): Extract<ControlMessage, { type: "server_status" }> {
  return {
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
      history: { initial_events: initialEvents },
      usage: { coloring: "pace", remaining: false },
      sidebar: { order: "oldest_first", sort: "creation" },
    },
    heic_conversion: { available: false },
    auth_enabled: false,
  };
}

function replyWithEmptyHistory(
  connection: NonNullable<typeof testState.connection>,
  tid: number,
  state?: Extract<ControlMessage, { type: "task_state" }>,
): void {
  connection.onControlMessage?.({
    type: "task_history_start",
    outline: [],
    tid,
    total: 0,
    window_start: 0,
    history_length: 0,
    user_before_window: false,
    epoch: "test-epoch",
    generation: 1,
  });
  if (state) connection.onControlMessage?.(state);
  connection.onControlMessage?.({ type: "task_history_end", tid });
}

async function renderManager(): Promise<ManagerUnderTest> {
  await act(() => {
    render(h(ManagerProbe, {}), root);
  });
  return manager!;
}

function commitRouteBeforePassiveEffects(
  beforeEffects: (committed: ManagerUnderTest) => void,
): Promise<void> {
  return act(() => {
    render(h(ManagerProbe, {}), root);
    beforeEffects(manager!);
  });
}

function waitForManagerCall(assertCall: () => void): Promise<void> {
  // These calls are made by handlers and their timers, so polling does not
  // depend on a render or passive effect flushing during the wait.
  return act(() => waitFor(assertCall));
}

async function flushAnimationFrames(): Promise<void> {
  const callbacks = [...testState.animationFrames.values()];
  testState.animationFrames.clear();
  await act(() => {
    for (const callback of callbacks) callback(0);
  });
}

async function bootstrapProject(): Promise<void> {
  await renderManager();
  await act(() => {
    testState.connection!.onControlMessage?.({
      type: "workspaces_list",
      workspaces: [
        {
          name: "source",
          projects: [
            {
              name: "project",
              path: "/source-project",
              virtual: false,
              exists: true,
            },
          ],
          default_agent: "agent",
          default_task_type: "entry",
          discovery: "ready",
        },
        {
          name: "other",
          projects: [
            {
              name: "other-project",
              path: "/other-project",
              virtual: false,
              exists: true,
            },
          ],
          default_agent: "agent",
          default_task_type: "entry",
          discovery: "ready",
        },
      ],
    } satisfies ControlMessage);
    testState.connection!.onControlMessage?.({
      type: "task_types_list",
      workspace: "",
      project_path: "",
      entry_points: [
        {
          name: "entry",
          task_type: "blank",
          default_agent: "agent",
          allowed_agents: ["agent", "alternate", "replacement-agent"],
          description: "",
          model_class: "",
          read_only: false,
        },
      ],
      type_info: [],
      default_task_type: "entry",
    } satisfies ControlMessage);
    testState.connection!.onControlMessage?.({
      type: "project_task_types_list",
      workspace: "source",
      project_path: "/source-project",
      entry_points: [
        {
          name: "entry",
          task_type: "blank",
          default_agent: "agent",
          allowed_agents: ["agent", "alternate", "replacement-agent"],
          description: "",
          model_class: "",
          read_only: false,
        },
      ],
      type_info: [],
    } satisfies ControlMessage);
    testState.connection!.onControlMessage?.({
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
    } satisfies ControlMessage);
  });
}

function workspaceCatalog(): ControlMessage {
  return {
    type: "workspaces_list",
    workspaces: [
      {
        name: "source",
        projects: [
          {
            name: "project",
            path: "/source-project",
            virtual: false,
            exists: true,
          },
        ],
        default_agent: "",
        default_task_type: "",
        discovery: "ready",
      },
    ],
  };
}

function globalTaskTypes(
  entryPoint: string,
  taskType: string,
): Extract<ControlMessage, { type: "task_types_list" }> {
  return {
    type: "task_types_list",
    workspace: "",
    project_path: "",
    entry_points: [
      {
        name: `global-${entryPoint}`,
        task_type: taskType,
        default_agent: "agent",
        allowed_agents: ["agent", "alternate", "replacement-agent"],
        description: "",
        model_class: "",
        read_only: false,
      },
    ],
    type_info: [],
    default_task_type: taskType,
  };
}

function projectTaskTypes(
  entryPoint: string,
  taskType: string,
  defaultAgent = "agent",
): Extract<ControlMessage, { type: "project_task_types_list" }> {
  return {
    type: "project_task_types_list",
    workspace: "source",
    project_path: "/source-project",
    entry_points: [
      {
        name: entryPoint,
        task_type: taskType,
        default_agent: defaultAgent,
        allowed_agents: defaultAgent ? [defaultAgent] : [],
        agent_error: defaultAgent ? undefined : "No allowed default agent",
        description: "",
        model_class: "",
        read_only: false,
      },
    ],
    type_info: [],
  };
}

function agents(agent: string): ControlMessage {
  return {
    type: "agents_list",
    agents: [
      agentInfoEntry({
        name: agent,
        driver: "claude",
        supports_steering: true,
        availability: "available" as const,
      }),
    ],
    default_agent: agent,
  };
}

function emitGlobalDefaultProjectBootstrap(
  entryPoint: string,
  taskType: string,
  agent: string,
): void {
  const connection = testState.connection!;
  connection.onControlMessage?.(workspaceCatalog());
  connection.onControlMessage?.(globalTaskTypes(entryPoint, taskType));
  connection.onControlMessage?.(projectTaskTypes(entryPoint, taskType, agent));
  connection.onControlMessage?.(agents(agent));
}

async function bootstrapGlobalDefaultProject(
  entryPoint: string,
  taskType: string,
  agent: string,
): Promise<void> {
  await renderManager();
  await act(() => {
    emitGlobalDefaultProjectBootstrap(entryPoint, taskType, agent);
  });
}

async function prepareSubmittingDraft() {
  await bootstrapProject();

  const draftManager = await renderManager();
  const draftView = draftManager.draftView;
  if (!draftView || draftView.kind !== "resolved") {
    throw new Error("Project root draft view did not resolve");
  }
  await act(() => {
    draftView.onTextChange("submit before acknowledgement");
  });
  await waitForManagerCall(() => {
    expect(testState.connection!.createTask).toHaveBeenCalledWith(
      "source",
      "/source-project",
      "entry",
      "",
      undefined,
      "submission-uuid",
    );
  });
}

async function prepareEditableDraft(): Promise<DraftViewSnapshot> {
  await bootstrapProject();
  const draftView = (await renderManager()).draftView;
  if (!draftView || draftView.kind !== "resolved") {
    throw new Error("Project root draft view did not resolve");
  }
  await act(() => {
    draftView.onTextChange("draft to delete");
  });
  await waitForManagerCall(() => {
    expect(testState.connection!.createTask).toHaveBeenCalledWith(
      "source",
      "/source-project",
      "entry",
      "",
      undefined,
      "submission-uuid",
    );
  });
  await act(() => {
    testState.connection!.onControlMessage?.(
      taskCreatedMessage({
        agent_name: "agent",
        tid: 71,
        workspace: "source",
        project_path: "/source-project",
        correlation_id: "submission-uuid",
      }) satisfies ControlMessage,
    );
    testState.connection!.onControlMessage?.(
      taskUpdateFixture(persistedSnapshot(71, "")),
    );
  });
  await acknowledgeComposerSave(testState.connection!);
  testState.route.tid = "71";
  const attached = (await renderManager()).draftView;
  if (!attached || attached.kind !== "resolved") {
    throw new Error("Created draft view did not attach to its task route");
  }
  return attached;
}

async function prepareCreatingDraft(): Promise<string> {
  await bootstrapProject();
  const draftView = (await renderManager()).draftView;
  if (!draftView || draftView.kind !== "resolved") {
    throw new Error("Project root draft view did not resolve");
  }
  const correlationId = draftView.editorId.slice("composition:".length);
  await act(() => {
    draftView.onTextChange("editing create before acknowledgement");
  });
  await waitForManagerCall(() => {
    expect(testState.connection!.createTask).toHaveBeenCalledWith(
      "source",
      "/source-project",
      "entry",
      "",
      undefined,
      correlationId,
    );
  });
  return correlationId;
}

async function acknowledgeComposerSave(connection: MockSocket) {
  const request = connection.writeComposer.mock.lastCall?.[0];
  if (request?.type !== "set_draft") throw new Error("Expected a draft save");
  const correlation = requireWriteId(request.correlation_id);
  await act(() => {
    connection.onControlMessage?.(
      draftUpdatedMessage(
        request.tid,
        request.base_rev + 1,
        request.content ?? "",
        correlation,
      ),
    );
    connection.onControlMessage?.({
      type: "task_write_result",
      tid: request.tid,
      correlation_id: correlation,
    });
  });
  await flushAnimationFrames();
}

function activeSnapshot(tid: number) {
  return {
    action_refusals: testTaskActionRefusals,
    tid,
    child_count: 0,
    browse_only: false,
    alive: true,
    resumable: false,
    input_state: "ready" as const,
    agent_bound: false,
    isProcessing: true,
    status: "active",
    workspace: "source",
    project_path: "/source-project",
  } satisfies TaskSnapshotFixture;
}

function persistedSnapshot(tid: number, draft = "persisted draft B") {
  return {
    action_refusals: testTaskActionRefusals,
    tid,
    child_count: 0,
    browse_only: false,
    alive: false,
    resumable: false,
    agent_bound: false,
    isProcessing: false,
    status: "pending",
    workspace: "source",
    project_path: "/source-project",
    draft,
    task_type: "blank",
    entry_point: "entry",
    agent_name: "agent",
  } satisfies TaskSnapshotFixture;
}

function tasksList(
  tasks: TaskSnapshotFixture[],
  complete = true,
): ControlMessage {
  return tasksListFixture(tasks, complete);
}

async function seedOrdinaryTask(
  tid = 42,
  draft = "A",
): Promise<{
  connection: NonNullable<typeof testState.connection>;
  task: NonNullable<ReturnType<TaskManager["getByTid"]>>;
}> {
  await renderManager();
  const connection = testState.connection!;
  await act(() => {
    deliverTaskList(connection.onControlMessage, [
      {
        ...activeSnapshot(tid),
        isProcessing: false,
        draft,
      },
    ]);
  });
  const task = manager!.getByTid(tid);
  if (!task) throw new Error("Expected seeded ordinary task");
  return { connection, task };
}

async function seedPreCatalogPersistedDraft(
  snapshot: TaskSnapshotFixture,
): Promise<DraftViewSnapshot> {
  testState.route.tid = String(snapshot.tid);
  await renderManager();
  const connection = testState.connection!;
  await act(() => {
    connection.onControlMessage?.(workspaceCatalog());
    connection.onControlMessage?.(globalTaskTypes("entry", "global-type"));
    connection.onControlMessage?.(agents("agent"));
    testState.uuid = `pre-catalog-${snapshot.tid}-uuid`;
    deliverTaskList(connection.onControlMessage, [snapshot]);
    testState.uuid = "submission-uuid";
  });
  const view = (await renderManager()).draftView;
  if (!view || view.kind !== "resolved")
    throw new Error("Expected persisted editor before the catalog arrives");
  return view;
}

function acknowledgeSubmission(tid: number, correlationId = "submission-uuid") {
  testState.connection!.onControlMessage?.(
    taskCreatedMessage({
      agent_name: "agent",
      tid,
      workspace: "source",
      project_path: "/source-project",
      correlation_id: correlationId,
    }) satisfies ControlMessage,
  );
  const draft: unknown = testState.connection!.createTask.mock.lastCall?.[3];
  testState.connection!.onControlMessage?.(
    taskUpdateFixture(
      persistedSnapshot(tid, typeof draft === "string" ? draft : ""),
    ),
  );
}

function acceptSubmission(
  tid: number,
  browserNonce: string,
  text: string,
  socket = testState.connection!,
) {
  socket.onUnconfirmedUserMessage?.(
    tid,
    {
      type: "item/started",
      item_id: `accepted-${browserNonce}`,
      item_type: "user_message",
      content: [{ type: "text", text }],
    },
    browserNonce,
    undefined,
    undefined,
    undefined,
    undefined,
    null,
  );
}

type MockSocket = NonNullable<typeof testState.connection>;

function sealRequests(connection: MockSocket) {
  return connection.writeComposer.mock.calls
    .map(([request]) => request)
    .filter((request) => request.type === "seal_draft");
}

function historyError(socket: MockSocket, tid: number) {
  socket.onControlMessage?.({
    type: "error",
    tid,
    operation: "request_history",
    message: "Task history is unavailable",
  });
}

describe("submission acknowledgement routing", () => {
  function resetFixture() {
    sessionStorage.clear();
    testState.route.workspace = "source";
    testState.route.project = "project";
    testState.route.tid = null;
    testState.uuid = "submission-uuid";
    testState.issuedUuids.clear();
    testState.nextUuid = 0;
    testState.hidden = true;
    testState.animationFrames.clear();
    testState.nextAnimationFrame = 0;
    testState.autoConnect = true;
    testState.connection = null;
    testState.navigate
      .mockReset()
      .mockImplementation(testState.navigateBrowser);
    testState.addToast.mockReset();
    manager = null;
    showDraftComposer = false;
    renderOrdinaryComposer = undefined;
    root = document.createElement("div");
    imageStore = createControlledImageStore();
    draftImageUploads = createDraftImageUploads(
      vi.fn<DraftImageUploader>(() => new Promise(() => {})),
    );
  }

  beforeEach(resetFixture);

  afterEach(async () => {
    await act(() => {
      render(null, root);
    });
    vi.useRealTimers();
    testState.hidden = true;
    testState.animationFrames.clear();
  });

  function catalogTask(tid: number) {
    const current = manager!;
    const task = current.getByTid(tid)!;
    const model = current.readComposerForTest!(tid);
    expect(model).toBeDefined();
    return {
      task: { ...task, uuid: "<task uuid>" },
      model,
      local: current.ordinaryDraftStore.read(task.uuid),
    };
  }

  function forceOrdinaryCatalog(connection: MockSocket, tid: number) {
    connection.onControlMessage?.({
      type: "task_prompts",
      tid,
      first_message: { outcome: "none" },
      system_prompt: { outcome: "none" },
      first_message_template: "",
      system_prompt_template: null,
    });
  }

  async function compareCatalogPaths<T>(
    receive: (forceOrdinary: boolean) => Promise<T>,
  ) {
    const normal = await receive(false);
    await act(() => {
      render(null, root);
    });
    // Give each run the same route, empty stores and generated ID sequence.
    resetFixture();
    const ordinary = await receive(true);
    expect(normal).toStrictEqual(ordinary);
    return normal;
  }

  function reconnectCatalog(
    connection: MockSocket,
    rows: TaskSnapshotFixture[],
    fallback: boolean,
    deleted: number[] = [],
    baseRev = 0,
  ) {
    connection.onStatusChange?.("connected");
    connection.onControlMessage?.(workspaceCatalog());
    const full = tasksListFixture(rows, true);
    connection.onControlMessage?.(
      fallback
        ? { ...full, catalog_rev: baseRev + deleted.length }
        : {
            type: "tasks_resume",
            catalog_epoch: full.catalog_epoch!,
            base_rev: baseRev,
            catalog_rev: baseRev + deleted.length,
            draft_images_seq: full.draft_images_seq,
            tasks: [],
            deleted,
          },
    );
  }

  it.each([
    "idle",
    "server draft",
    "cleared offline",
    "edited offline",
    "pending seal",
    "outbox",
    "draft frame",
    "image frame",
    "second disconnect",
  ] as const)(
    "recovers the same %s composer on an empty resume and a full list",
    async (scenario) => {
      await compareCatalogPaths(async (fallback) => {
        await bootstrapProject();
        const connection = testState.connection!;
        const tid = 42;
        const row = {
          ...activeSnapshot(tid),
          draft:
            scenario === "server draft" || scenario === "cleared offline"
              ? "Saved draft"
              : undefined,
          outbox:
            scenario === "outbox"
              ? [
                  {
                    id: "queued",
                    state: "queued" as const,
                    text: "Earlier prompt",
                    images: [],
                  },
                ]
              : undefined,
        };
        await act(() => connection.onControlMessage?.(tasksList([row])));
        const uuid = manager!.getByTid(tid)!.uuid;
        await act(() => {
          if (scenario === "pending seal") {
            manager!.ordinaryDraftStore.edit(uuid, "Interrupted submission");
            expect(manager!.send(uuid, "Interrupted submission")).toBe(true);
          }
          if (scenario === "cleared offline") {
            manager!.ordinaryDraftStore.edit(uuid, "");
          }
          connection.onStatusChange?.("disconnected");
          if (scenario === "edited offline")
            manager!.ordinaryDraftStore.edit(uuid, "Unsaved offline edit");
        });
        await act(() => {
          reconnectCatalog(connection, [row], fallback);
          switch (scenario) {
            case "draft frame":
              connection.onControlMessage?.({
                type: "draft_updated",
                tid,
                rev: 1,
                op: "set",
                text: "Peer edit",
              });
              break;
            case "image frame":
              connection.onControlMessage?.({
                type: "draft_images_updated",
                tid,
                draft_images: { seq: 1, images: [storedDraftImage] },
              });
              break;
            case "second disconnect":
              connection.onStatusChange?.("disconnected");
              reconnectCatalog(connection, [row], fallback);
              break;
          }
        });
        const local = manager!.ordinaryDraftStore.read(uuid) ?? "";
        if (scenario === "cleared offline") expect(local).toBe("");
        if (scenario === "edited offline")
          expect(local).toBe("Unsaved offline edit");
        if (scenario === "pending seal")
          expect(local).toBe("Interrupted submission");
        await act(() => {
          manager!.ordinaryDraftStore.edit(uuid, local);
        });
        const recovered = catalogTask(tid);
        const {
          base,
          interrupted,
          local: modelLocal,
          op,
          saveTrigger,
          tid: modelTid,
        } = recovered.model!;
        return {
          ...recovered,
          model: {
            base,
            interrupted,
            local: modelLocal,
            op,
            saveTrigger,
            tid: modelTid,
          },
        };
      });
    },
  );

  describe.each(["empty resume", "focused resume", "full list"] as const)(
    "%s after a catalog row arrives without its follow-up",
    (recovery) => {
      it.each([
        { change: "peer draft set", text: "Peer draft", rev: 2 },
        { change: "own draft save", text: "Saved edit", rev: 2 },
        { change: "sent seal", text: "", rev: 2 },
        { change: "recall", text: "Queued prompt\n\nOriginal draft", rev: 2 },
        { change: "return", text: "Queued prompt\n\nOriginal draft", rev: 2 },
        { change: "image add", text: "Original draft", rev: 1 },
        { change: "image remove", text: "Original draft", rev: 1 },
        { change: "title", text: "Original draft", rev: 1 },
      ] as const)("recovers a $change", async ({ change, text, rev }) => {
        await bootstrapProject();
        const connection = testState.connection!;
        const tid = 42;
        const queued = {
          id: "queued-item",
          state: "queued" as const,
          text: "Queued prompt",
          images: [],
        };
        const before: TaskSnapshotFixture = {
          ...activeSnapshot(tid),
          isProcessing: false,
          draft: "Original draft",
          draft_rev: 1,
          title: "Original title",
          outbox: change === "recall" || change === "return" ? [queued] : [],
          draft_images:
            change === "image remove"
              ? { seq: 1, images: [storedDraftImage] }
              : { seq: 0, images: [] },
        };
        const after: TaskSnapshotFixture = {
          ...before,
          draft: text,
          draft_rev: rev,
          title: change === "title" ? "Renamed task" : before.title,
          outbox: [],
          draft_images:
            change === "image add"
              ? { seq: 1, images: [storedDraftImage] }
              : change === "image remove"
                ? { seq: 2, images: [] }
                : before.draft_images,
        };
        testState.route.tid = String(tid);
        await renderManager();
        await act(() => {
          deliverTaskList(connection.onControlMessage, [before]);
        });
        const uuid = manager!.getByTid(tid)!.uuid;

        await act(() => {
          switch (change) {
            case "own draft save":
              manager!.ordinaryDraftStore.edit(uuid, text);
              manager!.saveDraft(tid, "edit");
              break;
            case "sent seal":
              expect(manager!.send(uuid, before.draft!)).toBe(true);
              break;
            case "recall":
              manager!.recallOutboxItem(tid, queued.id);
              break;
            case "title":
              manager!.setTaskTitle(tid, after.title!, vi.fn());
              break;
          }
        });
        expect(
          connection.writeComposer.mock.calls.map(([write]) => write),
        ).toEqual(
          change === "own draft save"
            ? [
                expect.objectContaining({
                  type: "set_draft",
                  base_rev: 1,
                  content: text,
                }),
              ]
            : change === "sent seal"
              ? [
                  expect.objectContaining({
                    type: "seal_draft",
                    base_rev: 1,
                    text: before.draft,
                  }),
                ]
              : [],
        );

        let catalogRev = 1;
        const publishRow = (
          snapshot: TaskSnapshotFixture,
          revision: number,
        ) => {
          const { task, draft_images_seq } = taskUpdateFixture(snapshot);
          connection.onControlMessage?.({
            type: "task_catalog_updated",
            catalog_rev: revision,
            draft_images_seq,
            task,
          });
        };
        await act(() => {
          if (change === "sent seal") {
            const seal = connection.writeComposer.mock.lastCall![0];
            if (seal.type !== "seal_draft") throw new Error("Expected a seal");
            const outbox = [{ ...queued, id: seal.item_id, text: seal.text }];
            publishRow({ ...after, outbox }, catalogRev++);
            connection.onControlMessage?.({
              type: "draft_updated",
              tid,
              rev,
              op: "seal",
              text,
              outbox,
              correlation_id: seal.correlation_id,
            });
            connection.onControlMessage?.({
              type: "task_write_result",
              tid,
              correlation_id: requireWriteId(seal.correlation_id),
            });
            const sending = [{ ...outbox[0]!, state: "sending" as const }];
            publishRow({ ...after, outbox: sending }, catalogRev++);
            connection.onControlMessage?.({
              type: "draft_updated",
              tid,
              rev,
              op: "drain",
              text,
              outbox: sending,
            });
          }
          publishRow(after, catalogRev);
          connection.onStatusChange?.("disconnected");
        });

        if (recovery === "empty resume") {
          testState.route.tid = null;
          await renderManager();
        }
        const full = tasksListFixture([after], true);
        await act(() => {
          connection.onStatusChange?.("connected");
          connection.onControlMessage?.(serverStatus());
          connection.onControlMessage?.(workspaceCatalog());
          connection.onControlMessage?.(
            recovery === "full list"
              ? { ...full, catalog_rev: catalogRev, history_tid: tid }
              : {
                  type: "tasks_resume",
                  catalog_epoch: full.catalog_epoch!,
                  base_rev: catalogRev,
                  catalog_rev: catalogRev,
                  draft_images_seq: full.draft_images_seq,
                  tasks: recovery === "focused resume" ? full.tasks : [],
                  history_tid: recovery === "focused resume" ? tid : undefined,
                  deleted: [],
                },
          );
        });
        await flushAnimationFrames();

        expect(manager!.ordinaryDraftStore.read(uuid) ?? "").toBe(text);
        expect(manager!.getByTid(tid)).toMatchObject({
          title: after.title,
          outbox: [],
          serverDraftImages: after.draft_images,
          composerSendBlock: null,
        });
        expect(connection.writeComposer).toHaveBeenCalledTimes(
          change === "own draft save" || change === "sent seal" ? 1 : 0,
        );
        expect(connection.recallOutboxItem).toHaveBeenCalledTimes(
          change === "recall" ? 1 : 0,
        );
        expect(connection.setTaskTitle).toHaveBeenCalledTimes(
          change === "title" ? 1 : 0,
        );

        await act(() => {
          manager!.ordinaryDraftStore.edit(uuid, "Next edit");
          manager!.saveDraft(tid, "edit");
        });
        expect(connection.writeComposer).toHaveBeenLastCalledWith(
          expect.objectContaining({
            type: "set_draft",
            tid,
            content: "Next edit",
            base_rev: rev,
          }),
        );
      });
    },
  );

  it("unblocks a clean composer after an interrupted title write and empty resume", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    const tid = 42;
    const row = activeSnapshot(tid);
    await act(() => {
      connection.onControlMessage?.(tasksList([row]));
      manager!.setTaskTitle(tid, "Title awaiting confirmation", vi.fn());
    });
    expect(manager!.getByTid(tid)?.composerSendBlock).toBeTruthy();
    await act(() => {
      connection.onStatusChange?.("disconnected");
      reconnectCatalog(connection, [row], false);
    });
    expect(manager!.getByTid(tid)?.composerSendBlock).toBeNull();
  });

  it("holds an offline edit through the reopened socket until the resume confirms it", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    const tid = 42;
    const row = activeSnapshot(tid);
    await act(() => {
      connection.onControlMessage?.(tasksList([row]));
    });
    const uuid = manager!.getByTid(tid)!.uuid;
    await act(() => {
      connection.onStatusChange?.("disconnected");
      manager!.ordinaryDraftStore.edit(uuid, "Typed while offline");
      manager!.saveDraft(tid, "edit");
      expect(connection.writeComposer).not.toHaveBeenCalled();
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      manager!.saveDraft(tid, "edit");
      expect(manager!.isCatalogTaskConfirmed(tid)).toBe(false);
      expect(connection.writeComposer).not.toHaveBeenCalled();
      connection.onControlMessage?.({
        type: "draft_updated",
        tid,
        rev: 1,
        op: "set",
        text: "Peer edit",
      });
      expect(connection.writeComposer).not.toHaveBeenCalled();

      const full = tasksListFixture([row], true);
      connection.onControlMessage?.({
        type: "tasks_resume",
        catalog_epoch: full.catalog_epoch!,
        base_rev: full.catalog_rev!,
        catalog_rev: full.catalog_rev! + 1,
        draft_images_seq: full.draft_images_seq,
        tasks: [],
        deleted: [],
      });
    });
    expect(manager!.isCatalogTaskConfirmed(tid)).toBe(true);
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({ type: "set_draft", tid, base_rev: 1 }),
    );
  });

  it.each([
    { deleted: false, fallback: false },
    { deleted: true, fallback: false },
    { deleted: false, fallback: true },
    { deleted: true, fallback: true },
  ])(
    "reconciles an unacknowledged controlled deletion (deleted: $deleted, fallback: $fallback)",
    async ({ deleted, fallback }) => {
      const view = await prepareEditableDraft();
      const connection = testState.connection!;
      const tid = 71;
      const task = manager!.getByTid(tid)!;
      const row = {
        ...persistedSnapshot(tid, task.serverDraft),
        draft_rev: task.draftRev,
      };
      await act(() => {
        connection.onControlMessage?.(tasksList([row]));
        view.onTextChange("");
      });
      expect(connection.deleteTask).toHaveBeenCalledWith(tid);
      expect(manager!.getByTid(tid)).toBeUndefined();
      const latest = {
        ...row,
        draft: "Last write before the deletion",
        draft_rev: row.draft_rev + 1,
      };
      await act(() => {
        connection.onControlMessage?.({
          ...taskUpdateFixture(latest),
          catalog_rev: 1,
        });
      });
      expect(manager!.getByTid(tid)).toBeUndefined();
      await act(() => {
        connection.onStatusChange?.("disconnected");
        reconnectCatalog(
          connection,
          deleted ? [] : [latest],
          fallback,
          deleted ? [tid] : [],
          1,
        );
      });
      if (deleted) {
        expect(manager!.getByTid(tid)).toBeUndefined();
        expect(manager!.readComposerForTest?.(tid)).toBeUndefined();
      } else {
        expect(manager!.getByTid(tid)?.serverDraft).toBe(latest.draft);
        expect(manager!.readComposerForTest?.(tid)?.local).toBe(latest.draft);
      }
    },
  );

  it.each([
    { deleted: false, fallback: false },
    { deleted: true, fallback: false },
    { deleted: false, fallback: true },
    { deleted: true, fallback: true },
  ])(
    "checkpoints a never-shown draft while its deletion is pending (deleted: $deleted, fallback: $fallback)",
    async ({ deleted, fallback }) => {
      const correlationId = await prepareCreatingDraft();
      const connection = testState.connection!;
      const tid = 72;
      const view = (await renderManager()).draftView;
      if (view?.kind !== "resolved")
        throw new Error("Unbound editor did not resolve");
      const row = {
        ...persistedSnapshot(tid, ""),
        title: "Created before clear",
      };
      await act(() => {
        connection.onControlMessage?.(tasksList([]));
        view.onTextChange("");
        connection.onControlMessage?.(
          taskCreatedMessage({
            agent_name: "agent",
            tid,
            workspace: "source",
            project_path: "/source-project",
            correlation_id: correlationId,
          }),
        );
        connection.onControlMessage?.({
          ...taskUpdateFixture(row),
          catalog_rev: 1,
        });
      });
      expect(connection.deleteTask).toHaveBeenCalledWith(tid);
      expect(manager!.getByTid(tid)).toBeUndefined();
      await act(() => {
        connection.onStatusChange?.("disconnected");
        reconnectCatalog(
          connection,
          deleted ? [] : [row],
          fallback,
          deleted ? [tid] : [],
          1,
        );
      });

      if (deleted) {
        expect(manager!.getByTid(tid)).toBeUndefined();
        expect(manager!.readComposerForTest?.(tid)).toBeUndefined();
      } else {
        expect(manager!.getByTid(tid)?.title).toBe(row.title);
        expect(manager!.readComposerForTest?.(tid)?.local).toBe("");
      }
    },
  );

  it("recovers a controlled text edit without retaining its projected catalog title", async () => {
    await compareCatalogPaths(async (fallback) => {
      const view = await prepareEditableDraft();
      const connection = testState.connection!;
      const tid = 71;
      const task = manager!.getByTid(tid)!;
      const row = {
        ...persistedSnapshot(tid, task.serverDraft),
        title: "Server title",
        draft_rev: task.draftRev,
      };
      await act(() => {
        connection.onControlMessage?.(tasksList([row]));
        view.onTextChange("Unsent controlled edit");
      });
      expect(manager!.getByTid(tid)?.title).toBe("Unsent controlled edit");
      testState.route.tid = null;
      await act(() => {
        connection.onStatusChange?.("disconnected");
        expect(manager!.getByTid(tid)?.title).toBe("Server title");
        reconnectCatalog(connection, [row], fallback);
      });
      expect(manager!.getByTid(tid)?.title).toBe("Server title");
      expect(manager!.readComposerForTest?.(tid)?.local).toBe(
        "Unsent controlled edit",
      );
      return catalogTask(tid);
    });
  });

  it.each(["entry point", "agent"] as const)(
    "restores the saved %s when a controlled selection has no acknowledgement",
    async (field) => {
      await compareCatalogPaths(async (fallback) => {
        await prepareEditableDraft();
        const connection = testState.connection!;
        const tid = 71;
        const task = manager!.getByTid(tid)!;
        const row = {
          ...persistedSnapshot(tid, task.serverDraft),
          draft_rev: task.draftRev,
        };
        await act(() => {
          connection.onControlMessage?.(tasksList([row]));
          const entries = projectTaskTypes("entry", "blank");
          connection.onControlMessage?.({
            ...entries,
            entry_points: [
              ...entries.entry_points,
              ...projectTaskTypes("alternate-entry", "alternate-type")
                .entry_points,
            ],
          });
          connection.onControlMessage?.({
            type: "agents_list",
            agents: ["agent", "alternate"].map((name) =>
              agentInfoEntry({
                name,
                driver: "claude",
                supports_steering: true,
                availability: "available",
              }),
            ),
            default_agent: "agent",
          });
        });
        const view = (await renderManager()).draftView;
        if (view?.kind !== "resolved")
          throw new Error("Controlled draft did not resolve");
        await act(() => {
          if (field === "entry point")
            view.onEntryPointChange("alternate-entry");
          else view.onAgentChange("alternate");
        });
        const edited = (await renderManager()).draftView;
        expect(edited).toMatchObject(
          field === "entry point"
            ? { entryPoint: "alternate-entry" }
            : { agent: "alternate" },
        );
        testState.route.tid = null;
        await act(() => {
          connection.onStatusChange?.("disconnected");
          reconnectCatalog(connection, [row], fallback);
        });
        expect(manager!.getByTid(tid)).toMatchObject({
          entryPoint: row.entry_point,
          agentName: row.agent_name,
        });
        return catalogTask(tid);
      });
    },
  );

  it("initializes the same fresh catalog tasks and composers on both publication paths", async () => {
    const queued = {
      id: "queued",
      state: "queued",
      text: "Earlier prompt",
      images: [],
    } as const;
    const row = {
      ...activeSnapshot(42),
      draft: "Saved draft",
      draft_rev: 7,
      draft_images: { seq: 3, images: [storedDraftImage] },
      outbox: [{ ...queued, images: [] }],
    };
    const packets = [
      tasksList([row], false),
      tasksList([activeSnapshot(43)], true),
    ];

    async function receiveCatalog(ordinary: boolean) {
      await bootstrapProject();
      const current = manager!;
      const connection = testState.connection!;
      const insert = vi.spyOn(current.store as TaskStore, "insertCatalog");
      await act(() => {
        if (ordinary) forceOrdinaryCatalog(connection, row.tid);
        for (const packet of packets) connection.onControlMessage?.(packet);
      });
      expect(insert).toHaveBeenCalledTimes(ordinary ? 0 : packets.length);
      const tasks = [row.tid, 43].map(catalogTask);
      await act(() => {
        current.saveDraft(row.tid, "edit");
      });
      const writesBeforeEdit = connection.writeComposer.mock.calls.length;
      await act(() => {
        current.ordinaryDraftStore.edit(
          current.getByTid(row.tid)!.uuid,
          "Edited draft",
        );
        current.saveDraft(row.tid, "edit");
      });
      const writes = connection.writeComposer.mock.calls.map(
        ([{ correlation_id: _correlation, ...write }]) => write,
      );
      return { tasks, writesBeforeEdit, writes };
    }

    const direct = await compareCatalogPaths(receiveCatalog);
    expect(direct.tasks[0]).toMatchObject({
      local: row.draft,
      task: {
        serverDraft: row.draft,
        ordinaryDraftPresent: true,
        serverDraftImages: row.draft_images,
        outbox: [queued],
        composerSendBlock: null,
      },
    });
    expect(direct.tasks[1]?.local).toBe("");
    expect(direct.writesBeforeEdit).toBe(0);
    expect(direct.writes).toMatchObject([
      {
        type: "set_draft",
        tid: row.tid,
        base_rev: row.draft_rev,
        content: "Edited draft",
      },
    ]);
  });

  it("reconciles catalog rows while a browser write is pending", async () => {
    await compareCatalogPaths(async (ordinary) => {
      await bootstrapProject();
      const current = manager!;
      const connection = testState.connection!;
      const row = { ...activeSnapshot(42), draft: "Saved draft", draft_rev: 4 };
      await act(() => {
        connection.onControlMessage?.(taskUpdateFixture(row));
      });
      const { uuid } = current.getByTid(row.tid)!;
      await act(() => {
        current.ordinaryDraftStore.edit(uuid, "In-flight draft");
        current.saveDraft(row.tid, "edit");
      });
      expect(connection.writeComposer).toHaveBeenCalledOnce();
      const insert = vi.spyOn(current.store as TaskStore, "insertCatalog");
      await act(() => {
        if (ordinary) forceOrdinaryCatalog(connection, 43);
        connection.onControlMessage?.(tasksList([activeSnapshot(43)], false));
        connection.onControlMessage?.(tasksList([row], true));
      });
      expect(insert).not.toHaveBeenCalled();
      expect(current.getByTid(43)).toBeDefined();
      expect(current.getByTid(row.tid)?.uuid).toBe(uuid);
      expect(current.ordinaryDraftStore.read(uuid)).toBe("In-flight draft");

      const tasks = [row.tid, 43].map(catalogTask);
      const write = connection.writeComposer.mock.calls[0]![0];
      await act(() => {
        connection.onControlMessage?.({
          type: "draft_updated",
          tid: row.tid,
          rev: row.draft_rev + 1,
          op: "set",
          text: "In-flight draft",
          correlation_id: write.correlation_id,
        });
        current.ordinaryDraftStore.edit(uuid, "Next edit");
        current.saveDraft(row.tid, "edit");
      });
      expect(connection.writeComposer).toHaveBeenCalledTimes(2);
      expect(connection.writeComposer).toHaveBeenLastCalledWith(
        expect.objectContaining({
          base_rev: row.draft_rev + 1,
          content: "Next edit",
        }),
      );
      return tasks;
    });
  });

  async function bootstrapSettings() {
    testState.route.workspace = null;
    testState.route.project = null;
    await renderManager();
    const receive = testState.connection!.onControlMessage!;
    const status = serverStatus();
    await act(() => {
      receive({
        ...status,
        ui: {
          ...status.ui,
          config_editor: {
            enabled: true,
            config_path: "/config/config.yaml",
            workspace: "cydo-config",
            project_path: "/config",
            files: ["config.yaml"],
          },
        },
      });
      receive({
        ...projectTaskTypes("configure", "configure"),
        workspace: "cydo-config",
        project_path: "/config",
      });
      receive(tasksList([]));
    });
    return receive;
  }

  it("creates one Settings draft and keeps the home route after its focus hint", async () => {
    const receive = await bootstrapSettings();
    const { createTask } = testState.connection!;
    await act(() => {
      manager!.createSettingsDraft("agent");
      manager!.createSettingsDraft("agent");
    });
    expect(manager!.settingsCreatePending).toBe(true);
    expect(createTask.mock.calls).toEqual([
      [
        "cydo-config",
        "/config",
        "configure",
        undefined,
        "agent",
        expect.any(String),
      ],
    ]);
    const correlationId = requireWriteId(createTask.mock.calls[0]?.[5]);
    await act(() => {
      receive(
        taskCreatedMessage({
          tid: 71,
          workspace: "cydo-config",
          project_path: "/config",
          agent_name: "agent",
          correlation_id: correlationId,
        }),
      );
      receive({ type: "focus_hint", from_tid: 0, to_tid: 71 });
    });
    expect(manager!.settingsCreatePending).toBe(false);
    expect(manager!.activeTaskId).toBeNull();
    expect(testState.navigate).not.toHaveBeenCalled();
  });

  it("reports a refused Settings create and permits a retry", async () => {
    const receive = await bootstrapSettings();
    const { createTask } = testState.connection!;
    await act(() => {
      manager!.createSettingsDraft("agent");
    });
    const correlationId = requireWriteId(createTask.mock.calls[0]?.[5]);
    await act(() => {
      receive({
        type: "task_write_result",
        tid: -1,
        correlation_id: correlationId,
        error: "Configure is unavailable",
      });
    });
    expect(manager!.settingsCreatePending).toBe(false);
    expect(manager!.settingsCreateError).toEqual({
      agent: "agent",
      message: "Configure is unavailable",
    });

    await act(() => {
      manager!.createSettingsDraft("agent");
    });
    expect(createTask).toHaveBeenCalledTimes(2);
    expect(createTask.mock.calls[1]?.[5]).not.toBe(correlationId);
    expect(manager!.settingsCreateError).toBeNull();
    expect(manager!.settingsCreatePending).toBe(true);
  });

  it("updates the sidebar when a snapshot only requests End", async () => {
    await bootstrapProject();
    const snapshot = activeSnapshot(42);
    await act(() => {
      deliverTaskList(testState.connection!.onControlMessage, [snapshot]);
    });
    const store = (await renderManager()).store;
    const before = store.projectTid(42, sidebarRow);
    expect(before?.statusClass).toBe("processing");

    await act(() => {
      testState.connection!.onControlMessage?.(
        taskUpdateFixture({ ...snapshot, end_requested: true }),
      );
    });
    const after = store.projectTid(42, sidebarRow);
    expect(after).not.toBe(before);
    expect(after?.statusClass).toBe("ending");
  });

  it("keeps the sidebar project scope when selecting an importable session", async () => {
    await bootstrapProject();
    await act(() => {
      testState.connection!.onControlMessage?.(
        tasksList([
          {
            ...activeSnapshot(42),
            alive: false,
            resumable: true,
            input_state: undefined,
            agent_bound: true,
            isProcessing: false,
            status: "importable",
            import_workspaces: ["source"],
            workspace: "",
          },
          {
            ...activeSnapshot(43),
            workspace: "other",
            project_path: "/other-project",
          },
        ]),
      );
    });

    const projectView = await renderManager();
    expect(
      projectSidebarTasks(
        projectView.store.index("sidebar"),
        projectView.activeWorkspace,
        "/source-project",
      ).map(({ tid }) => tid),
    ).toEqual([42]);

    const href = projectView.getTaskHref("42", projectView.store.getByTid(42));
    Object.assign(testState.route, parseRoute(href));
    const sessionView = await renderManager();

    expect(sessionView.activeTaskId).toBe("42");
    expect({
      href,
      sidebarTids: projectSidebarTasks(
        sessionView.store.index("sidebar"),
        sessionView.activeWorkspace,
        "/source-project",
      ).map(({ tid }) => tid),
    }).toEqual({ href: "/source/project/task/42", sidebarTids: [42] });
  });

  it("allocates one composition UUID on New Task before typing", async () => {
    const allocateUuid = vi.spyOn(crypto, "randomUUID");
    try {
      await bootstrapProject();
      const initial = (await renderManager()).draftView;
      expect(initial).toMatchObject({
        editorId: "composition:submission-uuid",
        viewKey: "composition:submission-uuid",
        disabled: false,
        text: "",
      });
      expect((await renderManager()).draftView?.viewKey).toBe(initial?.viewKey);
      expect(allocateUuid).toHaveBeenCalledTimes(1);
      expect(testState.connection!.createTask).not.toHaveBeenCalled();
    } finally {
      allocateUuid.mockRestore();
    }
  });

  it("creates and saves a whitespace-only New Task draft verbatim", async () => {
    await bootstrapProject();
    const initial = (await renderManager()).draftView;
    if (initial?.kind !== "resolved") throw new Error("Missing editor");
    const connection = testState.connection!;
    const text = "  \n ";
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });

    await act(() => {
      initial.onTextChange(text);
      vi.advanceTimersByTime(CREATE_DELAY_MS);
    });
    expect(connection.createTask).toHaveBeenCalledOnce();

    await act(() => {
      acknowledgeSubmission(71);
    });
    testState.route.tid = "71";
    expect((await renderManager()).draftView).toMatchObject({
      remoteTid: 71,
      text,
    });
    expect(connection.writeComposer).toHaveBeenLastCalledWith(
      expect.objectContaining({ type: "set_draft", tid: 71, content: text }),
    );
  });

  it.each(["discard before the create timer", "  \n "])(
    "retires a composition cleared before its creation timer (draft=%j)",
    async (text) => {
      await bootstrapProject();
      const initial = (await renderManager()).draftView;
      if (initial?.kind !== "resolved") throw new Error("Missing editor");
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });

      await act(() => {
        initial.onTextChange(text);
        initial.onTextChange("");
        vi.advanceTimersByTime(CREATE_DELAY_MS);
      });
      const successor = (await renderManager()).draftView;
      expect(successor).toMatchObject({ text: "", remoteTid: null });
      expect(successor?.viewKey).not.toBe(initial.viewKey);
      expect(testState.connection!.createTask).not.toHaveBeenCalled();
      expect(testState.connection!.writeComposer).not.toHaveBeenCalled();
    },
  );

  it("deletes a persisted whitespace-only pending draft when cleared", async () => {
    const draft = await seedPreCatalogPersistedDraft(
      persistedSnapshot(71, "  "),
    );
    expect(draft.text).toBe("  ");

    await act(() => {
      draft.onTextChange("");
    });

    expect(testState.connection!.deleteTask).toHaveBeenCalledExactlyOnceWith(
      71,
    );
  });

  it("keeps project catalog lookups bounded while typing a new-task draft", async () => {
    const projects = [
      {
        name: "project",
        path: "/source-project",
        virtual: false,
        exists: true,
      },
      ...Array.from({ length: 63 }, (_, index) => ({
        name: `project-${index}`,
        path: `/source-project-${index}`,
        virtual: false,
        exists: true,
      })),
    ];
    const projectFind = vi.spyOn(projects, "find");
    let seedId = 0;
    const taskUuid = vi
      .spyOn(crypto, "randomUUID")
      .mockImplementation(() => `seed-${++seedId}-0000-0000-000000000000`);
    await renderManager();
    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "workspaces_list",
        workspaces: [
          {
            name: "source",
            projects,
            default_agent: "agent",
            default_task_type: "entry",
            discovery: "ready",
          },
        ],
      } satisfies ControlMessage);
      testState.connection!.onControlMessage?.(
        globalTaskTypes("entry", "blank"),
      );
      testState.connection!.onControlMessage?.(
        projectTaskTypes("entry", "blank"),
      );
      testState.connection!.onControlMessage?.(agents("agent"));
      deliverTaskList(
        testState.connection!.onControlMessage,
        Array.from({ length: 160 }, (_, index) => ({
          ...activeSnapshot(index + 1),
          project_path: projects[index % projects.length]!.path,
        })),
      );
    });
    taskUuid.mockRestore();

    expect(
      publishedTasks((await renderManager()).store).size,
    ).toBeGreaterThanOrEqual(160);
    const initial = (await renderManager()).draftView;
    if (!initial || initial.kind !== "resolved") {
      throw new Error("Project draft did not resolve");
    }
    await act(() => {
      initial.onTextChange("a");
    });
    await waitForManagerCall(() => {
      expect(testState.connection!.createTask).toHaveBeenCalled();
    });
    await act(() => {
      testState.connection!.onControlMessage?.(
        taskCreatedMessage({
          agent_name: "agent",
          tid: 10000,
          workspace: "source",
          project_path: "/source-project",
          correlation_id: "submission-uuid",
        }) satisfies ControlMessage,
      );
    });

    expect(projectFind).toHaveBeenCalled();
    // Each draft edit updates the task map and recomputes the sidebar projection.
    // Project lookup must not scale with the 160 tasks on every keystroke.
    projectFind.mockClear();
    for (const text of ["ab", "abc", "abcd"]) {
      const draft = (await renderManager()).draftView;
      if (!draft || draft.kind !== "resolved") {
        throw new Error("Project draft disappeared while typing");
      }
      await act(() => {
        draft.onTextChange(text);
      });
    }

    expect((await renderManager()).draftView).toMatchObject({ text: "abcd" });
    expect(projectFind.mock.calls.length).toBeLessThan(30);
  });

  it("merges arbitrary task-list packets and completes after the terminal merge", async () => {
    testState.route.tid = "2";
    await bootstrapProject();
    const connection = testState.connection!;
    const root = { ...activeSnapshot(1), child_count: 2 };
    const child = {
      ...activeSnapshot(2),
      child_count: 0,
      parent_tid: 1,
    };

    await act(() => {
      deliverTaskList(connection.onControlMessage, [root], false);
    });
    let partial = await renderManager();
    expect(partial.tasksLoaded).toBe(false);
    expect(partial.getByTid(1)).toMatchObject({ childCount: 2 });
    expect(partial.getByTid(2)).toBeUndefined();
    expect(
      projectSidebarTasks(
        partial.store.index("sidebar"),
        partial.activeWorkspace,
        "/source-project",
      ),
    ).toEqual(
      expect.arrayContaining([
        expect.objectContaining({ tid: 1, childCount: 2 }),
      ]),
    );
    expect(connection.requestHistory).not.toHaveBeenCalled();

    await act(() => {
      deliverTaskList(connection.onControlMessage, [], false);
      deliverTaskList(connection.onControlMessage, [child], true);
    });
    partial = await renderManager();
    expect(partial.tasksLoaded).toBe(true);
    expect(partial.getByTid(1)).toBeDefined();
    expect(partial.getByTid(2)).toMatchObject({ childCount: 0, parentTid: 1 });
    expect(connection.requestHistory).toHaveBeenCalledWith(2, "", 500, 0);
  });

  it("discards a deleted task's pending history while another task finishes replaying", async () => {
    testState.route.tid = "1";
    await bootstrapProject();
    const connection = testState.connection!;
    connection.requestHistory.mockReturnValue(true);
    await act(() => {
      deliverTaskList(connection.onControlMessage, [
        activeSnapshot(1),
        activeSnapshot(2),
      ]);
    });
    expect(connection.requestHistory).toHaveBeenCalledWith(1, "", 500, 0);
    expect((await renderManager()).getByTid(1)?.historyLoaded).toBe(false);

    testState.route.tid = "2";
    await renderManager();
    expect(connection.requestHistory).toHaveBeenCalledWith(2, "", 500, 0);

    await act(() => {
      connection.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 1,
      });
      connection.onControlMessage?.({
        type: "task_history_start",
        outline: [],
        tid: 2,
        total: 1,
        window_start: 0,
        history_length: 1,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        2,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "survivor",
          content: [{ type: "text", text: "surviving history" }],
        },
        0,
        undefined,
        { base: null },
      );
      connection.onControlMessage?.({ type: "task_history_end", tid: 2 });
    });

    const settled = await renderManager();
    expect(settled.getByTid(1)).toBeUndefined();
    expect(settled.getByTid(2)).toMatchObject({
      historyLoaded: true,
      messages: [{ type: "user", content: [{ text: "surviving history" }] }],
    });
  });

  it("accepts one-packet empty completion and clears a partial snapshot on reconnect", async () => {
    await bootstrapProject();
    const connection = testState.connection!;

    await act(() => {
      deliverTaskList(connection.onControlMessage, [activeSnapshot(1)], false);
    });
    expect((await renderManager()).getByTid(1)).toBeDefined();
    expect(manager!.tasksLoaded).toBe(false);

    await act(() => {
      connection.onStatusChange?.("disconnected");
    });
    let fresh = await renderManager();
    expect(publishedTasks(fresh.store)).toEqual(new Map());
    expect(fresh.tasksLoaded).toBe(false);

    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      deliverTaskList(connection.onControlMessage, [], true);
    });
    fresh = await renderManager();
    expect(publishedTasks(fresh.store)).toEqual(new Map());
    expect(fresh.tasksLoaded).toBe(true);
  });

  it("rejects malformed, duplicate, and post-terminal task-list packets before mutation", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    const first = activeSnapshot(1);

    await act(() => {
      deliverTaskList(connection.onControlMessage, [first], false);
    });
    expect(() => {
      deliverTaskList(connection.onControlMessage, [first], false);
    }).toThrow("duplicate tid");
    expect(manager!.getByTid(1)).toBeDefined();

    const malformed = {
      ...tasksListFixture([], false),
      tasks: {},
    } as unknown as ControlMessage;
    expect(() => connection.onControlMessage?.(malformed)).toThrow(
      "Invalid tasks list packet",
    );

    const invalid = tasksListFixture(
      [{ ...activeSnapshot(2), child_count: -1 }],
      false,
    ) as unknown as ControlMessage;
    expect(() => connection.onControlMessage?.(invalid)).toThrow(
      "Invalid tasks list entry",
    );
    expect(manager!.getByTid(2)).toBeUndefined();

    const invalidTid = tasksListFixture(
      [{ ...activeSnapshot(3), tid: 0 }],
      false,
    ) as unknown as ControlMessage;
    expect(() => connection.onControlMessage?.(invalidTid)).toThrow(
      "Invalid tasks list entry",
    );
    expect(manager!.getByTid(3)).toBeUndefined();

    expect(() => {
      deliverTaskList(
        connection.onControlMessage,
        [activeSnapshot(4), activeSnapshot(4)],
        false,
      );
    }).toThrow("duplicate tid");
    expect(manager!.getByTid(4)).toBeUndefined();

    await act(() => {
      deliverTaskList(connection.onControlMessage, [activeSnapshot(5)], true);
    });
    expect(() => {
      deliverTaskList(connection.onControlMessage, [activeSnapshot(6)], false);
    }).toThrow("after completion");
    expect(manager!.getByTid(6)).toBeUndefined();
  });

  it.each([
    [
      "a non-boolean alive flag",
      (entry: TaskSnapshotFixture): Record<string, unknown> => ({
        ...entry,
        alive: "false",
      }),
    ],
    [
      "a non-boolean resumable flag",
      (entry: TaskSnapshotFixture): Record<string, unknown> => ({
        ...entry,
        resumable: "false",
        agent_bound: false,
      }),
    ],
    [
      "a non-boolean browse_only flag",
      (entry: TaskSnapshotFixture): Record<string, unknown> => ({
        ...entry,
        browse_only: "false",
      }),
    ],
    [
      "a non-boolean isProcessing flag",
      (entry: TaskSnapshotFixture): Record<string, unknown> => ({
        ...entry,
        isProcessing: 1,
      }),
    ],
  ])(
    "rejects a task-list packet with %s without accepting any of its IDs",
    async (_description, invalidate) => {
      await bootstrapProject();
      const connection = testState.connection!;
      const first = activeSnapshot(21);
      const second = activeSnapshot(22);
      const malformed = {
        ...tasksListFixture([first], false),
        tasks: [first, invalidate(second)],
      } as unknown as ControlMessage;

      expect(() => connection.onControlMessage?.(malformed)).toThrow(
        "Invalid tasks list entry",
      );
      expect((await renderManager()).getByTid(first.tid)).toBeUndefined();
      expect(manager!.getByTid(second.tid)).toBeUndefined();

      await act(() => {
        deliverTaskList(connection.onControlMessage, [first, second]);
      });

      const accepted = await renderManager();
      expect(accepted.getByTid(first.tid)).toBeDefined();
      expect(accepted.getByTid(second.tid)).toBeDefined();
    },
  );

  it.each([
    ["a fractional tid", { tid: 23.5 }],
    ["a fractional child count", { child_count: 0.5 }],
  ])("rejects a task-list entry with %s", async (_description, overrides) => {
    await bootstrapProject();
    const connection = testState.connection!;
    const invalid = tasksListFixture(
      [{ ...activeSnapshot(23), ...overrides }],
      false,
    ) as unknown as ControlMessage;

    expect(() => connection.onControlMessage?.(invalid)).toThrow(
      "Invalid tasks list entry",
    );
    expect(publishedTasks((await renderManager()).store)).toEqual(new Map());
  });

  it("drops a task-list packet after its open epoch closes", async () => {
    await bootstrapProject();
    const connection = testState.connection!;

    await act(() => {
      connection.onStatusChange?.("disconnected");
    });

    deliverTaskList(connection.onControlMessage, [activeSnapshot(24)]);
    await act(() => {});

    const closed = await renderManager();
    expect(closed.getByTid(24)).toBeUndefined();
    expect(closed.tasksLoaded).toBe(false);
  });

  it("reuses a task ID after reconnect discards its partial epoch", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    const task = activeSnapshot(25);

    await act(() => {
      deliverTaskList(connection.onControlMessage, [task], false);
    });
    expect((await renderManager()).getByTid(task.tid)).toBeDefined();

    await act(() => {
      connection.onStatusChange?.("disconnected");
    });
    expect((await renderManager()).getByTid(task.tid)).toBeUndefined();

    await act(() => {
      connection.onStatusChange?.("connected");
      deliverTaskList(connection.onControlMessage, [task]);
    });

    const reconnected = await renderManager();
    expect(reconnected.getByTid(task.tid)).toBeDefined();
    expect(reconnected.tasksLoaded).toBe(true);
  });

  describe.each([false, true])(
    "listed task reconnect stash across disconnect (flushBeforeClose = %s)",
    (flushBeforeClose) => {
      async function seedAdoptedTask(tid: number, settleResume = false) {
        testState.hidden = false;
        await renderManager();
        const connection = testState.connection!;
        const receive = connection.onControlMessage!;
        await act(() => {
          connection.onStatusChange?.("connected");
          receive(serverStatus());
          receive(tasksList([activeSnapshot(1), activeSnapshot(tid)]));
        });
        await flushAnimationFrames();
        const beforeUuid = manager!.getByTid(tid)!.uuid;
        await act(() => {
          manager!.send(beforeUuid, "Seed history");
        });
        replyWithEmptyHistory(connection, tid);
        await flushAnimationFrames();
        const checkpoint = manager!.getByTid(tid)!.historyCheckpoint!;

        await act(() => {
          connection.onStatusChange?.("disconnected");
          connection.onStatusChange?.("connected");
        });
        connection.requestHistory.mockClear();
        await act(() => {
          receive(serverStatus());
          receive(tasksList([activeSnapshot(1), activeSnapshot(tid)]));
        });
        await flushAnimationFrames();
        expect(manager!.getByTid(tid)?.uuid).toBe(beforeUuid);
        expect(manager!.getByTid(tid)?.resume?.phase).toBe("awaiting");

        if (settleResume) {
          replyWithEmptyHistory(connection, tid);
          await flushAnimationFrames();
          expect(manager!.getByTid(tid)?.historyCheckpoint).toBeDefined();
          expect(manager!.getByTid(tid)?.resume).toBeUndefined();
        }
        return { connection, receive, beforeUuid, checkpoint };
      }

      async function closeAndReconnect(
        connection: NonNullable<typeof testState.connection>,
        receive: (frame: ControlMessage) => void,
        frame?: ControlMessage,
      ) {
        if (frame) {
          await act(() => {
            receive(frame);
          });
          if (flushBeforeClose) await flushAnimationFrames();
        }
        // The real Connection changes status before calling onStatusChange.
        connection.requestHistory.mockReturnValue(false);
        await act(() => connection.onStatusChange?.("disconnected"));
        connection.requestHistory.mockReturnValue(true);
        connection.requestHistory.mockClear();
        await act(() => {
          connection.onStatusChange?.("connected");
          receive(serverStatus());
          receive(
            tasksList([
              activeSnapshot(1),
              activeSnapshot(2),
              activeSnapshot(3),
            ]),
          );
        });
        await flushAnimationFrames();
      }

      it.each([false, true])(
        "drops the stash on task_reload (settleResume = %s)",
        async (settleResume) => {
          const { connection, receive } = await seedAdoptedTask(
            2,
            settleResume,
          );

          await closeAndReconnect(connection, receive, {
            type: "task_reload",
            tid: 2,
            reason: "exit",
          });

          expect(connection.requestHistory.mock.calls).toEqual([]);
          expect(manager!.getByTid(2)?.resume).toBeUndefined();
        },
      );

      it("drops the stash on task_deleted", async () => {
        const { connection, receive, beforeUuid } = await seedAdoptedTask(2);

        await closeAndReconnect(connection, receive, {
          type: "task_deleted",
          catalog_rev: 1,
          tid: 2,
        });

        if (flushBeforeClose)
          expect(manager!.getByTid(2)?.uuid).not.toBe(beforeUuid);
        expect(manager!.getByTid(2)?.historyCheckpoint).toBeUndefined();
        expect(manager!.getByTid(2)?.messages).toEqual([]);
        expect(manager!.getByTid(2)?.resume).toBeUndefined();
        expect(connection.requestHistory).not.toHaveBeenCalled();
      });

      it("preserves the stash when no invalidation arrives before close", async () => {
        const { connection, receive, beforeUuid, checkpoint } =
          await seedAdoptedTask(2);

        const insert = vi.spyOn(manager!.store as TaskStore, "insertCatalog");
        await closeAndReconnect(connection, receive);

        expect(insert).not.toHaveBeenCalled();
        expect(manager!.getByTid(3)).toBeDefined();
        expect(manager!.getByTid(2)?.uuid).toBe(beforeUuid);
        expect(manager!.getByTid(2)?.resume?.phase).toBe("awaiting");
        expect(connection.requestHistory.mock.calls).toEqual([
          [2, "", expect.any(Number), 0, checkpoint],
        ]);
      });
    },
  );

  it.each([false, true])(
    "settles an abandoned create deletion while complete=%s",
    async (complete) => {
      const correlationId = await prepareCreatingDraft();
      const connection = testState.connection!;
      const receive = connection.onControlMessage!;
      const creating = (await renderManager()).draftView;
      if (creating?.kind !== "resolved") throw new Error("Missing draft");

      await act(() => {
        receive(tasksList([], complete));
        creating.onTextChange("");
      });
      expect(manager!.tasksLoaded).toBe(complete);
      await act(() => {
        receive(
          taskCreatedMessage({
            tid: 71,
            agent_name: "agent",
            workspace: "source",
            project_path: "/source-project",
            correlation_id: correlationId,
          }),
        );
        receive({ type: "focus_hint", from_tid: 0, to_tid: 71 });
        receive(taskUpdateFixture(persistedSnapshot(71, "")));
      });

      expect(connection.deleteTask.mock.calls).toEqual([[71]]);
      expect(manager!.getByTid(71)).toBeUndefined();
      await act(() => {
        receive({ type: "task_deleted", catalog_rev: 1, tid: 71 });
      });
      expect(manager!.getByTid(71)).toBeUndefined();
    },
  );

  it("uses the later list row after a live upsert for an unlisted task", async () => {
    await renderManager();
    const receive = testState.connection!.onControlMessage!;
    await act(() => {
      deliverTaskList(receive, [activeSnapshot(1)], false);
      receive(
        taskUpdateFixture({
          ...activeSnapshot(2),
          title: "Live title",
          draft: "Live draft",
        }),
      );
    });
    expect(manager!.getByTid(2)).toMatchObject({
      title: "Live title",
      serverDraft: "Live draft",
    });

    await act(() => {
      deliverTaskList(receive, [
        { ...activeSnapshot(2), title: "List title", draft: "List draft" },
      ]);
    });
    expect(manager!.getByTid(2)).toMatchObject({
      title: "List title",
      serverDraft: "List draft",
    });
    expect(manager!.tasksLoaded).toBe(true);
  });

  it.for<ControlMessage>([
    { type: "title_update", tid: 2, title: "Early title" },
    { type: "draft_updated", tid: 2, rev: 1, op: "set", text: "Early draft" },
    {
      type: "draft_images_updated",
      tid: 2,
      draft_images: { seq: 1, images: [] },
    },
    { type: "task_deleted", catalog_rev: 1, tid: 2 },
    { type: "task_reload", tid: 2, reason: "exit" },
    { type: "focus_hint", from_tid: 0, to_tid: 2 },
    {
      type: "ask_user_draft_updated",
      tid: 2,
      tool_use_id: "ask",
      old_draft: { answers: [], comment: "" },
      new_draft: { answers: [], comment: "Early comment" },
    },
    {
      type: "permission_draft_updated",
      tid: 2,
      tool_use_id: "permission",
      old_draft: { reasonOpen: false, reason: "" },
      new_draft: { reasonOpen: true, reason: "Early reason" },
    },
  ] satisfies ControlMessage[])(
    "ignores $type for an unknown task while receiving the catalog",
    async (frame) => {
      await renderManager();
      const connection = testState.connection!;
      const receive = connection.onControlMessage!;
      await act(() => {
        deliverTaskList(receive, [activeSnapshot(1)], false);
      });
      const task = manager!.getByTid(1);
      testState.navigate.mockClear();
      testState.addToast.mockClear();

      await act(() => {
        receive(frame);
      });

      expect(manager!.tasksLoaded).toBe(false);
      expect(manager!.getByTid(2)).toBeUndefined();
      expect(manager!.getByTid(1)).toEqual(task);
      expect(manager!.serverError).toBeNull();
      expect(testState.addToast).not.toHaveBeenCalled();
      expect(testState.navigate).not.toHaveBeenCalled();
      expect(connection.requestHistory).not.toHaveBeenCalled();
    },
  );

  it("retires a listed task deleted before the catalog completes", async () => {
    await renderManager();
    const connection = testState.connection!;
    const receive = connection.onControlMessage!;

    await act(() => {
      deliverTaskList(receive, [activeSnapshot(2)], false);
    });
    expect(manager!.getByTid(2)).toBeDefined();
    await act(() => {
      receive({ type: "task_deleted", catalog_rev: 1, tid: 2 });
    });
    expect(manager!.getByTid(2)).toBeUndefined();
    expect(manager!.tasksLoaded).toBe(false);
    await act(() => {
      deliverTaskList(receive, []);
    });

    expect(manager!.getByTid(2)).toBeUndefined();
    expect(manager!.tasksLoaded).toBe(true);
    expect(sealRequests(connection)).toEqual([]);
  });

  async function seedStashedReconnect(tid: number) {
    testState.hidden = false;
    await renderManager();
    const connection = testState.connection!;
    const receive = connection.onControlMessage!;
    await act(() => {
      connection.onStatusChange?.("connected");
      receive(serverStatus());
      receive(tasksList([activeSnapshot(1), activeSnapshot(tid)]));
    });
    await flushAnimationFrames();
    const beforeUuid = manager!.getByTid(tid)!.uuid;
    await act(() => {
      manager!.send(beforeUuid, "Seed history");
    });
    replyWithEmptyHistory(connection, tid);
    await flushAnimationFrames();
    const checkpoint = manager!.getByTid(tid)!.historyCheckpoint!;

    await act(() => {
      connection.onStatusChange?.("disconnected");
      connection.onStatusChange?.("connected");
    });
    connection.requestHistory.mockClear();
    await act(() => {
      receive(serverStatus());
      receive(tasksList([activeSnapshot(1)], false));
    });
    await flushAnimationFrames();
    return { connection, receive, beforeUuid, checkpoint };
  }

  it("reconciles a stashed task when its catalog row arrives", async () => {
    await compareCatalogPaths(async (ordinary) => {
      const tid = 2;
      const { connection, receive, beforeUuid } =
        await seedStashedReconnect(tid);
      await act(() => {
        if (ordinary) forceOrdinaryCatalog(connection, tid);
        receive(
          tasksList([{ ...activeSnapshot(tid), draft: "Reconnected draft" }]),
        );
      });
      await flushAnimationFrames();

      const restored = catalogTask(tid);
      expect(manager!.getByTid(tid)?.uuid).toBe(beforeUuid);
      const resume = restored.task.resume;
      if (resume?.phase !== "awaiting")
        throw new Error("Expected retained history");
      expect(resume.candidate.carried.uuid).toBe(beforeUuid);
      expect(restored.local).toBe("Reconnected draft\n\nSeed history");
      return {
        ...restored,
        task: {
          ...restored.task,
          resume: {
            ...resume,
            candidate: {
              ...resume.candidate,
              carried: {
                ...resume.candidate.carried,
                uuid: restored.task.uuid,
              },
            },
          },
        },
      };
    });
  });

  it("consumes a stashed task once when task_updated precedes its list row", async () => {
    const { connection, receive, beforeUuid } = await seedStashedReconnect(2);

    await act(() => {
      receive(taskUpdateFixture({ ...activeSnapshot(2), title: "Live title" }));
    });
    await flushAnimationFrames();
    expect(manager!.getByTid(2)?.uuid).toBe(beforeUuid);
    expect(manager!.getByTid(2)?.resume?.phase).toBe("awaiting");
    expect(manager!.getByTid(2)?.title).toBe("Live title");
    expect(connection.requestHistory).toHaveBeenCalledTimes(1);
    expect(connection.requestHistory.mock.calls[0]?.[0]).toBe(2);

    await act(() => {
      receive(tasksList([{ ...activeSnapshot(2), title: "List title" }]));
    });
    await flushAnimationFrames();
    expect(manager!.getByTid(2)?.uuid).toBe(beforeUuid);
    expect(manager!.getByTid(2)?.resume?.phase).toBe("awaiting");
    expect(manager!.getByTid(2)?.title).toBe("List title");
    expect(connection.requestHistory).toHaveBeenCalledTimes(1);
    expect(
      [...publishedTasks(manager!.store).values()].filter(
        (task) => task.tid === 2,
      ),
    ).toHaveLength(1);
  });

  describe.each([false, true])(
    "unlisted task reconnect stash across disconnect (flushBeforeClose = %s)",
    (flushBeforeClose) => {
      const partialRow = tasksList([activeSnapshot(2)], false);
      const liveUpdate: ControlMessage = taskUpdateFixture(activeSnapshot(2));
      const reload: ControlMessage = {
        type: "task_reload",
        tid: 2,
        reason: "exit",
      };
      const deleted: ControlMessage = {
        type: "task_deleted",
        catalog_rev: 1,
        tid: 2,
      };

      async function receiveAndReconnect(
        connection: NonNullable<typeof testState.connection>,
        receive: (frame: ControlMessage) => void,
        frames: ControlMessage[],
      ) {
        await act(() => {
          for (const frame of frames) receive(frame);
        });
        if (flushBeforeClose) await flushAnimationFrames();

        // The real Connection changes status before calling onStatusChange.
        connection.requestHistory.mockReturnValue(false);
        await act(() => connection.onStatusChange?.("disconnected"));
        connection.requestHistory.mockReturnValue(true);
        connection.requestHistory.mockClear();
        await act(() => {
          connection.onStatusChange?.("connected");
          receive(serverStatus());
          receive(tasksList([activeSnapshot(1), activeSnapshot(2)]));
        });
        await flushAnimationFrames();
      }

      it.each([
        { label: "tasks_list row", frame: partialRow },
        { label: "task_updated", frame: liveUpdate },
      ])("preserves the stash adopted by $label", async ({ frame }) => {
        const { connection, receive, beforeUuid, checkpoint } =
          await seedStashedReconnect(2);

        await receiveAndReconnect(connection, receive, [frame]);

        expect(manager!.getByTid(2)?.uuid).toBe(beforeUuid);
        expect(manager!.getByTid(2)?.resume?.phase).toBe("awaiting");
        expect(connection.requestHistory.mock.calls).toEqual([
          [2, "", expect.any(Number), 0, checkpoint],
        ]);
      });

      it.each([
        { label: "task_reload", frames: [reload] },
        { label: "task_deleted", frames: [deleted] },
        { label: "row then task_reload", frames: [partialRow, reload] },
        { label: "task_reload then row", frames: [reload, partialRow] },
      ])("drops the stash on $label", async ({ frames }) => {
        const { connection, receive } = await seedStashedReconnect(2);

        await receiveAndReconnect(connection, receive, frames);

        expect(manager!.getByTid(2)?.historyCheckpoint).toBeUndefined();
        expect(manager!.getByTid(2)?.messages).toEqual([]);
        expect(manager!.getByTid(2)?.resume).toBeUndefined();
        expect(connection.requestHistory).not.toHaveBeenCalled();
      });
    },
  );

  it("ignores focus_hint from an unknown nonzero source matching the route while receiving", async () => {
    testState.route.tid = "2";
    await renderManager();
    const receive = testState.connection!.onControlMessage!;
    await act(() => {
      receive(tasksList([activeSnapshot(1)], false));
    });
    testState.navigate.mockClear();

    await act(() => {
      receive({ type: "focus_hint", from_tid: 2, to_tid: 1 });
    });

    expect(manager!.tasksLoaded).toBe(false);
    expect(testState.navigate).not.toHaveBeenCalled();
  });

  it.each(["  x  ", "  "])(
    "seals ordinary composer text verbatim (%j)",
    async (text) => {
      const { connection, task } = await seedOrdinaryTask(42, text);
      await act(() => {
        expect(manager!.send(task.uuid, text, [])).toBe(true);
      });
      expect(sealRequests(connection)).toEqual([
        expect.objectContaining({ tid: 42, text, image_ids: [] }),
      ]);
    },
  );

  it("does not seal an empty ordinary composer without images", async () => {
    const { connection, task } = await seedOrdinaryTask(42, "");
    await act(() => {
      expect(manager!.send(task.uuid, "", [])).toBe(false);
    });
    expect(sealRequests(connection)).toEqual([]);
  });

  it("requests history again for a quick send before the history error drains", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid);
    testState.hidden = false;
    testState.uuid = "quick-first-send";
    await act(() => {
      manager!.send(task.uuid, "First");
    });
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      500,
      0,
    );
    const first = sealRequests(connection)[0]!;
    await act(() => {
      connection.onControlMessage?.({
        type: "draft_updated",
        tid,
        rev: first.base_rev + 1,
        op: "seal",
        text: "",
        correlation_id: first.correlation_id,
      });
    });
    await flushAnimationFrames();
    historyError(connection, tid);
    expect(testState.animationFrames.size).toBe(1);

    testState.uuid = "quick-second-send";
    await act(() => {
      manager!.send(task.uuid, "Second");
    });
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);

    await flushAnimationFrames();
    replyWithEmptyHistory(connection, tid);
    await flushAnimationFrames();
    expect(sealRequests(connection)).toHaveLength(2);
  });

  it("keeps the replacement request when an older history request fails", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid);
    testState.hidden = false;
    testState.uuid = "before-reload";
    await act(() => {
      manager!.send(task.uuid, "First");
    });
    testState.route.tid = String(tid);
    await renderManager();
    connection.onControlMessage?.({ type: "task_reload", tid, reason: "exit" });
    await flushAnimationFrames();
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);

    historyError(connection, tid);
    testState.uuid = "after-reload";
    await act(() => {
      manager!.send(task.uuid, "Second");
    });
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);

    replyWithEmptyHistory(connection, tid);
    await flushAnimationFrames();
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);
  });

  it("retries ordinary history when reopening a task after its initial history fails", async () => {
    const tid = 42;
    const { connection } = await seedOrdinaryTask(tid);
    await act(() => connection.onControlMessage?.(workspaceCatalog()));
    testState.route.tid = String(tid);
    await renderManager();
    expect(connection.requestHistory).toHaveBeenCalledTimes(1);

    await act(() => {
      historyError(connection, tid);
    });
    expect(manager!.getByTid(tid)?.historyLoaded).toBe(false);
    await renderManager();
    expect(connection.requestHistory).toHaveBeenCalledTimes(1);

    testState.route.tid = null;
    await renderManager();
    expect(connection.requestHistory).toHaveBeenCalledTimes(1);
    testState.route.tid = String(tid);
    await renderManager();
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);
    expect(connection.requestHistory).toHaveBeenLastCalledWith(tid, "", 500, 0);

    await act(() => {
      replyWithEmptyHistory(connection, tid);
    });
    expect(manager!.getByTid(tid)?.historyLoaded).toBe(true);
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);
    expect(sealRequests(connection)).toEqual([]);
  });

  it.each([undefined, "already_sent", "already_returned"])(
    "blocks ordinary Send until a recall settles with %s",
    async (error) => {
      const tid = 42;
      const { connection, task } = await seedOrdinaryTask(tid, "saved");
      await act(() => {
        manager!.recallOutboxItem(tid, "queued-item");
      });
      const recall = connection.recallOutboxItem.mock.lastCall![0];
      expect(manager!.getByTid(tid)?.composerSendBlock).toBe("returning");
      expect(manager!.send(task.uuid, "saved", [])).toBe(false);
      if (!error) {
        await act(() => {
          connection.onControlMessage?.({
            type: "draft_updated",
            tid,
            rev: task.draftRev + 1,
            op: "recall",
            text: "returned\n\nsaved",
            prefix: "returned",
            correlation_id: recall.correlation_id,
            outbox: [],
          });
        });
        expect(manager!.getByTid(tid)?.composerSendBlock).toBe("returning");
      }
      await act(() => {
        connection.onControlMessage?.({
          type: "task_write_result",
          tid,
          correlation_id: recall.correlation_id,
          error,
        });
      });
      expect(manager!.getByTid(tid)?.composerSendBlock).toBeNull();
      expect(sealRequests(connection)).toEqual([]);
    },
  );

  it("settles late Recall without a toast after startup returns the item", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid, "saved");
    const queued = {
      id: "starting-item",
      text: "returned",
      images: [],
      state: "queued" as const,
    };
    await act(() => {
      connection.onControlMessage?.(
        taskUpdateFixture({
          ...activeSnapshot(tid),
          draft: "saved",
          input_state: "starting",
          outbox: [queued],
        }),
      );
      manager!.recallOutboxItem(tid, queued.id);
    });
    const recall = connection.recallOutboxItem.mock.lastCall![0];
    expect(manager!.send(task.uuid, "saved", [])).toBe(false);

    await act(() => {
      connection.onControlMessage?.({
        type: "draft_updated",
        tid,
        rev: task.draftRev + 1,
        op: "return",
        text: "returned\n\nsaved",
        prefix: "returned",
        outbox: [],
      });
    });
    expect(manager!.getByTid(tid)?.outbox).toEqual([]);

    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid,
        correlation_id: recall.correlation_id,
        error: "already_returned",
      });
    });
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(
      "returned\n\nsaved",
    );
    expect(testState.addToast).not.toHaveBeenCalled();
  });

  it("writes one ordinary seal only after the task is unpaused", async () => {
    const tid = 42;
    const prompt = "send after unpause";
    const { connection, task } = await seedOrdinaryTask(tid, prompt);
    const snapshot = {
      ...activeSnapshot(tid),
      isProcessing: false,
      draft: prompt,
    };
    await act(() => {
      connection.onControlMessage?.(
        taskUpdateFixture({
          ...snapshot,
          paused: true,
          action_refusals: {
            ...snapshot.action_refusals,
            send: "Task is paused",
            archive: "Task is paused",
            overrides: "Task is paused",
          },
        }),
      );
    });
    expect(composer(manager!.getByTid(tid)!).composerSendBlock).toBe("paused");
    await act(() => {
      manager!.send(task.uuid, prompt, []);
    });
    expect(sealRequests(connection)).toEqual([]);

    await act(() => {
      connection.onControlMessage?.(taskUpdateFixture(snapshot));
    });
    await act(() => {
      manager!.send(task.uuid, prompt, []);
    });
    expect(sealRequests(connection)).toMatchObject([
      { tid, text: prompt, composer: "", image_ids: [] },
    ]);
  });

  it("blocks ordinary Send for a title write and queues it behind a draft save", async () => {
    const { connection, task } = await seedOrdinaryTask(42, "prompt");
    await act(() => {
      manager!.setTaskTitle(42, "Waiting title", vi.fn());
    });
    expect(manager!.getByTid(42)?.composerSendBlock).toBe("saving");
    expect(manager!.send(task.uuid, "prompt", [])).toBe(false);
    const id = requireWriteId(connection.setTaskTitle.mock.lastCall?.[2]);
    await act(() => {
      manager!.ordinaryDraftStore.edit(task.uuid, "edited while settings wait");
      manager!.saveDraft(42, "edit");
    });
    expect(connection.writeComposer).toHaveBeenLastCalledWith(
      expect.objectContaining({
        type: "set_draft",
        content: "edited while settings wait",
      }),
    );
    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid: 42,
        correlation_id: id,
      });
    });
    expect(manager!.getByTid(42)?.composerSendBlock).toBeNull();
    await act(() => {
      expect(manager!.send(task.uuid, "edited while settings wait", [])).toBe(
        true,
      );
    });
    expect(sealRequests(connection)).toEqual([]);
    await acknowledgeComposerSave(connection);
    expect(sealRequests(connection)).toMatchObject([
      {
        text: "edited while settings wait",
        base_rev: task.draftRev + 1,
        composer: "",
      },
    ]);
    expect(manager!.getByTid(42)?.composerSendBlock).toBe("submitting");
  });

  describe("ordinary Send queued behind a draft save", () => {
    const tid = 42;
    const prompt = "queued prompt";
    const later = "later typing";

    async function queueSend(images: (typeof storedDraftImage)[] = []) {
      const { connection, task } = await seedOrdinaryTask(tid, "");
      if (images.length) await publishDraftImages(tid, images);
      await act(() => {
        manager!.ordinaryDraftStore.edit(task.uuid, prompt);
        manager!.saveDraft(tid, "edit");
        expect(manager!.send(task.uuid, prompt, images)).toBe(true);
      });
      const save = connection.writeComposer.mock.lastCall?.[0];
      if (save?.type !== "set_draft") throw new Error("Expected a draft save");
      expect(sealRequests(connection)).toEqual([]);
      return { connection, task, save };
    }

    it("publishes the queued item and rejects a second Send", async () => {
      const { connection, task } = await queueSend();
      expect(manager!.getByTid(tid)?.isProcessing).toBe(false);
      expect(manager!.getByTid(tid)?.pendingSeals).toMatchObject([
        { text: prompt },
      ]);
      expect(manager!.getByTid(tid)?.composerSendBlock).toBe("saving");
      await act(() => {
        manager!.ordinaryDraftStore.edit(task.uuid, later);
        expect(manager!.send(task.uuid, later, [])).toBe(false);
      });
      expect(sealRequests(connection)).toEqual([]);
      await acknowledgeComposerSave(connection);
      expect(sealRequests(connection)).toMatchObject([
        { text: prompt, composer: later },
      ]);
      expect(manager!.getByTid(tid)?.isProcessing).toBe(false);

      await act(() => {
        connection.onControlMessage?.({
          type: "task_catalog_updated",
          catalog_rev: 1,
          draft_images_seq: 0,
          task: taskUpdateFixture(activeSnapshot(tid)).task,
        });
      });
      expect(manager!.getByTid(tid)?.isProcessing).toBe(true);
    });

    it("seals at the peer revision after a save conflict", async () => {
      const { connection, task, save } = await queueSend();
      const peerRev = save.base_rev + 1;
      await act(() => {
        manager!.ordinaryDraftStore.edit(task.uuid, later);
        connection.onControlMessage?.(
          draftUpdatedMessage(tid, peerRev, "peer"),
        );
        connection.onControlMessage?.({
          type: "task_write_result",
          tid,
          correlation_id: requireWriteId(save.correlation_id),
          error: "draft_conflict",
        });
      });
      await flushAnimationFrames();
      expect(connection.writeComposer).toHaveBeenCalledTimes(2);
      expect(sealRequests(connection)).toMatchObject([
        { text: prompt, base_rev: peerRev, composer: later },
      ]);
    });

    it.each([
      { scope: "task", outcome: "echo" },
      { scope: "task", outcome: "conflict" },
      { scope: "subtree", outcome: "echo" },
    ] as const)(
      "restores a queued Send after Kill $scope and a save $outcome",
      async ({ scope, outcome }) => {
        const { connection, task, save } = await queueSend();
        const rootTid = scope === "subtree" ? tid - 1 : tid;
        if (scope === "subtree") {
          await act(() => {
            connection.onControlMessage?.(
              taskUpdateFixture(activeSnapshot(rootTid)),
            );
            connection.onControlMessage?.(
              taskUpdateFixture({
                ...activeSnapshot(tid),
                parent_tid: rootTid,
              }),
            );
          });
        }
        await act(() => {
          manager!.ordinaryDraftStore.edit(task.uuid, later);
          manager!.kill(manager!.getByTid(rootTid)!.uuid, scope);
        });
        expect(connection.sendKill).toHaveBeenCalledExactlyOnceWith(
          rootTid,
          scope,
        );
        if (outcome === "echo") {
          await acknowledgeComposerSave(connection);
        } else {
          await act(() => {
            connection.onControlMessage?.(
              draftUpdatedMessage(tid, save.base_rev + 1, "peer"),
            );
            connection.onControlMessage?.({
              type: "task_write_result",
              tid,
              correlation_id: requireWriteId(save.correlation_id),
              error: "draft_conflict",
            });
          });
          await flushAnimationFrames();
        }
        expect(sealRequests(connection)).toEqual([]);
        expect(manager!.getByTid(tid)?.pendingSeals).toEqual([]);
        expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(
          `${prompt}\n\n${later}`,
        );
      },
    );

    it("restores the queued text and reports a definitive save refusal", async () => {
      const { connection, task, save } = await queueSend();
      await act(() => {
        manager!.ordinaryDraftStore.edit(task.uuid, later);
        connection.onControlMessage?.({
          type: "task_write_result",
          tid,
          correlation_id: requireWriteId(save.correlation_id),
          error: "validation",
        });
      });
      await flushAnimationFrames();
      expect(testState.addToast).toHaveBeenCalledWith("error", "validation");
      expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(
        `${prompt}\n\n${later}`,
      );
      expect(manager!.getByTid(tid)?.pendingSeals).toEqual([]);
      expect(sealRequests(connection)).toEqual([]);
    });

    it("restores the queued text and images after reconnect without sealing", async () => {
      const images = [storedDraftImage];
      const { connection, task } = await queueSend(images);
      expect(manager!.getByTid(tid)?.pendingSeals).toMatchObject([{ images }]);
      await act(() => {
        manager!.ordinaryDraftStore.edit(task.uuid, later);
        connection.onStatusChange?.("disconnected");
      });
      expect(sealRequests(connection)).toEqual([]);
      await act(() => {
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(serverStatus());
        connection.onControlMessage?.(
          tasksList([
            { ...activeSnapshot(tid), draft_images: { seq: 1, images } },
          ]),
        );
      });
      await flushAnimationFrames();
      const restored = manager!.getByTid(tid)!;
      expect(manager!.ordinaryDraftStore.read(restored.uuid)).toBe(
        `${prompt}\n\n${later}`,
      );
      expect(restored.serverDraftImages.images).toEqual(images);
      expect(restored.pendingSeals).toEqual([]);
      expect(sealRequests(connection)).toEqual([]);
    });
  });

  it("accepts New Task Send after binding while its draft save is outstanding", async () => {
    const correlationId = await prepareCreatingDraft();
    const connection = testState.connection!;
    const creating = (await renderManager()).draftView as DraftViewSnapshot;
    expect(creating.submitReady).toBe(false);
    await act(() => {
      creating.onSubmit([]);
      creating.onTextChange("latest while creating");
      acknowledgeSubmission(71, correlationId);
    });
    testState.route.tid = "71";
    const bound = (await renderManager()).draftView as DraftViewSnapshot;
    expect(bound.text).toBe("latest while creating");
    expect(bound.submitReady).toBe(true);
    expect(connection.writeComposer).toHaveBeenLastCalledWith(
      expect.objectContaining({
        type: "set_draft",
        content: "latest while creating",
      }),
    );
    await act(() => {
      bound.onSubmit([]);
    });
    expect(sealRequests(connection)).toEqual([]);
    expect(manager!.getByTid(71)?.pendingSeals).toMatchObject([
      { text: "latest while creating" },
    ]);
    await acknowledgeComposerSave(connection);
    expect(sealRequests(connection)).toMatchObject([
      { text: "latest while creating", composer: "", image_ids: [] },
    ]);
    expect(manager!.getByTid(71)?.pendingSeals).toMatchObject([
      { text: "latest while creating" },
    ]);
  });

  it.each([undefined, "Title refused"])(
    "keeps controlled Send unavailable during a settings write that settles with %s",
    async (error) => {
      const draft = await prepareEditableDraft();
      const connection = testState.connection!;
      await act(() => {
        draft.onTitleChange("Waiting title");
      });
      const id = requireWriteId(connection.setTaskTitle.mock.lastCall?.[2]);
      const waiting = (await renderManager()).draftView as DraftViewSnapshot;
      expect(waiting.submitReady).toBe(false);
      await act(() => {
        waiting.onSubmit([]);
      });
      expect(sealRequests(connection)).toEqual([]);
      await act(() => {
        connection.onControlMessage?.({
          type: "task_write_result",
          tid: 71,
          correlation_id: id,
          error,
        });
      });
      const ready = (await renderManager()).draftView as DraftViewSnapshot;
      expect(ready.submitReady).toBe(true);
      await act(() => {
        ready.onSubmit([]);
      });
      expect(sealRequests(connection)).toMatchObject([
        { text: draft.text, composer: "" },
      ]);
    },
  );

  it("saves a controlled edit back to the original text after a held set", async () => {
    const draft = await prepareEditableDraft();
    const connection = testState.connection!;
    const original = draft.text;
    connection.writeComposer.mockClear();
    await act(() => {
      draft.onTextChange("intermediate");
    });
    await waitForManagerCall(() => {
      expect(connection.writeComposer).toHaveBeenCalledOnce();
    });
    await act(() => {
      draft.onTextChange(original);
    });
    await acknowledgeComposerSave(connection);
    await waitForManagerCall(() => {
      expect(connection.writeComposer).toHaveBeenLastCalledWith(
        expect.objectContaining({ type: "set_draft", content: original }),
      );
    });
  });

  it.each([
    {
      scenario: "stopped",
      reason: "The task was stopped before the message was sent",
    },
    { scenario: "returned without a reason", reason: undefined },
  ])(
    "restores a $scenario welcome draft with a notice and no toast",
    async ({ reason }) => {
      showDraftComposer = true;
      await prepareSubmittingDraft();
      await act(() => {
        acknowledgeSubmission(71);
      });
      testState.route.tid = "71";
      await renderManager();
      const connection = testState.connection!;
      await acknowledgeComposerSave(connection);
      const ready = (await renderManager()).draftView as DraftViewSnapshot;
      await act(() => {
        ready.onSubmit([]);
      });
      const seal = connection.writeComposer.mock.lastCall![0];
      if (seal.type !== "seal_draft") throw new Error("Expected a seal");
      const text = seal.text;
      const queued = {
        id: seal.item_id,
        state: "queued" as const,
        text,
        images: [],
      };
      await act(() => {
        connection.onControlMessage?.({
          type: "draft_updated",
          tid: 71,
          rev: seal.base_rev + 1,
          op: "seal",
          text: "",
          outbox: [queued],
          correlation_id: seal.correlation_id,
        });
        connection.onControlMessage?.(
          taskUpdateFixture({
            ...persistedSnapshot(71, ""),
            input_state: "starting",
            draft_rev: seal.base_rev + 1,
            outbox: [queued],
          }),
        );
      });
      expect(manager!.draftView).toBeNull();
      expect(manager!.getByTid(71)).toMatchObject({
        inputState: "starting",
        outbox: [queued],
      });
      await act(() => {
        connection.onControlMessage?.(
          taskUpdateFixture({
            ...persistedSnapshot(71, text),
            draft_rev: seal.base_rev + 2,
            outbox: [],
          }),
        );
        connection.onControlMessage?.({
          type: "draft_updated",
          tid: 71,
          rev: seal.base_rev + 2,
          op: "return",
          text,
          prefix: text,
          ...(reason === undefined ? {} : { reason }),
          outbox: [],
        });
      });
      expect(manager!.draftView).toMatchObject({ text, submitReady: true });
      expect(root.querySelector("textarea")).toMatchObject({
        value: text,
        disabled: false,
      });
      const alerts = root.querySelectorAll('[role="alert"]');
      expect(alerts).toHaveLength(1);
      expect(alerts[0]?.textContent).toBe(
        ["Message returned to the composer", reason].filter(Boolean).join(" "),
      );
      expect(testState.addToast).not.toHaveBeenCalled();
      expect(sealRequests(connection)).toHaveLength(1);
    },
  );

  it("does not route a submission acknowledgement after attachment changes", async () => {
    await prepareSubmittingDraft();
    testState.route.workspace = "other";
    testState.route.project = "other-project";
    await renderManager();
    testState.navigate.mockClear();

    await act(() => {
      acknowledgeSubmission(62);
    });

    expect(testState.navigate).not.toHaveBeenCalled();
    expect(testState.connection!.writeComposer).toHaveBeenCalledOnce();
  });

  it("does not route a held submission acknowledgement across a pre-effect route switch", async () => {
    await prepareSubmittingDraft();
    testState.route.workspace = "other";
    testState.route.project = "other-project";
    await commitRouteBeforePassiveEffects((committed) => {
      expect(committed.activeWorkspace).toBe("other");
      testState.navigate.mockClear();

      // The route render has committed, but its route attachment effect is
      // deliberately still pending when the held acknowledgement arrives.
      acknowledgeSubmission(63);

      expect(testState.navigate).not.toHaveBeenCalled();
    });
    expect(testState.navigate).not.toHaveBeenCalled();
  });

  it("does not route a held editing create acknowledgement across a pre-effect route switch", async () => {
    await prepareCreatingDraft();
    testState.route.workspace = "other";
    testState.route.project = "other-project";
    await commitRouteBeforePassiveEffects((committed) => {
      expect(committed.activeWorkspace).toBe("other");
      testState.navigate.mockClear();

      // This acknowledgement promotes the editor synchronously, before the route
      // attachment effect for the other project has had a chance to run.
      testState.connection!.onControlMessage?.(
        taskCreatedMessage({
          agent_name: "agent",
          tid: 64,
          workspace: "source",
          project_path: "/source-project",
          correlation_id: "submission-uuid",
        }) satisfies ControlMessage,
      );

      expect(testState.navigate).not.toHaveBeenCalled();
    });
    expect(testState.navigate).not.toHaveBeenCalled();
  });

  it("keeps an owned draft view through numeric acknowledgement before its route attachment effect", async () => {
    await prepareCreatingDraft();
    const rootDraft = (await renderManager()).draftView;
    if (!rootDraft || rootDraft.kind !== "resolved") {
      throw new Error("Project root draft view did not resolve");
    }
    const composerResetToken = rootDraft.composerResetToken;

    await act(() => {
      testState.connection!.onControlMessage?.(
        taskCreatedMessage({
          agent_name: "agent",
          tid: 65,
          workspace: "source",
          project_path: "/source-project",
          correlation_id: "submission-uuid",
        }) satisfies ControlMessage,
      );
    });
    expect(testState.navigate).toHaveBeenCalledWith(
      "/source/project/task/65",
      true,
    );

    await act(() => {
      testState.route.tid = "65";
      render(h(ManagerProbe, {}), root);
      const promoted = manager!.draftView;
      if (!promoted || promoted.kind !== "resolved") {
        throw new Error(
          "Owned numeric draft view did not resolve synchronously",
        );
      }
      expect(promoted).toMatchObject({
        viewKey: "composition:submission-uuid",
        remoteTid: 65,
        lifecycle: "present",
        composerResetToken,
      });

      // Leave the numeric route before an act boundary can flush its effects.
      testState.route.tid = null;
      render(h(ManagerProbe, {}), root);
    });
    const successor = manager!.draftView;
    expect(successor).toMatchObject({
      text: "",
      remoteTid: null,
      disabled: false,
    });
    expect(successor?.viewKey).not.toBe("composition:submission-uuid");
  });

  it("returns an attached deleted draft to its project root", async () => {
    const draftView = await prepareEditableDraft();
    testState.navigate.mockClear();

    await act(() => {
      draftView.onTextChange("");
    });
    expect(testState.connection!.deleteTask).toHaveBeenCalledTimes(1);
    expect(testState.connection!.deleteTask).toHaveBeenCalledWith(71);
    expect(testState.navigate).toHaveBeenCalledTimes(1);
    expect(testState.navigate).toHaveBeenCalledWith("/source/project", true);
    const afterLocalClear = await renderManager();
    expect(
      [...publishedTasks(afterLocalClear.store).values()].filter(
        (task) => task.tid === 71,
      ),
    ).toHaveLength(0);
    expect(afterLocalClear.getByTid(71)).toBeUndefined();
    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 71,
      } satisfies ControlMessage);
    });

    expect(testState.navigate).toHaveBeenCalledTimes(1);
    expect(testState.navigate).toHaveBeenCalledWith("/source/project", true);
  });

  it("selects a blank successor immediately when a promoted draft is cleared", async () => {
    const attached = await prepareEditableDraft();
    await act(() => {
      attached.onTextChange("");
    });
    testState.route.tid = null;
    const successor = (await renderManager()).draftView;
    if (successor?.kind !== "resolved") throw new Error("Missing successor");
    expect(successor.viewKey).not.toBe(attached.viewKey);
    expect(successor).toMatchObject({
      remoteTid: null,
      text: "",
      disabled: false,
    });
    await act(() => {
      successor.onTextChange("replacement B");
    });
    await waitForManagerCall(() => {
      expect(testState.connection!.createTask).toHaveBeenCalledTimes(2);
    });
    expect(testState.connection!.deleteTask.mock.calls).toEqual([[71]]);
    await act(() =>
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 71,
      }),
    );
    expect((await renderManager()).draftView).toMatchObject({
      viewKey: successor.viewKey,
      remoteTid: null,
      text: "replacement B",
    });
  });

  it("does not route a deleted draft after attachment changes", async () => {
    const draftView = await prepareEditableDraft();
    testState.route.workspace = "other";
    testState.route.project = "other-project";
    testState.route.tid = null;
    await renderManager();
    testState.navigate.mockClear();

    await act(() => {
      draftView.onTextChange("");
    });
    expect(testState.connection!.deleteTask).toHaveBeenCalledWith(71);
    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 71,
      } satisfies ControlMessage);
    });

    expect(testState.navigate).not.toHaveBeenCalled();
  });

  it("does not return for a held deletion acknowledgement across a pre-effect route switch", async () => {
    const draftView = await prepareEditableDraft();
    await act(() => {
      draftView.onTextChange("");
    });
    expect(testState.connection!.deleteTask).toHaveBeenCalledWith(71);

    testState.route.workspace = "other";
    testState.route.project = "other-project";
    testState.route.tid = null;
    await commitRouteBeforePassiveEffects((committed) => {
      expect(committed.activeWorkspace).toBe("other");
      testState.navigate.mockClear();

      // As above, the route render is committed but the old attachment has not
      // yet been replaced by the passive route effect.
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 71,
      } satisfies ControlMessage);

      expect(testState.navigate).not.toHaveBeenCalled();
    });
    expect(testState.navigate).not.toHaveBeenCalled();
  });

  it("updates draft indicators from the initial snapshot and remote saves", async () => {
    const { connection } = await seedOrdinaryTask(42, "x");
    expect(manager!.store.projectTid(42, sidebarRow)?.hasOrdinaryDraft).toBe(
      true,
    );
    const readInputDraft = manager!.readInputDraft;
    expect(readInputDraft(42)).toBe("x");
    const { store } = manager!;

    await act(() => {
      connection.onControlMessage?.({
        type: "draft_updated",
        tid: 42,
        rev: 1,
        op: "set",
        text: "",
      } satisfies ControlMessage);
    });
    expect(manager!.store.projectTid(42, sidebarRow)?.hasOrdinaryDraft).toBe(
      false,
    );
    expect(readInputDraft(42)).toBe("");
    expect(store.getByTid(42)).toMatchObject({
      serverDraft: undefined,
      ordinaryDraftPresent: false,
    });

    await act(() => {
      connection.onControlMessage?.({
        type: "draft_updated",
        tid: 42,
        rev: 2,
        op: "set",
        text: "y",
      } satisfies ControlMessage);
    });
    expect(manager!.store.projectTid(42, sidebarRow)?.hasOrdinaryDraft).toBe(
      true,
    );
    expect(manager!.readInputDraft).toBe(readInputDraft);
    expect(readInputDraft(42)).toBe("y");
    expect(store.getByTid(42)).toMatchObject({
      serverDraft: "y",
      ordinaryDraftPresent: true,
    });
  });

  it("updates draft indicators on local blankness changes before saving", async () => {
    const { task } = await seedOrdinaryTask(42, "");
    const { ordinaryDraftStore, readInputDraft } = manager!;

    await act(() => {
      ordinaryDraftStore.edit(task.uuid, "a");
    });
    const inputDraftRow = manager!.store.projectTid(42, sidebarRow);
    expect(inputDraftRow?.hasOrdinaryDraft).toBe(true);
    expect(readInputDraft(42)).toBe("a");

    const afterFirstWrite = manager;
    await act(() => {
      ordinaryDraftStore.edit(task.uuid, "ab");
    });
    expect(manager).toBe(afterFirstWrite);
    expect(manager!.store.projectTid(42, sidebarRow)).toBe(inputDraftRow);
    expect(readInputDraft(42)).toBe("ab");

    await act(() => {
      ordinaryDraftStore.edit(task.uuid, "  ");
    });
    expect(manager!.store.projectTid(42, sidebarRow)?.hasOrdinaryDraft).toBe(
      true,
    );
    expect(manager!.store.getByTid(42)?.ordinaryDraftPresent).toBe(true);

    await act(() => {
      ordinaryDraftStore.edit(task.uuid, "");
    });
    expect(manager!.store.projectTid(42, sidebarRow)?.hasOrdinaryDraft).toBe(
      false,
    );
    expect(testState.connection!.writeComposer).not.toHaveBeenCalled();
  });

  it("does not project a nonempty ordinary save as a server draft", async () => {
    await renderManager();
    await act(() => {
      testState.connection!.onControlMessage?.(
        taskCreatedMessage({
          tid: 73,
          workspace: "source",
          project_path: "/source-project",
        }) satisfies ControlMessage,
      );
    });
    const created = manager!.getByTid(73)!;
    await act(() => {
      manager!.ordinaryDraftStore.edit(created.uuid, "ordinary local draft");
      manager!.saveDraft(73, "edit");
    });

    expect(testState.connection!.writeComposer).not.toHaveBeenCalled();
    await act(() => {
      testState.connection!.onControlMessage?.(
        taskUpdateFixture({ ...activeSnapshot(73), draft: "", draft_rev: 5 }),
      );
    });
    const task = (await renderManager()).getByTid(73);
    expect(testState.connection!.writeComposer).toHaveBeenCalledWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 73,
        base_rev: 5,
        content: "ordinary local draft",
        trigger: "edit",
        correlation_id: expect.any(String) as unknown,
      }),
    );
    expect(task?.serverDraft).toBeUndefined();
  });

  it("consumes a tombstoned expected focus hint before later generic routing", async () => {
    await bootstrapProject();
    await act(() => {
      deliverTaskList(testState.connection!.onControlMessage, [], false);
    });
    const initial = (await renderManager()).draftView;
    if (!initial || initial.kind !== "resolved") {
      throw new Error("Project root draft view did not resolve");
    }
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });

    await act(() => {
      initial.onTextChange("draft A before acknowledgement");
      vi.advanceTimersByTime(16);
    });
    expect(testState.connection!.createTask).toHaveBeenCalledWith(
      "source",
      "/source-project",
      "entry",
      "",
      undefined,
      "submission-uuid",
    );

    const creating = (await renderManager()).draftView;
    if (!creating || creating.kind !== "resolved") {
      throw new Error("Creating A draft view did not resolve");
    }
    testState.uuid = "replacement-uuid";
    await act(() => {
      creating.onTextChange("");
    });
    const replacement = (await renderManager()).draftView;
    if (!replacement || replacement.kind !== "resolved") {
      throw new Error("Replacement B draft view did not resolve");
    }
    await act(() => {
      replacement.onTextChange("replacement draft B");
      vi.advanceTimersByTime(16);
    });
    const composerResetToken = replacement.composerResetToken;
    expect((await renderManager()).draftView).toMatchObject({
      lifecycle: "creating",
      text: "replacement draft B",
    });

    const tidA = 74;
    const connection = testState.connection!;
    testState.navigate.mockClear();
    await act(() => {
      connection.onControlMessage?.(
        taskCreatedMessage({
          agent_name: "agent",
          tid: tidA,
          workspace: "source",
          project_path: "/source-project",
          correlation_id: "submission-uuid",
        }) satisfies ControlMessage,
      );
    });

    expect(connection.deleteTask).toHaveBeenCalledWith(tidA);
    expect(connection.deleteTask).toHaveBeenCalledTimes(1);
    expect(manager!.getByTid(tidA)).toBeUndefined();
    expect(
      [...publishedTasks(manager!.store).values()].filter(
        (task) => task.tid === tidA,
      ),
    ).toHaveLength(0);
    expect((await renderManager()).draftView).toMatchObject({
      lifecycle: "creating",
      remoteTid: null,
      text: "replacement draft B",
      composerResetToken,
    });

    await act(() => {
      connection.onControlMessage?.({
        type: "focus_hint",
        from_tid: 0,
        to_tid: tidA,
      } satisfies ControlMessage);
    });
    expect(testState.navigate).not.toHaveBeenCalled();

    await act(() => {
      connection.onControlMessage?.(
        taskUpdateFixture(activeSnapshot(tidA)) satisfies ControlMessage,
      );
    });

    const afterHandoff = (await renderManager()).draftView;
    if (!afterHandoff || afterHandoff.kind !== "resolved") {
      throw new Error("Replacement B did not survive the active A handoff");
    }
    expect(afterHandoff).toMatchObject({
      text: "replacement draft B",
      composerResetToken,
      disabled: false,
    });
    expect(manager!.getByTid(tidA)).toMatchObject({
      tid: tidA,
      alive: true,
      isProcessing: true,
      status: "active",
    });

    testState.navigate.mockClear();
    await act(() => {
      connection.onControlMessage?.({
        type: "focus_hint",
        from_tid: 0,
        to_tid: tidA,
      } satisfies ControlMessage);
    });

    expect(testState.navigate).toHaveBeenCalledTimes(1);
    expect(testState.navigate).toHaveBeenCalledWith("/source/project/task/74");
  });

  it("recovers a missing project route when the workspace list adds the project", async () => {
    testState.route.project = "missing";
    showDraftComposer = true;
    expect((await renderManager()).routeProjectNotFound).toBeNull();
    const connection = testState.connection!;

    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
    });
    const missing = await renderManager();
    expect(missing.routeProjectNotFound).toEqual({
      workspace: "source",
      projectName: "missing",
    });
    expect(missing.draftView).toBeNull();

    await act(() => {
      connection.onControlMessage?.({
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
              {
                name: "missing",
                path: "/missing-project",
                exists: true,
                virtual: false,
              },
            ],
          },
        ],
      } satisfies ControlMessage);
    });
    const recovered = await renderManager();
    expect(recovered.routeProjectNotFound).toBeNull();
    expect(recovered.draftView).toMatchObject({ kind: "resolved" });
    expect(root.querySelector("textarea")?.disabled).toBe(false);
  });

  it("keeps an initialized editor editable while workspace metadata is temporarily absent", async () => {
    await bootstrapProject();
    const initial = (await renderManager()).draftView;
    if (!initial || initial.kind !== "resolved") {
      throw new Error("Project root draft view did not resolve");
    }
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      initial.onTextChange("retain this draft through metadata loss");
    });
    const editing = (await renderManager()).draftView;
    if (!editing || editing.kind !== "resolved") {
      throw new Error("Editing draft view did not resolve");
    }
    const composerResetToken = editing.composerResetToken;
    const connection = testState.connection!;
    connection.createTask.mockClear();

    await act(() => {
      connection.onControlMessage?.({
        type: "workspaces_list",
        workspaces: [
          {
            name: "source",
            projects: [],
            default_agent: "replacement-agent",
            default_task_type: "replacement-entry",
            discovery: "ready",
          },
        ],
      } satisfies ControlMessage);
    });

    const unavailable = (await renderManager()).draftView;
    if (!unavailable || unavailable.kind !== "resolved") {
      throw new Error("Cached project editor did not remain resolved");
    }
    expect(unavailable).toMatchObject({
      viewKey: "composition:submission-uuid",
      text: "retain this draft through metadata loss",
      entryPoint: "entry",
      agent: "agent",
      disabled: false,
      metadataReady: false,
      composerResetToken,
    });
    await act(() => {
      unavailable.onTextChange("must not create while metadata is unavailable");
      unavailable.onSubmit([
        {
          id: "unavailable-image",
          name: "image.png",
          media_type: "image/png",
        },
      ]);
    });
    expect(connection.createTask).not.toHaveBeenCalled();
    expect((await renderManager()).draftView).toMatchObject({
      text: "must not create while metadata is unavailable",
      disabled: false,
      metadataReady: false,
    });

    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
    });

    const restored = (await renderManager()).draftView;
    if (!restored || restored.kind !== "resolved") {
      throw new Error("Cached project editor did not restore");
    }
    expect(restored).toMatchObject({
      viewKey: "composition:submission-uuid",
      text: "must not create while metadata is unavailable",
      entryPoint: "entry",
      agent: "agent",
      disabled: false,
      metadataReady: true,
      composerResetToken,
    });
  });

  it("suspends scheduled early creation until the workspace lists the project again", async () => {
    await bootstrapProject();
    const initial = (await renderManager()).draftView;
    if (initial?.kind !== "resolved") {
      throw new Error("Project root draft view did not resolve");
    }
    const connection = testState.connection!;
    const text = "retain this draft through workspace reload";
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      initial.onTextChange(text);
    });
    expect(connection.createTask).not.toHaveBeenCalled();

    await omitCurrentProject();
    await act(() => {
      vi.runOnlyPendingTimers();
    });
    expect(connection.createTask).not.toHaveBeenCalled();
    const unavailable = await renderManager();
    expect(unavailable).toMatchObject({
      activeWorkspace: "source",
      activeProject: "project",
      routeProjectNotFound: null,
      projectBrowseOnly: false,
      draftView: {
        kind: "resolved",
        text,
        disabled: false,
        metadataReady: false,
      },
    });

    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
    });
    expect((await renderManager()).draftView).toMatchObject({
      viewKey: initial.viewKey,
      text,
      entryPoint: "entry",
      agent: "agent",
      disabled: false,
      metadataReady: true,
      composerResetToken: initial.composerResetToken,
    });
    await act(() => {
      vi.runOnlyPendingTimers();
    });
    expect(connection.createTask).toHaveBeenCalledExactlyOnceWith(
      "source",
      "/source-project",
      "entry",
      "",
      undefined,
      "submission-uuid",
    );
  });

  it("does not retry a refused early create while the project is no longer listed", async () => {
    const correlationId = await prepareCreatingDraft();
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    const before = (await renderManager()).draftView;
    const connection = testState.connection!;
    expect(before).toMatchObject({ kind: "resolved", lifecycle: "creating" });
    expect(connection.createTask).toHaveBeenCalledTimes(1);

    await omitCurrentProject();
    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid: -1,
        correlation_id: correlationId,
        error:
          "Tasks cannot be started for projects outside their configured workspace.",
      });
      vi.runOnlyPendingTimers();
    });
    expect((await renderManager()).draftView).toMatchObject({
      kind: "resolved",
      disabled: false,
      metadataReady: false,
    });
    expect(connection.createTask).toHaveBeenCalledTimes(1);
  });

  it("applies the first catalog to a pending editor whose workspace temporarily omits its project", async () => {
    const view = await seedPreCatalogPersistedDraft(
      persistedSnapshot(95, "snapshot"),
    );
    const connection = testState.connection!;
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("pending local text");
      connection.onControlMessage?.({
        type: "workspaces_list",
        workspaces: [
          {
            name: "source",
            projects: [],
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
          },
        ],
      });
    });
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:95",
      text: "pending local text",
      metadataReady: false,
    });
    await act(() => {
      connection.onControlMessage?.(catalogWithoutEntry);
    });
    const controlled = await renderManager();
    expect(controlled.draftView).toMatchObject({
      editorId: "task:95",
      text: "pending local text",
      metadataReady: false,
      submitReady: false,
    });
    expect(connection.writeComposer).not.toHaveBeenCalled();
    const next = controlled.draftView as DraftViewSnapshot;
    await act(() => {
      next.onTextChange("next local edit");
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 95,
        content: "next local edit",
        trigger: "controlled_edit",
        correlation_id: expect.any(String) as unknown,
      }),
    );
  });

  async function omitCurrentProject() {
    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "workspaces_list",
        workspaces: [
          {
            name: "source",
            projects: [],
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
          },
        ],
      });
    });
    return (await renderManager()).draftView;
  }

  function publishRouteProjects(projects: { name: string; path: string }[]) {
    testState.connection!.onControlMessage?.({
      type: "workspaces_list",
      workspaces: [
        {
          name: "source",
          projects: projects.map((project) => ({
            ...project,
            virtual: false,
            exists: true,
          })),
          default_agent: "",
          default_task_type: "",
          discovery: "ready",
        },
      ],
    });
  }

  function acknowledgeRouteProbe(correlation: string) {
    acknowledgeSubmission(95, correlation);
    testState.connection!.onControlMessage?.({
      type: "focus_hint",
      from_tid: 0,
      to_tid: 95,
    });
  }

  it.each([
    ["omission first", true],
    ["ack first", true],
    ["omission first", false],
    ["ack first", false],
  ] as const)(
    "navigates across %s (same drain: %s)",
    async (order, sameDrain) => {
      const correlation = await prepareCreatingDraft();
      testState.hidden = false;
      const omit = () => {
        publishRouteProjects([]);
      };
      const ack = () => {
        acknowledgeRouteProbe(correlation);
      };
      const [first, second] =
        order === "omission first" ? [omit, ack] : [ack, omit];
      first();
      if (!sameDrain) await flushAnimationFrames();
      second();
      await flushAnimationFrames();

      expect(testState.navigate).toHaveBeenCalledExactlyOnceWith(
        "/source/project/task/95",
        true,
      );
      testState.route.tid = "95";
      expect((await renderManager()).draftView).toMatchObject({
        editorId: `composition:${correlation}`,
        remoteTid: 95,
        text: "editing create before acknowledgement",
      });
    },
  );

  it("keeps the in-flight composition across omission and a new name for the canonical path", async () => {
    const correlation = await prepareCreatingDraft();
    await omitCurrentProject();
    await act(() => {
      publishRouteProjects([{ name: "renamed", path: "/source-project" }]);
    });
    testState.route.project = "renamed";
    expect((await renderManager()).draftView).toMatchObject({
      editorId: `composition:${correlation}`,
    });
    await act(() => {
      acknowledgeRouteProbe(correlation);
    });
    expect(testState.navigate).toHaveBeenCalledExactlyOnceWith(
      "/source/renamed/task/95",
      true,
    );
  });

  it("does not focus an omitted project's ack after moving to another route", async () => {
    const correlation = await prepareCreatingDraft();
    await omitCurrentProject();
    testState.route.project = "other-project";
    await renderManager();
    await act(() => {
      acknowledgeRouteProbe(correlation);
    });
    expect(testState.navigate).not.toHaveBeenCalled();
    expect((await renderManager()).getByTid(95)?.projectPath).toBe(
      "/source-project",
    );
  });

  it("does not infer a canonical path on a cold route whose first workspace list omits it", async () => {
    testState.route.tid = "95";
    await renderManager();
    await act(() => {
      publishRouteProjects([]);
      deliverTaskList(testState.connection!.onControlMessage, [
        persistedSnapshot(95, "snapshot"),
      ]);
    });
    expect((await renderManager()).draftView).toBeNull();
    expect(testState.navigate).not.toHaveBeenCalled();
    await act(() => {
      publishRouteProjects([{ name: "project", path: "/source-project" }]);
    });
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:95",
      text: "snapshot",
    });
  });

  it.each([true, false])(
    "does not navigate an old-path ack after the slug is reassigned (same drain: %s)",
    async (sameDrain) => {
      const correlation = await prepareCreatingDraft();
      await omitCurrentProject();
      testState.hidden = false;
      publishRouteProjects([
        { name: "renamed", path: "/source-project" },
        { name: "project", path: "/different-project" },
      ]);
      if (!sameDrain) await flushAnimationFrames();
      acknowledgeRouteProbe(correlation);
      await flushAnimationFrames();
      expect((await renderManager()).getByTid(95)?.projectPath).toBe(
        "/source-project",
      );
      expect(testState.navigate).not.toHaveBeenCalled();
    },
  );

  it.each([true, false])(
    "routes peer deletion to the original project after slug reassignment (same drain: %s)",
    async (sameDrain) => {
      await seedPreCatalogPersistedDraft(persistedSnapshot(95, "snapshot"));
      await omitCurrentProject();
      testState.hidden = false;
      publishRouteProjects([
        { name: "renamed", path: "/source-project" },
        { name: "project", path: "/different-project" },
      ]);
      if (!sameDrain) {
        await flushAnimationFrames();
        // Separate ordinary numeric URL correction from routing by task_deleted.
        expect(testState.navigate).toHaveBeenCalledExactlyOnceWith(
          "/source/renamed/task/95",
          true,
        );
        testState.navigate.mockClear();
      }
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 95,
      });
      await flushAnimationFrames();
      expect((await renderManager()).getByTid(95)).toBeUndefined();
      expect(testState.navigate).toHaveBeenCalledExactlyOnceWith(
        "/source/renamed",
        true,
      );
      expect(testState.navigate).not.toHaveBeenCalledWith(
        "/source/project",
        true,
      );
    },
  );

  it("retains the reassigned slug when the next workspace frame omits it", async () => {
    const correlation = await prepareCreatingDraft();
    testState.hidden = false;
    publishRouteProjects([{ name: "project", path: "/different-project" }]);
    publishRouteProjects([]);
    acknowledgeRouteProbe(correlation);
    await flushAnimationFrames();

    const current = await renderManager();
    expect(current.getByTid(95)?.projectPath).toBe("/source-project");
    expect(current.draftView).toMatchObject({
      kind: "resolved",
      projectPath: "/different-project",
      remoteTid: null,
      metadataReady: false,
    });
    expect(current.routeProjectNotFound).toBeNull();
    expect(testState.navigate).not.toHaveBeenCalled();
  });

  it("keeps the navigated route when the previous route renders again before the router commits", async () => {
    const correlation = await prepareCreatingDraft();
    await act(() => {
      acknowledgeRouteProbe(correlation);
      expect(testState.navigate).toHaveBeenCalledExactlyOnceWith(
        "/source/project/task/95",
        true,
      );

      // Model a previous-route render while the router's update is pending.
      render(h(ManagerProbe, {}), root);
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 95,
      });
      expect(testState.navigate.mock.calls).toEqual([
        ["/source/project/task/95", true],
        ["/source/project", true],
      ]);
    });
  });

  it.each([false, true])(
    "returns to New Task when promotion and deletion share a drain (omission: %s)",
    async (omitted) => {
      const correlation = await prepareCreatingDraft();
      if (omitted) await omitCurrentProject();
      testState.hidden = false;
      acknowledgeRouteProbe(correlation);
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 95,
      });
      await flushAnimationFrames();
      expect(testState.navigate.mock.calls).toEqual([
        ["/source/project/task/95", true],
        ["/source/project", true],
      ]);
      const current = await renderManager();
      expect(current.getByTid(95)).toBeUndefined();
      expect(current.draftView).toMatchObject({
        text: "",
        remoteTid: null,
        metadataReady: !omitted,
      });
      expect(current.draftView?.viewKey).not.toBe(`composition:${correlation}`);
    },
  );

  it.each([false, true])(
    "verifier: returns to the canonical project after promotion, slug reassignment, and deletion (same drain: %s)",
    async (sameDrain) => {
      const correlation = await prepareCreatingDraft();
      testState.hidden = false;
      acknowledgeRouteProbe(correlation);
      publishRouteProjects([
        { name: "renamed", path: "/source-project" },
        { name: "project", path: "/different-project" },
      ]);
      if (!sameDrain) {
        await flushAnimationFrames();
        // Reflect the canonical route committed by the real router.
        testState.route.project = "renamed";
        testState.route.tid = "95";
        await renderManager();
      }
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 95,
      });
      await flushAnimationFrames();
      expect((await renderManager()).getByTid(95)).toBeUndefined();
      expect(testState.navigate.mock.calls.at(-1)).toEqual([
        "/source/renamed",
        true,
      ]);
    },
  );

  it.each(["root", "sidebar"] as const)(
    "verifier: uses the last UI navigation before draining promotion and focus controls (%s)",
    async (destination) => {
      const correlation = await prepareCreatingDraft();
      testState.connection!.onControlMessage?.(
        taskUpdateFixture(activeSnapshot(71)),
      );
      testState.hidden = false;
      acknowledgeRouteProbe(correlation);
      publishRouteProjects([{ name: "project", path: "/source-project" }]);
      const select = () => {
        manager!.setActiveTaskId("71");
      };
      const newTask = () => {
        manager!.navigateToProject("source", "project");
      };
      await act(async () => {
        if (destination === "root") {
          select();
          newTask();
        } else {
          newTask();
          select();
        }
        testState.navigate.mockClear();
        await flushAnimationFrames();
      });
      if (destination === "root") {
        expect(testState.navigate).toHaveBeenCalledExactlyOnceWith(
          "/source/project/task/95",
          true,
        );
      } else {
        expect(testState.navigate).not.toHaveBeenCalled();
      }
    },
  );

  it.each(["back", "forward"] as const)(
    "verifier: handles browser %s before queued acknowledgements and deletes",
    async (direction) => {
      const correlation = await prepareCreatingDraft();
      const connection = testState.connection!;
      await act(() => {
        connection.onControlMessage?.(taskUpdateFixture(activeSnapshot(71)));
      });
      testState.route.tid = direction === "back" ? "71" : null;
      await renderManager();
      testState.hidden = false;
      acknowledgeRouteProbe(correlation);
      publishRouteProjects([]);
      connection.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 95,
      });
      testState.navigateBrowser(
        direction === "back" ? "/source/project" : "/source/project/task/71",
      );
      await flushAnimationFrames();
      expect(testState.navigate.mock.calls).toEqual(
        direction === "back"
          ? [
              ["/source/project/task/95", true],
              ["/source/project", true],
            ]
          : [],
      );
      expect(manager!.getByTid(95)).toBeUndefined();
    },
  );

  it("verifier: chained focus hints target the same-drain reload", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() => {
      for (const tid of [71, 72]) {
        connection.onControlMessage?.(taskUpdateFixture(activeSnapshot(tid)));
      }
    });
    testState.hidden = false;
    connection.onControlMessage?.({
      type: "focus_hint",
      from_tid: 0,
      to_tid: 71,
    });
    connection.onControlMessage?.({
      type: "focus_hint",
      from_tid: 71,
      to_tid: 72,
    });
    connection.onControlMessage?.({
      type: "task_reload",
      tid: 72,
      reason: "edit",
    });
    await flushAnimationFrames();
    expect(testState.navigate.mock.calls).toEqual([
      ["/source/project/task/71"],
      ["/source/project/task/72"],
    ]);
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      72,
      "",
      500,
      0,
    );
  });

  it("marks only the render that applies a focus_hint selection as automatic", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() => {
      for (const tid of [71, 72]) {
        connection.onControlMessage?.(taskUpdateFixture(activeSnapshot(tid)));
      }
    });
    testState.route.tid = "71";
    expect((await renderManager()).automaticSelection).toBe(false);

    testState.hidden = false;
    connection.onControlMessage?.({
      type: "focus_hint",
      from_tid: 71,
      to_tid: 72,
    });
    await flushAnimationFrames();
    expect(testState.navigate).toHaveBeenCalledExactlyOnceWith(
      "/source/project/task/72",
    );
    testState.route.tid = "72";
    await commitRouteBeforePassiveEffects((committed) => {
      expect(committed.automaticSelection).toBe(true);
    });
    expect((await renderManager()).automaticSelection).toBe(false);

    for (const [from_tid, to_tid] of [
      [72, 71],
      [71, 72],
    ] as const) {
      connection.onControlMessage?.({ type: "focus_hint", from_tid, to_tid });
    }
    await flushAnimationFrames();
    // A coalesced round trip applies the hint without changing the route ID.
    await commitRouteBeforePassiveEffects((committed) => {
      expect(committed.activeTaskId).toBe("72");
      expect(committed.automaticSelection).toBe(true);
    });
    expect((await renderManager()).automaticSelection).toBe(false);

    testState.route.tid = "71";
    expect((await renderManager()).automaticSelection).toBe(false);
    testState.route.tid = "72";
    expect((await renderManager()).automaticSelection).toBe(false);

    testState.navigate.mockClear();
    connection.onControlMessage?.({
      type: "focus_hint",
      from_tid: 99,
      to_tid: 71,
    });
    await flushAnimationFrames();
    expect(testState.navigate).not.toHaveBeenCalled();
    testState.route.tid = "71";
    expect((await renderManager()).automaticSelection).toBe(false);
  });

  it("drops focus hints while scrolled up and accepts fresh hints at the bottom", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() => {
      for (const tid of [71, 72]) {
        connection.onControlMessage?.(taskUpdateFixture(activeSnapshot(tid)));
      }
    });
    testState.route.tid = "71";
    await renderManager();

    const sourceUuid = manager!.getByTid(71)!.uuid;
    const hint = { type: "focus_hint", from_tid: 71, to_tid: 72 } as const;
    manager!.paneRetention.setScrolledUp(sourceUuid, true);
    testState.hidden = false;
    connection.onControlMessage?.(hint);
    await flushAnimationFrames();
    expect(testState.navigate).not.toHaveBeenCalled();

    manager!.paneRetention.setScrolledUp(sourceUuid, false);
    await renderManager();
    await flushAnimationFrames();
    expect(testState.navigate).not.toHaveBeenCalled();

    connection.onControlMessage?.(hint);
    await flushAnimationFrames();
    expect(testState.navigate).toHaveBeenCalledExactlyOnceWith(
      "/source/project/task/72",
    );
  });

  it("follows a focus hint for a fork initiated while scrolled up", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(taskUpdateFixture(activeSnapshot(71)));
    });
    testState.route.tid = "71";
    await renderManager();

    manager!.paneRetention.setScrolledUp(manager!.getByTid(71)!.uuid, true);
    manager!.fork(71, "anchor");
    expect(connection.forkTask).toHaveBeenCalledExactlyOnceWith(71, "anchor");

    testState.hidden = false;
    connection.onControlMessage?.(
      taskCreatedMessage({
        tid: 72,
        workspace: "source",
        project_path: "/source-project",
        parent_tid: 71,
        relation_type: "fork",
      }),
    );
    connection.onControlMessage?.(taskUpdateFixture(activeSnapshot(72)));
    await flushAnimationFrames();
    expect(testState.navigate).not.toHaveBeenCalled();

    connection.onControlMessage?.({
      type: "focus_hint",
      from_tid: 71,
      to_tid: 72,
    });
    await flushAnimationFrames();
    expect(testState.navigate).toHaveBeenCalledExactlyOnceWith(
      "/source/project/task/72",
    );
  });

  it("routes an attached promotion while the workspace omits its project", async () => {
    await prepareCreatingDraft();
    const attached = (await renderManager()).draftView;
    expect(attached).toMatchObject({ viewKey: "composition:submission-uuid" });
    expect(await omitCurrentProject()).toMatchObject({
      viewKey: attached?.viewKey,
      metadataReady: false,
    });

    await act(() => {
      const connection = testState.connection!;
      connection.onControlMessage?.(
        taskCreatedMessage({
          agent_name: "agent",
          tid: 95,
          workspace: "source",
          project_path: "/source-project",
          correlation_id: "submission-uuid",
        }),
      );
      connection.onControlMessage?.({
        type: "focus_hint",
        from_tid: 0,
        to_tid: 95,
      });
    });
    expect(testState.navigate).toHaveBeenCalledExactlyOnceWith(
      "/source/project/task/95",
      true,
    );

    testState.route.tid = "95";
    expect((await renderManager()).draftView).toMatchObject({
      viewKey: attached?.viewKey,
      text: attached?.text,
      remoteTid: 95,
    });
  });

  it("keeps an Ask to an existing fork from stealing a new fork's focus", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    const receive = connection.onControlMessage!;
    const oldFork = {
      ...activeSnapshot(72),
      parent_tid: 71,
      relation_type: "fork",
    };
    await act(() => {
      receive(tasksList([activeSnapshot(71), oldFork]));
    });
    testState.route.tid = "71";
    await renderManager();
    const source = manager!.getByTid(71)!;
    expect(manager!.getByTid(72)).toMatchObject({
      parentTid: 71,
      relationType: "fork",
    });
    manager!.paneRetention.setScrolledUp(source.uuid, true);

    testState.hidden = false;
    receive({ type: "focus_hint", from_tid: 71, to_tid: 72 });
    manager!.fork(71, "anchor");
    expect(connection.forkTask).toHaveBeenCalledExactlyOnceWith(71, "anchor");

    receive(
      taskCreatedMessage({
        tid: 73,
        workspace: "source",
        project_path: "/source-project",
        parent_tid: 71,
        relation_type: "fork",
      }),
    );
    receive(
      taskUpdateFixture({
        ...oldFork,
        tid: 73,
        status: "completed",
        alive: false,
        isProcessing: false,
      }),
    );
    receive({ type: "focus_hint", from_tid: 71, to_tid: 73 });
    await flushAnimationFrames();

    expect(testState.navigate.mock.calls).toEqual([
      ["/source/project/task/73"],
    ]);
  });

  it("keeps an Ask to an existing fork suppressed after a refused fork", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    const receive = connection.onControlMessage!;
    await act(() => {
      receive(
        tasksList([
          activeSnapshot(71),
          { ...activeSnapshot(72), parent_tid: 71, relation_type: "fork" },
        ]),
      );
    });
    testState.route.tid = "71";
    await renderManager();
    manager!.paneRetention.setScrolledUp(manager!.getByTid(71)!.uuid, true);
    manager!.fork(71, "anchor");

    await act(() => {
      receive({
        type: "error",
        tid: 71,
        message: "Fork failed: message UUID not found in task history",
      });
    });
    expect((await renderManager()).serverError).toEqual({
      tid: 71,
      message: "Fork failed: message UUID not found in task history",
    });
    await act(() => {
      manager!.dismissServerError();
    });
    expect(testState.navigate).not.toHaveBeenCalled();

    testState.hidden = false;
    receive({ type: "focus_hint", from_tid: 71, to_tid: 72 });
    await flushAnimationFrames();
    expect(testState.navigate).not.toHaveBeenCalled();
  });

  it("a queued tool hint cannot steal a successful fork's focus", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    const receive = connection.onControlMessage!;
    await act(() => {
      for (const tid of [71, 72]) {
        receive(taskUpdateFixture(activeSnapshot(tid)));
      }
    });
    testState.route.tid = "71";
    await renderManager();
    manager!.paneRetention.setScrolledUp(manager!.getByTid(71)!.uuid, true);

    testState.hidden = false;
    receive({ type: "focus_hint", from_tid: 71, to_tid: 72 });
    expect(testState.navigate).not.toHaveBeenCalled();
    manager!.fork(71, "anchor");
    expect(connection.forkTask).toHaveBeenCalledExactlyOnceWith(71, "anchor");
    await flushAnimationFrames();

    receive(
      taskCreatedMessage({
        tid: 73,
        workspace: "source",
        project_path: "/source-project",
        parent_tid: 71,
        relation_type: "fork",
      }),
    );
    receive(taskUpdateFixture(activeSnapshot(73)));
    receive({ type: "focus_hint", from_tid: 71, to_tid: 73 });
    await flushAnimationFrames();
    expect(testState.navigate.mock.calls).toEqual([
      ["/source/project/task/73"],
    ]);
  });

  it.each(["clear", "peer deletion"])(
    "returns to blank New Task on %s while the workspace omits its project",
    async (action) => {
      await seedPreCatalogPersistedDraft(persistedSnapshot(95, "snapshot"));
      const connection = testState.connection!;
      await act(() => {
        connection.onControlMessage?.(projectTaskTypes("entry", "global-type"));
      });
      const attached = await omitCurrentProject();
      expect(attached).toMatchObject({ editorId: "task:95", text: "snapshot" });
      await act(() => {
        if (action === "clear") {
          (attached as DraftViewSnapshot).onTextChange("");
        } else {
          connection.onControlMessage?.({
            type: "task_deleted",
            catalog_rev: 1,
            tid: 95,
          });
        }
      });
      if (action === "clear") {
        expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(95);
      } else {
        expect(connection.deleteTask).not.toHaveBeenCalled();
      }
      expect(testState.navigate).toHaveBeenCalledExactlyOnceWith(
        "/source/project",
        true,
      );
      testState.route.tid = null;
      showDraftComposer = true;
      const { draftView } = await renderManager();
      expect(draftView).toMatchObject({
        kind: "resolved",
        text: "",
        remoteTid: null,
        disabled: false,
        metadataReady: false,
        submitReady: false,
      });
      const textarea = root.querySelector("textarea")!;
      expect(textarea.value).toBe("");
      expect(textarea.disabled).toBe(false);
      expect(textarea.readOnly).toBe(false);

      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      const text = "type while the project is omitted";
      await act(() => {
        textarea.value = text;
        textarea.dispatchEvent(new Event("input", { bubbles: true }));
      });
      const editing = (await renderManager()).draftView;
      expect(editing).toMatchObject({
        text,
        remoteTid: null,
        submitReady: false,
      });
      if (editing?.kind !== "resolved") {
        throw new Error("Editing New Task draft view did not resolve");
      }
      await act(() => {
        editing.onSubmit([]);
        vi.runOnlyPendingTimers();
      });
      expect(connection.createTask).not.toHaveBeenCalled();
      expect(sealRequests(connection)).toEqual([]);

      await act(() => {
        connection.onControlMessage?.(workspaceCatalog());
      });
      expect((await renderManager()).draftView).toMatchObject({
        text,
        remoteTid: null,
        metadataReady: true,
        submitReady: false,
      });
      expect(root.querySelector("textarea")?.value).toBe(text);
    },
  );

  it("keeps a cached composition separate from numeric routes during metadata loss", async () => {
    await bootstrapProject();
    const initial = (await renderManager()).draftView;
    if (!initial || initial.kind !== "resolved") {
      throw new Error("Project root draft view did not resolve");
    }
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      initial.onTextChange("retain A while visiting unrelated routes");
    });
    const editing = (await renderManager()).draftView;
    if (!editing || editing.kind !== "resolved") {
      throw new Error("Editing project root draft view did not resolve");
    }
    const composerResetToken = editing.composerResetToken;
    const connection = testState.connection!;

    await act(() => {
      connection.onControlMessage?.(
        taskUpdateFixture(activeSnapshot(72)) satisfies ControlMessage,
      );
      connection.onControlMessage?.({
        type: "workspaces_list",
        workspaces: [
          {
            name: "source",
            projects: [],
            default_agent: "agent",
            default_task_type: "entry",
            discovery: "ready",
          },
        ],
      } satisfies ControlMessage);
    });
    connection.createTask.mockClear();
    connection.deleteTask.mockClear();
    connection.setEntryPoint.mockClear();
    connection.setAgentName.mockClear();
    connection.writeComposer.mockClear();

    testState.route.tid = "72";
    const realTaskRoute = await renderManager();
    expect(realTaskRoute.draftView).toBeNull();
    expect(realTaskRoute.getByTid(72)).toMatchObject({
      status: "active",
      alive: true,
      isProcessing: true,
    });

    await act(() => {
      connection.onControlMessage?.(
        taskUpdateFixture(
          persistedSnapshot(72, "unowned pending B"),
        ) satisfies ControlMessage,
      );
      connection.onControlMessage?.(
        draftUpdatedMessage(72, 1, "unowned pending B"),
      );
    });
    const pendingTaskRoute = await renderManager();
    expect(pendingTaskRoute.draftView?.text).toBe("unowned pending B");
    expect(pendingTaskRoute.draftView).toMatchObject({
      editorId: "task:72",
      metadataReady: false,
    });
    expect(pendingTaskRoute.getByTid(72)).toMatchObject({
      status: "pending",
      serverDraft: "unowned pending B",
    });

    testState.route.tid = null;
    expect((await renderManager()).draftView).toMatchObject({
      kind: "resolved",
      text: "retain A while visiting unrelated routes",
      metadataReady: false,
    });
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
    });
    const restored = (await renderManager()).draftView;
    if (!restored || restored.kind !== "resolved") {
      throw new Error("Cached project root draft view did not restore");
    }
    expect(restored).toMatchObject({
      viewKey: "composition:submission-uuid",
      text: "retain A while visiting unrelated routes",
      entryPoint: "entry",
      agent: "agent",
      disabled: false,
      metadataReady: true,
      composerResetToken,
    });
    expect(connection.createTask).not.toHaveBeenCalled();
    expect(connection.deleteTask).not.toHaveBeenCalled();
    expect(connection.setEntryPoint).not.toHaveBeenCalled();
    expect(connection.setAgentName).not.toHaveBeenCalled();
    expect(connection.writeComposer).not.toHaveBeenCalled();
  });

  it("routes independently between persisted editors and saves each exact tid", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() => {
      deliverTaskList(connection.onControlMessage, [
        persistedSnapshot(91, "persisted A"),
        persistedSnapshot(92, "persisted B"),
      ]);
    });
    testState.route.tid = "91";
    const a = (await renderManager()).draftView;
    if (a?.kind !== "resolved") throw new Error("A did not open");
    expect(a).toMatchObject({
      editorId: "task:91",
      viewKey: "task:91",
      text: "persisted A",
    });

    connection.writeComposer.mockClear();
    connection.setEntryPoint.mockClear();
    connection.setAgentName.mockClear();
    await act(() => {
      a.onTextChange("local A");
    });
    testState.route.tid = "92";
    const b = (await renderManager()).draftView;
    if (b?.kind !== "resolved") throw new Error("B did not open");
    expect(b).toMatchObject({
      editorId: "task:92",
      viewKey: "task:92",
      text: "persisted B",
    });
    expect(connection.writeComposer).not.toHaveBeenCalled();

    await act(() => {
      b.onTextChange("local B");
    });
    testState.route.tid = "91";
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:91",
      text: "local A",
    });
    await waitForManagerCall(() => {
      expect(connection.writeComposer.mock.calls).toEqual([
        [
          expect.objectContaining({
            type: "set_draft",
            tid: 91,
            content: "local A",
            trigger: "controlled_edit",
          }),
        ],
        [
          expect.objectContaining({
            type: "set_draft",
            tid: 92,
            content: "local B",
            trigger: "controlled_edit",
          }),
        ],
      ]);
    });
    expect(connection.createTask).not.toHaveBeenCalled();
    expect(connection.deleteTask).not.toHaveBeenCalled();
    expect(connection.setEntryPoint).not.toHaveBeenCalled();
    expect(connection.setAgentName).not.toHaveBeenCalled();
  });

  it("opens the reset numeric draft from a fresh snapshot", async () => {
    await renderManager();
    const connection = testState.connection!;
    testState.route.tid = "91";

    const snapshot = persistedSnapshot(91, "reloaded persisted draft");
    await act(() => {
      connection.onStatusChange?.("disconnected");
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(serverStatus());
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(globalTaskTypes("entry", "type"));
      connection.onControlMessage?.(projectTaskTypes("entry", "type"));
      connection.onControlMessage?.(agents("agent"));
      testState.uuid = "persisted-reload-uuid";
      connection.onControlMessage?.(tasksList([snapshot]));
      testState.uuid = "submission-uuid";
    });

    expect(connection.requestHistory).not.toHaveBeenCalled();
    const opened = (await renderManager()).draftView;
    if (!opened || opened.kind !== "resolved") {
      throw new Error("Fresh snapshot did not open the numeric draft");
    }
    expect(opened).toMatchObject({
      remoteTid: 91,
      text: "reloaded persisted draft",
      entryPoint: "entry",
      agent: "agent",
    });
    expect(connection.createTask).not.toHaveBeenCalled();
    expect(connection.deleteTask).not.toHaveBeenCalled();
  });

  it("publishes the user message when a controlled draft becomes active", async () => {
    const attached = await prepareEditableDraft();
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      attached.onTextChange("A waits for its pending save");
    });
    const connection = testState.connection!;
    expect(connection.deleteTask).not.toHaveBeenCalled();
    const expected = {
      type: "user",
      content: [{ type: "text", text: "A became active" }],
    };
    await act(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        71,
        {
          type: "item/started",
          item_id: "active-a-message",
          item_type: "user_message",
          content: [{ type: "text", text: "A became active" }],
        },
        undefined,
        undefined,
        { base: null },
      );
    });
    expect(manager!.getByTid(71)?.messages).toContainEqual(
      expect.objectContaining(expected),
    );
    expect((await renderManager()).draftView).toBeNull();
  });

  it("publishes the agent acknowledgement when a controlled draft becomes active", async () => {
    const attached = await prepareEditableDraft();
    const task = manager!.getByTid(71);
    if (!task) throw new Error("A was not materialized");
    testState.uuid = "a-agent-ack";
    await act(() => {
      manager!.send(task.uuid, "acknowledge A before B");
    });
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      attached.onTextChange("A waits for its acknowledgement save");
    });

    const connection = testState.connection!;
    expect(connection.deleteTask).not.toHaveBeenCalled();
    const expected = {
      type: "user",
      nonce: "a-agent-ack",
      ackState: 2,
    };
    await act(() => {
      connection.onUnconfirmedUserMessage?.(
        71,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "a-agent-ack",
          content: [{ type: "text", text: "acknowledge A before B" }],
        },
        "a-agent-ack",
        undefined,
        true,
        undefined,
        undefined,
        null,
      );
    });
    expect(manager!.getByTid(71)?.messages).toContainEqual(
      expect.objectContaining(expected),
    );
    expect((await renderManager()).draftView).toBeNull();
  });

  it("keeps the canonical project composer available until project metadata resolves", async () => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(globalTaskTypes("entry", "blank"));
      connection.onControlMessage?.(agents("agent"));
    });

    await renderManager();
    expect(connection.requestTaskTypes).toHaveBeenCalledWith(
      "source",
      "/source-project",
    );

    const waitingForMetadata = (await renderManager()).draftView;
    if (!waitingForMetadata || waitingForMetadata.kind !== "resolved") {
      throw new Error("Canonical project draft did not initialize");
    }
    expect(waitingForMetadata).toMatchObject({
      text: "",
      entryPoint: "",
      agent: "",
      disabled: false,
      metadataReady: false,
    });

    await act(() => {
      waitingForMetadata.onTextChange("type before project metadata");
      waitingForMetadata.onEntryPointChange("must-not-be-used");
      waitingForMetadata.onAgentChange("must-not-be-used");
      waitingForMetadata.onSubmit([]);
    });
    await new Promise((resolve) => setTimeout(resolve, 32));
    expect(connection.createTask).not.toHaveBeenCalled();
    expect((await renderManager()).draftView).toMatchObject({
      text: "type before project metadata",
      entryPoint: "",
      agent: "",
      disabled: false,
      metadataReady: false,
    });

    await act(() => {
      connection.onControlMessage?.(projectTaskTypes("project-entry", "blank"));
    });
    await waitForManagerCall(() => {
      expect(connection.createTask).toHaveBeenCalledTimes(1);
    });

    expect(connection.createTask).toHaveBeenCalledWith(
      "source",
      "/source-project",
      "project-entry",
      "",
      undefined,
      "submission-uuid",
    );
    expect((await renderManager()).draftView).toMatchObject({
      entryPoint: "project-entry",
      agent: "agent",
      metadataReady: true,
    });
  });

  it("resolves a typed canonical draft in the catalog handler", async () => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(globalTaskTypes("entry", "blank"));
      connection.onControlMessage?.(agents("agent"));
    });

    const waitingForMetadata = (await renderManager()).draftView;
    if (!waitingForMetadata || waitingForMetadata.kind !== "resolved") {
      throw new Error("Canonical project draft did not initialize");
    }
    expect(waitingForMetadata).toMatchObject({
      text: "",
      entryPoint: "",
      agent: "",
      disabled: false,
      metadataReady: false,
    });

    const text = "type before catalog metadata resolution";
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      waitingForMetadata.onTextChange(text);
    });

    await act(() => {
      connection.onControlMessage?.(projectTaskTypes("project-entry", "blank"));
      render(h(ManagerProbe, {}), root);
      const resolved = manager!.draftView;
      if (!resolved || resolved.kind !== "resolved") {
        throw new Error("Canonical project draft did not resolve metadata");
      }
      expect(connection.createTask).not.toHaveBeenCalled();
      expect(resolved).toMatchObject({
        text,
        entryPoint: "project-entry",
        agent: "agent",
        disabled: false,
        metadataReady: true,
      });

      expect(resolved.submitReady).toBe(false);
      vi.advanceTimersByTime(CREATE_DELAY_MS);
    });
    expect(connection.createTask).toHaveBeenCalledTimes(1);
    expect(connection.createTask).toHaveBeenCalledWith(
      "source",
      "/source-project",
      "project-entry",
      "",
      undefined,
      "submission-uuid",
    );
  });

  it("edits and saves a known numeric draft before its picker catalog arrives", async () => {
    const view = await seedPreCatalogPersistedDraft({
      ...persistedSnapshot(91, "persisted before catalog"),
      task_type: "snapshot-type",
    });
    expect(view).toMatchObject({
      editorId: "task:91",
      remoteTid: 91,
      text: "persisted before catalog",
      entryPoint: "entry",
      agent: "agent",
      metadataReady: false,
      disabled: false,
    });
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("edited before catalog");
      view.onEntryPointChange("other-entry");
      view.onAgentChange("other-agent");
      view.onSubmit([]);
    });
    const connection = testState.connection!;
    expect(connection.writeComposer).not.toHaveBeenCalled();
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).toHaveBeenCalledWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 91,
        content: "edited before catalog",
        trigger: "controlled_edit",
        correlation_id: expect.any(String) as unknown,
      }),
    );
    expect(connection.setEntryPoint).not.toHaveBeenCalled();
    expect(connection.setAgentName).not.toHaveBeenCalled();
    expect(connection.createTask).not.toHaveBeenCalled();
    expect(sealRequests(connection)).toEqual([]);
    expect(manager!.getByTid(91)).toMatchObject({
      entryPoint: "entry",
      agentName: "agent",
      taskType: "snapshot-type",
      serverDraft: "persisted before catalog",
      title: "edited before catalog",
    });
  });

  it("validates a persisted task against an arrived catalog without rewriting it", async () => {
    await seedPreCatalogPersistedDraft({
      ...persistedSnapshot(94),
      task_type: "snapshot-type",
    });
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.({
        type: "project_task_types_list",
        workspace: "source",
        project_path: "/source-project",
        entry_points: [
          {
            name: "catalog-entry",
            task_type: "catalog-type",
            default_agent: "agent",
            allowed_agents: ["agent", "alternate", "replacement-agent"],
            description: "",
            model_class: "",
            read_only: false,
          },
          {
            name: "entry",
            task_type: "persisted-catalog-type",
            default_agent: "agent",
            allowed_agents: ["agent", "alternate", "replacement-agent"],
            description: "",
            model_class: "",
            read_only: false,
          },
          {
            name: "entry-b",
            task_type: "type-b",
            default_agent: "agent",
            allowed_agents: ["agent", "alternate", "replacement-agent"],
            description: "",
            model_class: "",
            read_only: false,
          },
        ],
        type_info: [],
      } satisfies ControlMessage);
    });
    await renderManager();

    const resolvedDraftView = (await renderManager()).draftView;
    expect(resolvedDraftView).toMatchObject({
      entryPoint: "entry",
      agent: "agent",
      metadataReady: true,
    });
    if (!resolvedDraftView || resolvedDraftView.kind !== "resolved") {
      throw new Error(
        "Catalog resolution did not keep the persisted draft attached",
      );
    }
    await act(() => {
      resolvedDraftView.onTextChange("edited with catalog");
    });
    expect(manager!.getByTid(94)).toMatchObject({
      entryPoint: "entry",
      taskType: "snapshot-type",
    });

    await act(() => {
      testState.uuid = "pre-catalog-switch-b-uuid";
      connection.onControlMessage?.(
        taskUpdateFixture({
          ...persistedSnapshot(95, "persisted B"),
          task_type: "type-b",
          entry_point: "entry-b",
          agent_name: "agent-b",
        }) satisfies ControlMessage,
      );
      testState.uuid = "submission-uuid";
    });
    testState.route.tid = "95";
    const switchedDraftView = (await renderManager()).draftView;
    expect(switchedDraftView).toMatchObject({
      editorId: "task:95",
      remoteTid: 95,
      entryPoint: "entry-b",
      agent: "agent-b",
      metadataReady: true,
    });
  });

  it.each([
    ["active", { status: "active" }],
    ["alive", { alive: true }],
    ["processing", { isProcessing: true }],
    ["missing entry point", { entry_point: "" }],
    ["wrong project", { project_path: "/other-project" }],
    ["wrong workspace", { workspace: "other" }],
  ] satisfies [string, Partial<TaskSnapshotFixture>][])(
    "does not open a direct editor for a snapshot that is %s",
    async (_condition, change) => {
      await bootstrapProject();
      testState.route.tid = "95";
      expect((await renderManager()).draftView).toBeNull();
      await act(() => {
        testState.connection!.onControlMessage?.(
          taskUpdateFixture({ ...persistedSnapshot(95), ...change }),
        );
      });
      expect((await renderManager()).draftView).toBeNull();
      expect(testState.connection!.createTask).not.toHaveBeenCalled();
    },
  );

  it.each(["", "  "])(
    "opens an empty pending task at its persisted route (draft=%j)",
    async (draft) => {
      await bootstrapProject();
      testState.route.tid = "95";
      await renderManager();
      await act(() => {
        testState.connection!.onControlMessage?.(
          taskUpdateFixture({ ...persistedSnapshot(95), draft }),
        );
      });
      expect((await renderManager()).draftView).toMatchObject({
        editorId: "task:95",
        text: draft,
      });
      expect(testState.connection!.createTask).not.toHaveBeenCalled();
    },
  );

  it("restores a whitespace-only pending draft with its sidebar status and composer focus", async () => {
    await bootstrapProject();
    const text = "  \n ";
    testState.route.tid = "95";
    showDraftComposer = true;
    document.body.append(root);
    try {
      await renderManager();
      await act(() => {
        deliverTaskList(testState.connection!.onControlMessage, [
          persistedSnapshot(95, text),
        ]);
      });

      const restored = await renderManager();
      expect(restored.draftView).toMatchObject({ remoteTid: 95, text });
      expect(restored.store.projectTid(95, sidebarRow)?.statusClass).toBe(
        "draft",
      );
      const textarea = root.querySelector("textarea");
      expect(textarea?.value).toBe(text);
      expect(document.activeElement).toBe(textarea);
    } finally {
      root.remove();
    }
  });

  it("keeps a pending task with messages on the ordinary path", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(taskUpdateFixture(persistedSnapshot(95)));
      deliverFixtureEvent(
        connection.onTaskMessage,
        95,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "existing-user",
          text: "existing message",
        },
        1,
        undefined,
        { base: null },
      );
    });
    testState.route.tid = "95";
    const manager = await renderManager();
    expect(manager.getByTid(95)?.messages).toHaveLength(1);
    expect(manager.draftView).toBeNull();
  });

  const catalogWithoutEntry = {
    type: "project_task_types_list",
    workspace: "source",
    project_path: "/source-project",
    entry_points: [],
    type_info: [],
  } satisfies ControlMessage;

  it("an unlisted-entry editor clears with one delete and cannot submit", async () => {
    await seedPreCatalogPersistedDraft(persistedSnapshot(95));
    const connection = testState.connection!;
    await act(() => connection.onControlMessage?.(catalogWithoutEntry));
    const view = (await renderManager()).draftView as DraftViewSnapshot;
    expect(view.submitReady).toBe(false);
    await act(() => {
      view.onSubmit([]);
      view.onTextChange("");
    });
    expect(sealRequests(connection)).toEqual([]);
    expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(95);
  });

  it("publishes roster changes with the same default agent", async () => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => connection.onControlMessage?.(agents("agent")));
    const previous = (await renderManager()).agents;
    const roster = [
      ...previous,
      agentInfoEntry({
        name: "second",
        driver: "codex",
        supports_steering: true,
        availability: "available" as const,
      }),
    ];
    await act(() => {
      connection.onControlMessage?.({
        type: "agents_list",
        agents: roster,
        default_agent: "agent",
      });
    });
    expect(manager!.agents).toEqual(roster);
    await act(() => {
      connection.onControlMessage?.({
        type: "agents_list",
        agents: roster.map((agent) => ({ ...agent })),
        default_agent: "agent",
      });
    });
    expect(manager!.agents).toBe(roster);
  });

  it("updates the sidebar projection before the persisted draft save is sent", async () => {
    const view = await seedPreCatalogPersistedDraft(
      persistedSnapshot(95, "old text"),
    );
    const connection = testState.connection!;
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });

    await act(() => {
      view.onTextChange("new text");
    });
    expect(manager!.store.projectTid(95, sidebarRow)?.title).toBe("new text");
    expect(manager!.getByTid(95)?.serverDraft).toBe("old text");

    await act(() => {
      vi.advanceTimersByTime(499);
    });
    expect(connection.writeComposer).not.toHaveBeenCalled();
    expect(manager!.getByTid(95)?.serverDraft).toBe("old text");

    await act(() => {
      vi.advanceTimersByTime(1);
    });
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 95,
        content: "new text",
        trigger: "controlled_edit",
        correlation_id: expect.any(String) as unknown,
      }),
    );
    expect(manager!.getByTid(95)?.serverDraft).toBe("old text");

    await act(() =>
      connection.onControlMessage?.(
        taskUpdateFixture(persistedSnapshot(95, "new text")),
      ),
    );
    expect(manager!.store.projectTid(95, sidebarRow)?.title).toBe("new text");
    expect(manager!.store.getByTid(95)?.serverDraft).toBe("new text");
  });

  it("admits the persisted draft when a rejecting catalog arrives first", async () => {
    testState.route.tid = "95";
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(catalogWithoutEntry);
      deliverTaskList(connection.onControlMessage, [
        persistedSnapshot(95, "server draft"),
      ]);
    });
    const view = await renderManager();
    expect(view.draftView).toMatchObject({
      editorId: "task:95",
      text: "server draft",
      submitReady: false,
    });
    expect(view.getByTid(95)?.serverDraft).toBe("server draft");
    expect(connection.writeComposer).not.toHaveBeenCalled();
  });

  it.each(["unedited", "pending edit", "already saved"] as const)(
    "keeps a persisted draft controlled when a rejecting catalog arrives after a %s snapshot",
    async (variant) => {
      const view = await seedPreCatalogPersistedDraft(
        persistedSnapshot(95, "server draft"),
      );
      const connection = testState.connection!;
      const image = seedEditorImage(view.editorId);
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      if (variant !== "unedited") {
        await act(() => {
          view.onTextChange("local edit");
          if (variant === "already saved")
            vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
        });
      }
      expect(connection.writeComposer).toHaveBeenCalledTimes(
        variant === "already saved" ? 1 : 0,
      );
      await act(() => {
        connection.onControlMessage?.(catalogWithoutEntry);
        vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS - 1);
      });
      const controlled = (await renderManager()).draftView as DraftViewSnapshot;
      expect(controlled).toMatchObject({
        editorId: "task:95",
        text: variant === "unedited" ? "server draft" : "local edit",
        submitReady: false,
      });
      expect(connection.writeComposer).toHaveBeenCalledTimes(
        variant === "already saved" ? 1 : 0,
      );
      await act(() => {
        vi.advanceTimersByTime(1);
      });
      if (variant === "unedited")
        expect(connection.writeComposer).not.toHaveBeenCalled();
      else
        expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
          expect.objectContaining({
            type: "set_draft",
            tid: 95,
            content: "local edit",
            trigger: "controlled_edit",
            correlation_id: expect.any(String) as unknown,
          }),
        );
      expect(imageStore.entries.get(view.editorId)).toBe(image);
      expect(image.images).toHaveLength(1);
      await act(() => {
        controlled.onTextChange("next edit");
      });
      expect((await renderManager()).draftView).toMatchObject({
        editorId: view.editorId,
        text: "next edit",
      });
      expect(connection.deleteTask).not.toHaveBeenCalled();
    },
  );

  it.each(["task_updated", "tasks_list"] as const)(
    "keeps a pending edit controlled when %s names an unavailable entry point",
    async (frame) => {
      await bootstrapProject();
      testState.route.tid = "96";
      const connection = testState.connection!;
      await act(() => {
        connection.onControlMessage?.(taskUpdateFixture(persistedSnapshot(96)));
      });
      const view = (await renderManager()).draftView as DraftViewSnapshot;
      expect(view.editorId).toBe("task:96");
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      const edit = "pending local edit";
      await act(() => {
        view.onTextChange(edit);
      });
      expect(connection.writeComposer).not.toHaveBeenCalled();
      const snapshot = { ...persistedSnapshot(96), entry_point: "unavailable" };
      await act(() => {
        // Open via task_updated so this can be the epoch's first list entry.
        if (frame === "tasks_list") {
          deliverTaskList(connection.onControlMessage, [snapshot]);
          connection.onControlMessage?.(taskDetailsFixture(snapshot));
        } else {
          connection.onControlMessage?.(taskUpdateFixture(snapshot));
        }
      });
      const manager = await renderManager();
      expect(manager.draftView).toMatchObject({
        editorId: "task:96",
        text: edit,
        entryPoint: "unavailable",
        submitReady: false,
      });
      const task = manager.getByTid(96)!;
      expect(task.entryPoint).toBe("unavailable");
      expect(task.serverDraft).toBe(snapshot.draft);
      expect(manager.ordinaryDraftStore.read(task.uuid)).toBe(edit);
      expect(task.ordinaryDraftPresent).toBeFalsy();
      expect(connection.writeComposer).not.toHaveBeenCalled();
      await act(() => {
        vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
      });
      expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
        expect.objectContaining({
          type: "set_draft",
          tid: 96,
          content: edit,
          trigger: "controlled_edit",
          correlation_id: expect.any(String) as unknown,
        }),
      );
    },
  );

  it("merges an unavailable-entry snapshot without writing its text back", async () => {
    await bootstrapProject();
    testState.route.tid = "96";
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(
        taskUpdateFixture(persistedSnapshot(96, "baseline")),
      );
    });
    const view = (await renderManager()).draftView as DraftViewSnapshot;
    expect(view.metadataReady).toBe(true);
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    const idleTimers = vi.getTimerCount();
    await act(() => {
      view.onTextChange("transient edit");
      view.onTextChange("baseline");
    });
    await act(() => {
      vi.advanceTimersByTime(0);
    });
    expect(vi.getTimerCount()).toBe(idleTimers + 1);
    await act(() => {
      connection.onControlMessage?.(
        draftUpdatedMessage(96, 1, "merged server text"),
      );
      connection.onControlMessage?.(
        taskUpdateFixture({
          ...persistedSnapshot(96, "merged server text"),
          entry_point: "unavailable",
        }),
      );
    });
    expect(vi.getTimerCount()).toBe(idleTimers + 1);
    const controlled = await renderManager();
    expect(controlled.draftView?.text).toBe("merged server text");
    expect(controlled.draftView).toMatchObject({
      editorId: "task:96",
      entryPoint: "unavailable",
      submitReady: false,
    });
    expect(connection.writeComposer).not.toHaveBeenCalled();
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).not.toHaveBeenCalled();
  });

  it("waits for project types and the global default on a direct route", async () => {
    await renderManager();
    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "workspaces_list",
        workspaces: [
          {
            name: "source",
            projects: [
              {
                name: "project",
                path: "/source-project",
                virtual: false,
                exists: true,
              },
            ],
            default_agent: "agent",
            default_task_type: "",
            discovery: "ready",
          },
        ],
      } satisfies ControlMessage);
      testState.connection!.onControlMessage?.({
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
      } satisfies ControlMessage);
    });

    expect((await renderManager()).draftView).toMatchObject({
      kind: "resolved",
      disabled: false,
      metadataReady: false,
    });
    expect(testState.connection!.requestTaskTypes).toHaveBeenCalledWith(
      "source",
      "/source-project",
    );

    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "project_task_types_list",
        workspace: "source",
        project_path: "/source-project",
        entry_points: [
          {
            name: "other-project-entry",
            task_type: "other-project-task",
            default_agent: "agent",
            allowed_agents: ["agent", "alternate", "replacement-agent"],
            description: "",
            model_class: "",
            read_only: false,
          },
          {
            name: "project-entry",
            task_type: "project-task",
            default_agent: "agent",
            allowed_agents: ["agent", "alternate", "replacement-agent"],
            description: "",
            model_class: "",
            read_only: false,
          },
        ],
        type_info: [],
      } satisfies ControlMessage);
    });

    expect((await renderManager()).draftView).toMatchObject({
      kind: "resolved",
      disabled: false,
      metadataReady: false,
    });
    await act(() => {
      testState.connection!.onControlMessage?.({
        ...globalTaskTypes("other-project-entry", "other-project-task"),
        workspace: "source",
        project_path: "",
      } satisfies ControlMessage);
    });
    expect((await renderManager()).draftView).toMatchObject({
      kind: "resolved",
      metadataReady: false,
    });
    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "task_types_list",
        workspace: "",
        project_path: "",
        entry_points: [
          {
            name: "global-entry",
            task_type: "project-task",
            default_agent: "agent",
            allowed_agents: ["agent", "alternate", "replacement-agent"],
            description: "",
            model_class: "",
            read_only: false,
          },
        ],
        type_info: [],
        default_task_type: "project-task",
      } satisfies ControlMessage);
    });

    const draftView = (await renderManager()).draftView;
    if (!draftView || draftView.kind !== "resolved") {
      throw new Error("Project entry-point response did not resolve the route");
    }
    expect(draftView.entryPoint).toBe("project-entry");
    await act(() => {
      draftView.onTextChange("project-only bootstrap");
    });
    await waitForManagerCall(() => {
      expect(testState.connection!.createTask).toHaveBeenCalledWith(
        "source",
        "/source-project",
        "project-entry",
        "",
        undefined,
        "submission-uuid",
      );
    });
  });

  it("records a void project type request for the current epoch", async () => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
    });
    await renderManager();
    expect(connection.requestTaskTypes).toHaveBeenCalledTimes(1);

    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
    });
    await renderManager();
    expect(connection.requestTaskTypes).toHaveBeenCalledTimes(1);
  });

  it("advances composer image tokens across reset without coupling projects", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    const initialA = (await renderManager()).draftView;
    if (!initialA || initialA.kind !== "resolved") {
      throw new Error("Initial project draft did not resolve");
    }
    expect(initialA.composerResetToken).toBe(0);

    await act(() => {
      connection.onStatusChange?.("disconnected");
      connection.onStatusChange?.("connected");
    });
    await bootstrapProject();

    const afterZeroReset = (await renderManager()).draftView;
    if (!afterZeroReset || afterZeroReset.kind !== "resolved") {
      throw new Error("Fresh project draft did not resolve after reset");
    }
    expect(afterZeroReset.composerResetToken).toBeGreaterThan(
      initialA.composerResetToken,
    );

    await act(() => {
      afterZeroReset.onTextChange("draft A before local clear");
      afterZeroReset.onTextChange("");
    });
    const afterLocalClear = (await renderManager()).draftView;
    if (!afterLocalClear || afterLocalClear.kind !== "resolved") {
      throw new Error(
        "Project draft did not remain resolved after local clear",
      );
    }
    expect(afterLocalClear.viewKey).not.toBe(afterZeroReset.viewKey);

    testState.route.workspace = "other";
    testState.route.project = "other-project";
    await renderManager();
    await act(() => {
      connection.onControlMessage?.({
        type: "project_task_types_list",
        workspace: "other",
        project_path: "/other-project",
        entry_points: [
          {
            name: "entry",
            task_type: "blank",
            default_agent: "agent",
            allowed_agents: ["agent", "alternate", "replacement-agent"],
            description: "",
            model_class: "",
            read_only: false,
          },
        ],
        type_info: [],
      } satisfies ControlMessage);
    });

    const beforeResetB = (await renderManager()).draftView;
    if (!beforeResetB || beforeResetB.kind !== "resolved") {
      throw new Error("Second project draft did not resolve before reset");
    }
    expect(beforeResetB.composerResetToken).toBe(
      afterZeroReset.composerResetToken,
    );

    testState.route.workspace = "source";
    testState.route.project = "project";
    await act(() => {
      connection.onStatusChange?.("disconnected");
      connection.onStatusChange?.("connected");
    });
    await bootstrapProject();

    const afterIncrementedReset = (await renderManager()).draftView;
    if (!afterIncrementedReset || afterIncrementedReset.kind !== "resolved") {
      throw new Error("Project draft did not resolve after incremented reset");
    }
    expect(afterIncrementedReset.viewKey).not.toBe(afterLocalClear.viewKey);

    testState.route.workspace = "other";
    testState.route.project = "other-project";
    await renderManager();
    await act(() => {
      connection.onControlMessage?.({
        type: "project_task_types_list",
        workspace: "other",
        project_path: "/other-project",
        entry_points: [
          {
            name: "entry",
            task_type: "blank",
            default_agent: "agent",
            allowed_agents: ["agent", "alternate", "replacement-agent"],
            description: "",
            model_class: "",
            read_only: false,
          },
        ],
        type_info: [],
      } satisfies ControlMessage);
    });

    const projectB = (await renderManager()).draftView;
    if (!projectB || projectB.kind !== "resolved") {
      throw new Error("Second project draft did not resolve after reset");
    }
    expect(projectB.composerResetToken).toBe(
      afterIncrementedReset.composerResetToken,
    );
  });

  it("drops a prior connection epoch before bootstrapping fresh project defaults", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await bootstrapGlobalDefaultProject("entry-a", "type-a", "agent-a");
    const connection = testState.connection!;
    const initial = (await renderManager()).draftView;
    if (!initial || initial.kind !== "resolved") {
      throw new Error("Initial project defaults did not resolve");
    }
    expect(initial.entryPoint).toBe("entry-a");
    expect(initial.agent).toBe("agent-a");

    connection.requestTaskTypes.mockClear();
    testState.hidden = false;
    emitGlobalDefaultProjectBootstrap("entry-a", "type-a", "agent-a");
    expect(testState.animationFrames.size).toBe(1);

    await act(() => {
      connection.onStatusChange?.("disconnected");
    });
    await flushAnimationFrames();

    const afterStaleBootstrap = await renderManager();
    expect(afterStaleBootstrap.connected).toBe(false);
    expect(afterStaleBootstrap.draftView).toMatchObject({
      kind: "unresolved",
      disabled: true,
    });
    expect(connection.requestTaskTypes).not.toHaveBeenCalled();

    testState.hidden = true;
    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
    });
    await renderManager();
    expect(connection.requestTaskTypes).toHaveBeenCalledTimes(1);
    expect(connection.requestTaskTypes).toHaveBeenCalledWith(
      "source",
      "/source-project",
    );

    await act(() => {
      connection.onControlMessage?.(globalTaskTypes("entry-b", "type-b"));
      connection.onControlMessage?.(
        projectTaskTypes("entry-b", "type-b", "agent-b"),
      );
      connection.onControlMessage?.(agents("agent-b"));
    });

    const fresh = (await renderManager()).draftView;
    if (!fresh || fresh.kind !== "resolved") {
      throw new Error("Fresh project defaults did not resolve");
    }
    expect(fresh.entryPoint).toBe("entry-b");
    expect(fresh.agent).toBe("agent-b");

    await act(() => {
      fresh.onTextChange("create with fresh defaults");
    });
    await waitForManagerCall(() => {
      expect(connection.createTask).toHaveBeenCalledWith(
        "source",
        "/source-project",
        "entry-b",
        "",
        undefined,
        fresh.editorId.slice("composition:".length),
      );
    });
  });

  it("drops closed-interval catalogs before bootstrapping fresh project defaults", async () => {
    await bootstrapGlobalDefaultProject("entry-a", "type-a", "agent-a");
    const connection = testState.connection!;
    connection.requestTaskTypes.mockClear();
    testState.hidden = false;

    await act(() => {
      connection.onStatusChange?.("disconnected");
    });
    emitGlobalDefaultProjectBootstrap("entry-a", "type-a", "agent-a");
    expect(testState.animationFrames.size).toBe(0);

    await act(() => {
      connection.onStatusChange?.("connected");
    });
    await flushAnimationFrames();

    const whileClosed = await renderManager();
    expect(whileClosed.connected).toBe(false);
    expect(whileClosed.draftView).toMatchObject({
      kind: "unresolved",
      disabled: true,
    });
    expect(connection.requestTaskTypes).not.toHaveBeenCalled();

    testState.hidden = true;
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
    });
    await renderManager();
    expect(connection.requestTaskTypes).toHaveBeenCalledTimes(1);
    expect(connection.requestTaskTypes).toHaveBeenCalledWith(
      "source",
      "/source-project",
    );

    await act(() => {
      connection.onControlMessage?.(globalTaskTypes("entry-b", "type-b"));
      connection.onControlMessage?.(
        projectTaskTypes("entry-b", "type-b", "agent-b"),
      );
      connection.onControlMessage?.(agents("agent-b"));
    });

    const fresh = (await renderManager()).draftView;
    if (!fresh || fresh.kind !== "resolved") {
      throw new Error("Fresh project defaults did not resolve");
    }
    expect(fresh.entryPoint).toBe("entry-b");
    expect(fresh.agent).toBe("agent-b");

    await act(() => {
      fresh.onTextChange("create with closed-interval defaults");
    });
    await waitForManagerCall(() => {
      expect(connection.createTask).toHaveBeenCalledWith(
        "source",
        "/source-project",
        "entry-b",
        "",
        undefined,
        fresh.editorId.slice("composition:".length),
      );
    });
  });

  it("does not initialize a reset editor from a pending old-epoch effect", async () => {
    await renderManager();
    const connection = testState.connection!;

    await act(() => {
      emitGlobalDefaultProjectBootstrap("entry-a", "type-a", "agent-a");
      render(h(ManagerProbe, {}), root);
      expect(manager!.activeWorkspace).toBe("source");

      connection.onStatusChange?.("disconnected");
    });

    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
    });
    await renderManager();
    expect(connection.requestTaskTypes).toHaveBeenLastCalledWith(
      "source",
      "/source-project",
    );

    await act(() => {
      connection.onControlMessage?.(globalTaskTypes("entry-b", "type-b"));
      connection.onControlMessage?.(
        projectTaskTypes("entry-b", "type-b", "agent-b"),
      );
      connection.onControlMessage?.(agents("agent-b"));
    });

    const fresh = (await renderManager()).draftView;
    if (!fresh || fresh.kind !== "resolved") {
      throw new Error("Fresh project defaults did not resolve");
    }
    expect(fresh.entryPoint).toBe("entry-b");
    expect(fresh.agent).toBe("agent-b");

    await act(() => {
      fresh.onTextChange("create with fresh passive defaults");
    });
    await waitForManagerCall(() => {
      expect(connection.createTask).toHaveBeenCalledWith(
        "source",
        "/source-project",
        "entry-b",
        "",
        undefined,
        fresh.editorId.slice("composition:".length),
      );
    });
  });

  it("blocks submission when the entry point has no valid default agent", async () => {
    await renderManager();
    await act(() => {
      testState.connection!.onControlMessage?.(workspaceCatalog());
      testState.connection!.onControlMessage?.(
        globalTaskTypes("entry", "type"),
      );
      testState.connection!.onControlMessage?.(
        projectTaskTypes("entry", "type", ""),
      );
      testState.connection!.onControlMessage?.({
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
      } satisfies ControlMessage);
    });

    const draftView = (await renderManager()).draftView;
    if (!draftView || draftView.kind !== "resolved") {
      throw new Error("Empty server default did not resolve the route");
    }
    expect(draftView.agent).toBe("");
    expect(draftView.submitReady).toBe(false);

    await act(() => {
      draftView.onTextChange("create without an agent default");
      draftView.onSubmit([]);
    });
    expect(testState.connection!.createTask).not.toHaveBeenCalled();
  });

  it("writes only the changed picker before sending a persisted draft", async () => {
    const view = await prepareEditableDraft();
    const connection = testState.connection!;
    connection.setEntryPoint.mockClear();
    connection.setAgentName.mockClear();
    await act(() => {
      connection.onControlMessage?.({
        type: "agents_list",
        agents: [
          agentInfoEntry({
            name: "agent",
            driver: "claude",
            supports_steering: true,
            availability: "available" as const,
          }),
          agentInfoEntry({
            name: "alternate",
            driver: "claude",
            supports_steering: true,
            availability: "available" as const,
          }),
        ],
        default_agent: "agent",
      });
      view.onAgentChange("alternate");
    });
    const selected = (await renderManager()).draftView as DraftViewSnapshot;
    await act(() => {
      selected.onSubmit([]);
    });
    expect(connection.setDraftSelection).toHaveBeenCalledExactlyOnceWith(
      71,
      expect.objectContaining({ agent: "alternate" }),
      fieldWriteId(),
    );
    expect(connection.setEntryPoint).not.toHaveBeenCalled();
    expect(sealRequests(connection)).toEqual([]);
    const correlation_id = requireWriteId(
      connection.setDraftSelection.mock.lastCall![2],
    );
    testState.hidden = false;
    await act(() => {
      connection.onControlMessage?.(
        taskUpdateFixture({
          ...persistedSnapshot(71, selected.text),
          agent_name: "alternate",
        }),
      );
      connection.onControlMessage?.({
        type: "task_write_result",
        tid: 71,
        correlation_id,
      });
    });
    await flushAnimationFrames();
    const ready = (await renderManager()).draftView as DraftViewSnapshot;
    await act(() => {
      ready.onSubmit([]);
    });
    expect(connection.writeComposer).toHaveBeenLastCalledWith(
      expect.objectContaining({
        type: "seal_draft",
        tid: 71,
        text: selected.text,
        composer: "",
        image_ids: [],
      }),
    );
    expect(
      connection.setDraftSelection.mock.invocationCallOrder[0],
    ).toBeLessThan(connection.writeComposer.mock.invocationCallOrder.at(-1)!);
  });

  it("schedules creation after a detached composer finishes reading and uploads on the detached acknowledgement", async () => {
    await bootstrapProject();
    showDraftComposer = true;
    const view = (await renderManager()).draftView as DraftViewSnapshot;
    const read = vi
      .spyOn(FileReader.prototype, "readAsDataURL")
      .mockImplementation(() => {});
    try {
      const file = new File(["i"], "detached.png", { type: "image/png" });
      const picker = root.querySelector<HTMLInputElement>(".input-file")!;
      Object.defineProperty(picker, "files", { value: [file] });
      await actStep(() => {
        picker.dispatchEvent(new Event("change", { bubbles: true }));
      });
      expect(read).toHaveBeenCalledOnce();
      const reader = read.mock.contexts[0] as FileReader;
      showDraftComposer = false;
      await renderManager();
      expect(root.querySelector(".input-file")).toBeNull();

      const connection = testState.connection!;
      await actStep(() => {
        reader.onload?.({
          target: { result: "data:image/png;base64,aQ==" },
        } as ProgressEvent<FileReader>);
      });
      await waitForManagerCall(() => {
        expect(connection.createTask).toHaveBeenCalledExactlyOnceWith(
          "source",
          "/source-project",
          "entry",
          "",
          undefined,
          "submission-uuid",
        );
      });
      const entry = imageStore.entries.get(view.editorId)!;
      expect(entry.images.map(({ file }) => file)).toEqual([file]);
      const staged = entry.images[0]!;
      await act(() => {
        acknowledgeSubmission(71);
      });
      expect(entry.images).toEqual([]);
      expect(
        draftImageUploads.view(71, { images: [], seq: 0 }, new Set()).pending,
      ).toEqual([staged]);
      expect(root.querySelector(".input-file")).toBeNull();
    } finally {
      read.mockRestore();
    }
  });

  it.each(["absent read", "bound read", "bound sniff"] as const)(
    "keeps the editor when text is erased during a held %s",
    async (stage) => {
      const upload = vi.fn<DraftImageUploader>(() => new Promise(() => {}));
      draftImageUploads = createDraftImageUploads(upload);
      const absent = stage === "absent read";
      if (absent) await bootstrapProject();
      else await prepareEditableDraft();
      showDraftComposer = true;
      const view = (await renderManager()).draftView as DraftViewSnapshot;
      const connection = testState.connection!;
      const sniff = vi
        .spyOn(FileReader.prototype, "readAsArrayBuffer")
        .mockImplementation(() => {});
      const read = vi
        .spyOn(FileReader.prototype, "readAsDataURL")
        .mockImplementation(() => {});
      try {
        const mime =
          stage === "bound sniff" ? "application/octet-stream" : "image/png";
        const file = new File(["i"], "photo.png", { type: mime });
        const textarea =
          root.querySelector<HTMLTextAreaElement>(".input-textarea")!;
        const paste = new Event("paste", { bubbles: true, cancelable: true });
        Object.defineProperty(paste, "clipboardData", {
          value: { items: [{ kind: "file", getAsFile: () => file }] },
        });
        await actStep(() => {
          if (absent) view.onTextChange("hello");
          textarea.dispatchEvent(paste);
        });
        expect(stage === "bound sniff" ? sniff : read).toHaveBeenCalledOnce();
        testState.uuid = "replacement";
        await act(() => {
          view.onTextChange("");
        });
        expect(connection.deleteTask).not.toHaveBeenCalled();
        expect(manager!.draftView).toMatchObject({
          editorId: view.editorId,
          remoteTid: absent ? null : 71,
          text: "",
        });
        if (stage === "bound sniff") {
          const reader = sniff.mock.contexts[0] as FileReader;
          Object.defineProperty(reader, "result", {
            value: Uint8Array.of(0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10).buffer,
          });
          await actStep(() => {
            reader.onload?.({} as ProgressEvent<FileReader>);
          });
          expect(read).toHaveBeenCalledOnce();
        }
        const reader = read.mock.contexts[0] as FileReader;
        await actStep(() => {
          reader.onload?.({
            target: { result: "data:image/png;base64,aQ==" },
          } as ProgressEvent<FileReader>);
        });
        if (absent) {
          await waitForManagerCall(() => {
            expect(connection.createTask).toHaveBeenCalledOnce();
          });
          await act(() => {
            acknowledgeSubmission(71);
          });
        }
        expect(upload).toHaveBeenCalledExactlyOnceWith(
          71,
          expect.objectContaining({ file }),
          expect.any(AbortSignal),
        );
      } finally {
        sniff.mockRestore();
        read.mockRestore();
      }
    },
  );

  it.each(["unbound", "bound"] as const)(
    "blocks Send while a %s draft is reading an image and sends its reference after upload",
    async (stage) => {
      const upload = vi.fn<DraftImageUploader>(() => new Promise(() => {}));
      draftImageUploads = createDraftImageUploads(upload);
      const unbound = stage === "unbound";
      if (unbound) await bootstrapProject();
      else await prepareEditableDraft();
      showDraftComposer = true;
      const view = (await renderManager()).draftView as DraftViewSnapshot;
      const connection = testState.connection!;
      const text = unbound ? "send after attaching" : view.text;
      const read = vi
        .spyOn(FileReader.prototype, "readAsDataURL")
        .mockImplementation(() => {});
      const send = () => root.querySelector<HTMLButtonElement>(".btn-send")!;
      const enter = () => {
        root
          .querySelector<HTMLTextAreaElement>(".input-textarea")!
          .dispatchEvent(
            new KeyboardEvent("keydown", {
              key: "Enter",
              bubbles: true,
              cancelable: true,
            }),
          );
      };
      if (unbound) vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      try {
        if (unbound)
          await act(() => {
            view.onTextChange(text);
          });
        const picker = root.querySelector<HTMLInputElement>(".input-file")!;
        const file = new File(["i"], "photo.png", { type: "image/png" });
        Object.defineProperty(picker, "files", { value: [file] });
        connection.createTask.mockClear();
        await act(() => {
          expect(send().disabled).toBe(unbound);
          picker.dispatchEvent(new Event("change", { bubbles: true }));
          enter();
        });
        expect(send().disabled).toBe(true);
        await act(() => {
          send().click();
          enter();
        });
        expect(connection.createTask).not.toHaveBeenCalled();
        expect(sealRequests(connection)).toEqual([]);
        expect(read).toHaveBeenCalledOnce();
        const reader = read.mock.contexts[0] as FileReader;
        const finishRead = () => {
          reader.onload?.({
            target: { result: "data:image/png;base64,aQ==" },
          } as ProgressEvent<FileReader>);
        };
        if (unbound) await act(finishRead);
        else await actStep(finishRead);
        if (unbound) {
          expect(send().disabled).toBe(true);
          await act(() => {
            vi.advanceTimersByTime(CREATE_DELAY_MS);
          });
          expect(connection.createTask).toHaveBeenCalledExactlyOnceWith(
            "source",
            "/source-project",
            "entry",
            "",
            undefined,
            "submission-uuid",
          );
          await act(() => {
            acknowledgeSubmission(71);
          });
          await acknowledgeComposerSave(connection);
          testState.route.tid = "71";
          await renderManager();
        }
        expect(upload).toHaveBeenCalledOnce();
        expect(send().disabled).toBe(true);
        expect(sealRequests(connection)).toEqual([]);
        const [, image] = upload.mock.calls[0]!;
        await publishDraftImages(71, [
          { id: image.id, name: image.name, media_type: image.mediaType },
        ]);
        expect(send().disabled).toBe(false);
        testState.uuid = "send-after-read";
        await act(() => {
          send().click();
        });
        expect(connection.writeComposer).toHaveBeenLastCalledWith(
          expect.objectContaining({
            type: "seal_draft",
            tid: 71,
            text: text,
            composer: "",
            image_ids: [image.id],
          }),
        );
      } finally {
        read.mockRestore();
      }
    },
  );

  it.each(["before timer", "while creating"] as const)(
    "handles the last image removal %s after erasing text in the staging turn",
    async (when) => {
      await bootstrapProject();
      const view = (await renderManager()).draftView as DraftViewSnapshot;
      const connection = testState.connection!;
      const entry = controlledImageEntry(imageStore, view.editorId, 0);
      const file = new File(["i"], "image.png", { type: "image/png" });
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      await act(() => {
        view.onTextChange("some text");
        publishControlledImageEntry(
          entry,
          [
            {
              id: "image",
              name: file.name,
              file,
              mediaType: file.type,
              dataURL: "data:image/png;base64,aQ==",
            },
          ],
          [],
        );
        view.onTextChange("");
      });
      expect(imageStore.entries.get(view.editorId)).toBe(entry);
      if (when === "while creating") {
        await act(() => {
          vi.advanceTimersByTime(CREATE_DELAY_MS);
        });
        expect(connection.createTask).toHaveBeenCalledOnce();
      }
      testState.uuid = "replacement";
      await act(() => {
        view.onRemoveAttachment("image");
        vi.advanceTimersByTime(CREATE_DELAY_MS);
      });
      expect(imageStore.entries.has(view.editorId)).toBe(false);
      if (when === "while creating") {
        await act(() => {
          acknowledgeSubmission(71);
        });
        expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(71);
      } else {
        expect(connection.createTask).not.toHaveBeenCalled();
      }
    },
  );

  describe("controlled upload refusals", () => {
    async function startImageOnlyUpload() {
      let rejectUpload!: (error: Error) => void;
      const response = new Promise<DraftImageUploadResponse>(
        (_resolve, reject) => {
          rejectUpload = reject;
        },
      );
      const upload = vi.fn<DraftImageUploader>(() => response);
      draftImageUploads = createDraftImageUploads(upload);
      await bootstrapProject();
      const view = (await renderManager()).draftView as DraftViewSnapshot;
      const entry = controlledImageEntry(imageStore, view.editorId, 0);
      const file = new File(["i"], storedDraftImage.name, {
        type: "image/png",
      });
      await act(() => {
        publishControlledImageEntry(
          entry,
          [
            {
              id: storedDraftImage.id,
              name: file.name,
              file,
              mediaType: file.type,
              dataURL: "data:image/png;base64,aQ==",
            },
          ],
          [],
        );
      });
      const connection = testState.connection!;
      await waitForManagerCall(() => {
        expect(connection.createTask).toHaveBeenCalledOnce();
      });
      await act(() => {
        acknowledgeSubmission(71);
      });
      expect(upload).toHaveBeenCalledExactlyOnceWith(
        71,
        expect.objectContaining({ file }),
        expect.any(AbortSignal),
      );
      expect(root.querySelector(".input-file")).toBeNull();
      return { connection, rejectUpload, signal: upload.mock.calls[0]![2] };
    }

    async function showComposer() {
      showDraftComposer = true;
      testState.route.tid = "71";
      await renderManager();
    }

    it("keeps a refused image-only task and shows the refusal on remount", async () => {
      const { connection, rejectUpload } = await startImageOnlyUpload();
      await actStep(() => {
        rejectUpload(new DraftImageUploadRefused("Unsupported image format"));
      });
      expect(connection.deleteTask).not.toHaveBeenCalled();
      expect(manager!.getByTid(71)?.status).toBe("pending");
      await showComposer();
      expect(root.querySelector(".attach-error")?.textContent).toContain(
        "image.png cannot be attached: Unsupported image format",
      );
      expect(root.querySelector<HTMLButtonElement>(".btn-send")?.disabled).toBe(
        true,
      );
    });

    it("keeps an image-only task after a network failure so the stored image can appear", async () => {
      const { connection, rejectUpload } = await startImageOnlyUpload();
      await actStep(() => {
        rejectUpload(new TypeError("Failed to fetch"));
      });
      expect(connection.deleteTask).not.toHaveBeenCalled();
      await publishDraftImages(71);
      await showComposer();
      await act(() => {
        (manager!.draftView as DraftViewSnapshot).onTextChange(
          "temporary text",
        );
        (manager!.draftView as DraftViewSnapshot).onTextChange("");
      });
      expect(root.querySelector(".attach-error")?.textContent).toContain(
        "Failed to fetch",
      );
      expect(
        root.querySelector(".image-preview img")?.getAttribute("src"),
      ).toBe("/_/api/draft-image?tid=71&id=image");
      expect(connection.deleteTask).not.toHaveBeenCalled();
    });

    it("cancels the last uploading image and deletes the empty pending task", async () => {
      const { connection, signal } = await startImageOnlyUpload();
      await showComposer();
      await act(() => {
        root
          .querySelector<HTMLButtonElement>('[aria-label="Remove image"]')!
          .click();
      });
      expect(signal.aborted).toBe(true);
      expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(71);
    });

    it("keeps the task when a persisted image is removed while another upload is pending", async () => {
      const { connection } = await startImageOnlyUpload();
      const saved = { ...storedDraftImage, id: "another-image" };
      await act(() => {
        deliverTaskList(connection.onControlMessage, [
          persistedSnapshot(71, ""),
        ]);
      });
      await publishDraftImages(71, [saved]);
      await showComposer();
      await act(() => {
        root
          .querySelector<HTMLButtonElement>('[aria-label="Remove image"]')!
          .click();
      });
      expect(connection.removeDraftImages).toHaveBeenCalledExactlyOnceWith(71, [
        saved.id,
      ]);
      expect(connection.deleteTask).not.toHaveBeenCalled();
    });

    it("dismisses the upload refusal without deleting the empty task", async () => {
      const { connection, rejectUpload } = await startImageOnlyUpload();
      await actStep(() => {
        rejectUpload(new DraftImageUploadRefused("Unsupported image format"));
      });
      await showComposer();
      expect(connection.deleteTask).not.toHaveBeenCalled();
      await act(() => {
        root
          .querySelector<HTMLButtonElement>(
            '[aria-label="Dismiss attachment errors"]',
          )!
          .click();
        expect(connection.deleteTask).not.toHaveBeenCalled();
      });
      expect(draftImageUploads.refusals(71)).toEqual([]);
    });
  });

  it.each(["", "keep this text"])(
    "removes a persisted attachment with draft text %j",
    async (text) => {
      await bootstrapProject();
      testState.route.tid = "71";
      showDraftComposer = true;
      await act(() => {
        deliverTaskList(testState.connection!.onControlMessage, [
          {
            ...persistedSnapshot(71, text),
            draft_images: { images: [storedDraftImage], seq: 1 },
          },
        ]);
      });
      await renderManager();
      await act(() => {
        root
          .querySelector<HTMLButtonElement>('[aria-label="Remove image"]')!
          .click();
      });
      const connection = testState.connection!;
      expect(connection.removeDraftImages).toHaveBeenCalledExactlyOnceWith(71, [
        storedDraftImage.id,
      ]);
      if (text) expect(connection.deleteTask).not.toHaveBeenCalled();
      else expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(71);
    },
  );

  describe("persisted attachment removal while the broadcast is held", () => {
    const second = { ...storedDraftImage, id: "second-image" };
    const removeButtons = () =>
      Array.from(
        root.querySelectorAll<HTMLButtonElement>('[aria-label="Remove image"]'),
      );

    async function openControlledDraft(
      text: string,
      images = [storedDraftImage],
    ) {
      await bootstrapProject();
      testState.route.tid = "71";
      showDraftComposer = true;
      const connection = testState.connection!;
      await act(() => {
        deliverTaskList(connection.onControlMessage, [
          {
            ...persistedSnapshot(71, text),
            draft_images: { images, seq: 1 },
          },
        ]);
      });
      await renderManager();
      return connection;
    }

    it("deletes the draft when the text is erased after removing its only image", async () => {
      const connection = await openControlledDraft("erase this");
      const view = manager!.draftView as DraftViewSnapshot;
      await act(() => {
        removeButtons()[0]!.click();
        expect(connection.deleteTask).not.toHaveBeenCalled();
        view.onTextChange("");
      });
      expect(connection.removeDraftImages).toHaveBeenCalledExactlyOnceWith(71, [
        storedDraftImage.id,
      ]);
      expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(71);
    });

    it("deletes the draft when both images are removed before either acknowledgement", async () => {
      const connection = await openControlledDraft("", [
        storedDraftImage,
        second,
      ]);
      const [removeFirst, removeSecond] = removeButtons();
      await act(() => {
        removeFirst!.click();
        expect(connection.deleteTask).not.toHaveBeenCalled();
        removeSecond!.click();
      });
      expect(connection.removeDraftImages.mock.calls).toEqual([
        [71, [storedDraftImage.id]],
        [71, [second.id]],
      ]);
      expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(71);
    });

    it("sends only the remaining image when Send follows removal in the same turn", async () => {
      const connection = await openControlledDraft("send this", [
        storedDraftImage,
        second,
      ]);
      await act(() => {
        removeButtons()[0]!.click();
        root.querySelector<HTMLButtonElement>(".btn-send")!.click();
      });
      expect(connection.removeDraftImages).toHaveBeenCalledExactlyOnceWith(71, [
        storedDraftImage.id,
      ]);
      expect(connection.writeComposer).toHaveBeenLastCalledWith(
        expect.objectContaining({
          type: "seal_draft",
          tid: 71,
          text: "send this",
          composer: "",
          image_ids: [second.id],
        }),
      );
      expect(connection.deleteTask).not.toHaveBeenCalled();
    });
  });

  it.each([true, false])(
    "adopts the latest published attachment count (image present: %s)",
    async (hasImage) => {
      await bootstrapProject();
      const tid = 71;
      const connection = testState.connection!;
      await act(() => {
        deliverTaskList(connection.onControlMessage, [
          {
            ...persistedSnapshot(tid, "erase this"),
            draft_images: {
              images: hasImage ? [] : [storedDraftImage],
              seq: 1,
            },
          },
        ]);
      });
      await act(() => {
        connection.onControlMessage?.({
          type: "draft_images_updated",
          tid,
          draft_images: {
            images: hasImage ? [storedDraftImage] : [],
            seq: 2,
          },
        });
      });
      testState.route.tid = String(tid);
      expect((await renderManager()).draftView).toMatchObject({
        editorId: `task:${tid}`,
        remoteTid: tid,
      });

      // Exercise the adopted count without the text callback refreshing it.
      await act(() => {
        manager!.dispatchDraftIntentForTest!({
          type: "edit-text",
          editorId: `task:${tid}`,
          hasText: false,
        });
      });
      expect(connection.deleteTask.mock.calls).toEqual(hasImage ? [] : [[tid]]);
    },
  );

  it("opens a snapshot containing only a persisted draft image", async () => {
    await bootstrapProject();
    testState.route.tid = "71";
    showDraftComposer = true;
    await act(() => {
      deliverTaskList(testState.connection!.onControlMessage, [
        {
          ...persistedSnapshot(71, ""),
          draft_images: { images: [storedDraftImage], seq: 1 },
        },
      ]);
    });
    await renderManager();
    expect(manager!.draftView).toMatchObject({ remoteTid: 71, text: "" });
    expect(root.querySelector(".image-preview img")?.getAttribute("src")).toBe(
      "/_/api/draft-image?tid=71&id=image",
    );
    expect(root.querySelector<HTMLButtonElement>(".btn-send")?.disabled).toBe(
      false,
    );
  });

  it.each(["controlled", "ordinary"] as const)(
    "restores the %s composer and all previews after an attachment refusal",
    async (editor) => {
      const photos = [
        { id: "png", name: "a.png", media_type: "image/png" },
        { id: "heic", name: "IMG.HEIC", media_type: "image/jpeg" },
      ];
      const draft =
        editor === "controlled" ? await prepareEditableDraft() : undefined;
      const text = draft?.text ?? "Prompt with attachments";
      if (!draft) await seedOrdinaryTask(71, text);
      const connection = testState.connection!;
      const { uuid } = manager!.getByTid(71)!;
      await publishDraftImages(71, photos);

      await act(() => {
        if (draft) draft.onSubmit(photos);
        else expect(manager!.send(uuid, text, photos)).toBe(true);
      });
      const [seal] = sealRequests(connection);
      expect(seal).toMatchObject({
        text,
        image_ids: ["png", "heic"],
        composer: "",
      });
      expect(manager!.getByTid(71)?.pendingSeals).toMatchObject([
        { text, images: photos },
      ]);

      const reason = "The selected agent cannot accept the attached images";
      await act(() => {
        connection.onControlMessage?.({
          type: "task_write_result",
          tid: 71,
          correlation_id: requireWriteId(seal?.correlation_id),
          error: reason,
        });
      });
      const restored = await renderManager();
      expect(restored.getByTid(71)?.pendingSeals).toEqual([]);
      expect(restored.getByTid(71)?.serverDraftImages.images).toEqual(photos);
      expect(
        draft
          ? restored.draftView?.text
          : restored.ordinaryDraftStore.read(uuid),
      ).toBe(text);
      expect(testState.addToast).toHaveBeenCalledWith("error", reason);
      expect(sealRequests(connection)).toHaveLength(1);
    },
  );

  it("delivers a present draft after detachment without stealing navigation", async () => {
    const attached = await prepareEditableDraft();
    testState.route.workspace = "other";
    testState.route.project = "other-project";
    testState.route.tid = null;
    await renderManager();
    testState.connection!.requestHistory.mockClear();
    testState.navigate.mockClear();

    await act(() => {
      testState.uuid = "detached-send-nonce";
      attached.onSubmit([]);
    });

    expect(testState.connection!.requestHistory).toHaveBeenCalledTimes(1);
    expect(testState.connection!.requestHistory).toHaveBeenCalledWith(
      71,
      "",
      500,
      0,
    );
    await act(() => {
      replyWithEmptyHistory(testState.connection!, 71);
    });
    expect(testState.connection!.writeComposer).toHaveBeenLastCalledWith(
      expect.objectContaining({
        type: "seal_draft",
        tid: 71,
        text: "draft to delete",
        composer: "",
        image_ids: [],
      }),
    );
    expect(testState.navigate).not.toHaveBeenCalled();
  });

  it("opens a persisted editor while an unrelated composition is being deleted", async () => {
    await bootstrapProject();
    const initial = (await renderManager()).draftView;
    if (!initial || initial.kind !== "resolved") {
      throw new Error("Project root draft view did not resolve");
    }
    await act(() => {
      initial.onTextChange("transient A");
    });
    await waitForManagerCall(() => {
      expect(testState.connection!.createTask).toHaveBeenCalledWith(
        "source",
        "/source-project",
        "entry",
        "",
        undefined,
        "submission-uuid",
      );
    });
    await act(() => {
      initial.onTextChange("");
      testState.uuid = "persisted-b-uuid";
      testState.connection!.onControlMessage?.(
        taskCreatedMessage({
          tid: 82,
          workspace: "source",
          project_path: "/source-project",
        }) satisfies ControlMessage,
      );
      deliverTaskList(
        testState.connection!.onControlMessage,
        [persistedSnapshot(82)],
        true,
      );
    });

    testState.route.tid = "82";
    const openedBeforeDeletion = (await renderManager()).draftView;
    expect(openedBeforeDeletion).toMatchObject({ editorId: "task:82" });
    expect(openedBeforeDeletion?.text).toBe("persisted draft B");

    await act(() => {
      acknowledgeSubmission(81);
    });
    expect(testState.connection!.deleteTask).toHaveBeenCalledWith(81);
    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 81,
      } satisfies ControlMessage);
    });

    const opened = (await renderManager()).draftView;
    if (!opened || opened.kind !== "resolved") {
      throw new Error("Deferred persisted draft did not reattach");
    }
    expect(opened.remoteTid).toBe(82);
    expect(opened.text).toBe("persisted draft B");
  });

  describe("ordinary draft image uploads", () => {
    const tid = 901;
    const task = activeSnapshot(tid);
    const image = { id: "photo", name: "photo.png", media_type: "image/png" };
    const pending = {
      id: image.id,
      name: image.name,
      mediaType: image.media_type,
      dataURL: "data:image/png;base64,aQ==",
      file: new Blob(["i"], { type: image.media_type }),
    };
    const empty = { images: [], seq: 0 };
    const stored = { images: [image], seq: 1 };

    function publishedView() {
      return draftImageUploads.view(
        tid,
        manager!.getByTid(tid)!.serverDraftImages,
        new Set(),
      );
    }

    async function startUpload() {
      let finishUpload!: (result: DraftImageUploadResponse) => void;
      const response = new Promise<DraftImageUploadResponse>((resolve) => {
        finishUpload = resolve;
      });
      const upload = vi.fn<DraftImageUploader>(() => response);
      draftImageUploads = createDraftImageUploads(upload);
      await bootstrapProject();
      const connection = testState.connection!;
      await act(() => {
        deliverTaskList(connection.onControlMessage, [task]);
        draftImageUploads.start(tid, [pending]);
      });
      const [, , signal] = upload.mock.calls[0]!;
      expect(signal.aborted).toBe(false);
      expect(publishedView().pending).toEqual([pending]);
      return { connection, finishUpload, signal };
    }

    it("reconciles published draft image changes without reconciling unrelated task publications", async () => {
      const { connection } = await startUpload();
      const store = manager!.store;
      const unrelatedTid = tid + 1;
      const unrelated = activeSnapshot(unrelatedTid);
      await act(() => {
        connection.onControlMessage?.(taskUpdateFixture(unrelated));
      });
      expect(store.getByTid(unrelatedTid)).toBeDefined();
      await act(() => {
        draftImageUploads.remove(tid, image.id, empty);
      });
      expect(connection.removeDraftImages).not.toHaveBeenCalled();
      const reconcile = vi.spyOn(draftImageUploads, "reconcile");

      await act(() => {
        connection.onControlMessage?.(
          taskUpdateFixture({
            ...activeSnapshot(unrelatedTid),
            title: "Renamed task",
          }),
        );
      });
      expect(store.getByTid(unrelatedTid)?.title).toBe("Renamed task");
      expect(reconcile).not.toHaveBeenCalled();

      const previousImages = store.getByTid(tid)!.serverDraftImages;
      await act(() => {
        connection.onControlMessage?.({
          type: "draft_images_updated",
          tid,
          draft_images: stored,
        });
      });
      const publishedImages = store.getByTid(tid)!.serverDraftImages;
      expect(publishedImages).not.toBe(previousImages);
      expect(publishedImages).toEqual(stored);
      expect(connection.removeDraftImages).toHaveBeenCalledExactlyOnceWith(
        tid,
        [image.id],
      );
    });

    it("settles an upload and removal that make no catalog row change", async () => {
      const { connection, finishUpload } = await startUpload();
      await act(() => connection.onStatusChange?.("disconnected"));
      await act(() => {
        finishUpload({ image, seq: stored.seq });
      });
      expect(publishedView().pending).toEqual([pending]);

      await act(() => {
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(workspaceCatalog());
        connection.onControlMessage?.({
          type: "tasks_resume",
          catalog_epoch: "test-epoch",
          base_rev: 0,
          catalog_rev: 0,
          draft_images_seq: 2,
          tasks: [],
          deleted: [],
        });
      });
      expect(publishedView().pending).toEqual([]);
      expect(manager!.getByTid(tid)?.serverDraftImages).toEqual(empty);
    });

    it("keeps an in-flight upload pending through reconnect", async () => {
      const { connection, signal } = await startUpload();
      await act(() => connection.onStatusChange?.("disconnected"));
      expect(manager!.getByTid(tid)).toMatchObject({
        tid,
        detailsLoaded: false,
      });
      expect(signal.aborted).toBe(false);

      await act(() => {
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(workspaceCatalog());
        deliverTaskList(connection.onControlMessage, [task]);
      });
      expect(signal.aborted).toBe(false);
      expect(publishedView().pending).toEqual([pending]);
    });

    it.each(["task_deleted", "missing from reconnect snapshot"] as const)(
      "aborts and forgets an upload when its task is %s",
      async (retirement) => {
        const { connection, signal } = await startUpload();
        if (retirement === "task_deleted") {
          await act(() =>
            connection.onControlMessage?.({
              type: "task_deleted",
              catalog_rev: 1,
              tid,
            }),
          );
        } else {
          await act(() => connection.onStatusChange?.("disconnected"));
          expect(signal.aborted).toBe(false);
          await act(() => {
            connection.onStatusChange?.("connected");
            connection.onControlMessage?.(workspaceCatalog());
            deliverTaskList(connection.onControlMessage, [], false);
          });
          expect(signal.aborted).toBe(false);
          await act(() => {
            deliverTaskList(connection.onControlMessage, []);
          });
        }
        expect(manager!.getByTid(tid)).toBeUndefined();
        expect(signal.aborted).toBe(true);
        expect(draftImageUploads.view(tid, empty, new Set()).pending).toEqual(
          [],
        );
      },
    );

    it("requests removal of a cancelled upload once per connection without a mounted composer", async () => {
      const { connection } = await startUpload();
      const update = {
        type: "draft_images_updated",
        tid,
        draft_images: stored,
      } satisfies ControlMessage;
      await act(() => {
        draftImageUploads.remove(tid, image.id, empty);
      });
      expect(connection.removeDraftImages).not.toHaveBeenCalled();

      await act(() => connection.onControlMessage?.(update));
      expect(publishedView().persisted).toEqual([]);
      await act(() => connection.onControlMessage?.(update));
      expect(connection.removeDraftImages.mock.calls).toEqual([
        [tid, [image.id]],
      ]);

      await act(() => connection.onStatusChange?.("disconnected"));
      await act(() => {
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(workspaceCatalog());
        deliverTaskList(connection.onControlMessage, [
          { ...task, draft_images: stored },
        ]);
      });
      expect(connection.removeDraftImages.mock.calls).toEqual([
        [tid, [image.id]],
        [tid, [image.id]],
      ]);
      expect(publishedView().persisted).toEqual([]);
    });

    it("removes a cancelled upload once when its POST settles during reconnect", async () => {
      const { connection, finishUpload } = await startUpload();
      await act(() => {
        draftImageUploads.remove(tid, image.id, empty);
      });
      expect(connection.removeDraftImages).not.toHaveBeenCalled();

      await act(async () => {
        connection.onStatusChange?.("disconnected");
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(workspaceCatalog());
        deliverTaskList(connection.onControlMessage, [
          { ...task, draft_images: stored },
        ]);
        expect(connection.removeDraftImages).not.toHaveBeenCalled();

        // Resolve the POST before act flushes the replacement subscription.
        finishUpload({ image, seq: stored.seq });
        await Promise.resolve();
        expect(connection.removeDraftImages.mock.calls).toEqual([
          [tid, [image.id]],
        ]);
      });

      expect(connection.removeDraftImages.mock.calls).toEqual([
        [tid, [image.id]],
      ]);
      expect(publishedView().persisted).toEqual([]);
    });

    it("publishes live Send readiness, ending and images during history expansion", async () => {
      testState.route.tid = String(tid);
      const { connection, finishUpload } = await startUpload();
      const historyEvent = (seq: number) => {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            type: "item/started",
            item_id: `history-${seq}`,
            item_type: "user_message",
            content: [{ type: "text", text: `earlier message ${seq}` }],
          },
          seq,
          undefined,
          { base: null },
        );
      };
      await act(() => connection.onControlMessage?.(serverStatus(1)));
      await act(() => {
        connection.onControlMessage?.({
          type: "task_history_start",
          outline: [],
          tid,
          total: 1,
          window_start: 1,
          history_length: 2,
          user_before_window: true,
          epoch: "test-epoch",
          generation: 1,
        });
        historyEvent(2);
        connection.onControlMessage?.({ type: "task_history_end", tid });
      });
      await act(() => {
        manager!.loadMoreHistory(tid);
        connection.onControlMessage?.({
          type: "task_history_start",
          outline: [],
          tid,
          total: 2,
          window_start: 0,
          history_length: 2,
          user_before_window: false,
          epoch: "test-epoch",
          generation: 1,
        });
      });
      const uuid = manager!.getByTid(tid)!.uuid;
      await act(() => {
        manager!.ordinaryDraftStore.edit(uuid, "save during expansion");
        manager!.saveDraft(tid, "edit");
      });
      expect(manager!.getByTid(tid)?.composerSendBlock).toBeNull();
      await acknowledgeComposerSave(connection);
      expect(manager!.getByTid(tid)?.composerSendBlock).toBeNull();

      await act(() => {
        connection.onControlMessage?.(
          taskUpdateFixture({
            ...task,
            paused: true,
            action_refusals: {
              ...task.action_refusals,
              send: "Task is paused",
              archive: "Task is paused",
              overrides: "Task is paused",
            },
          }),
        );
      });
      expect(composer(manager!.getByTid(tid)!).composerSendBlock).toBe(
        "paused",
      );
      await act(() => {
        connection.onControlMessage?.(taskUpdateFixture(task));
      });
      expect(composer(manager!.getByTid(tid)!).composerSendBlock).toBeNull();

      await act(() => {
        connection.onControlMessage?.(
          taskUpdateFixture({ ...task, ending: true }),
        );
        connection.onControlMessage?.({
          type: "draft_images_updated",
          tid,
          draft_images: stored,
        });
      });
      expect(manager!.getByTid(tid)?.ending).toBe(true);
      expect(getLiveTaskForTest!(tid)?.serverDraftImages).toEqual(stored);
      expect(manager!.getByTid(tid)?.serverDraftImages).toEqual(stored);
      expect(publishedView()).toEqual({ persisted: [image], pending: [] });

      await act(() => {
        finishUpload({ image, seq: stored.seq });
      });
      expect(publishedView()).toEqual({ persisted: [image], pending: [] });

      const refusal = "The selected model does not accept images";
      const returned = { images: [image], seq: stored.seq + 2 };
      const queued = {
        id: "image-seal",
        text: "",
        images: [image],
        state: "queued" as const,
      };
      const draft = "save during expansion";
      const rev = manager!.getByTid(tid)!.draftRev;
      await act(() => {
        connection.onControlMessage?.({
          type: "draft_updated",
          tid,
          rev: rev + 1,
          op: "seal",
          text: draft,
          draft_images: { images: [], seq: stored.seq + 1 },
          outbox: [queued],
        });
      });
      expect(publishedView()).toEqual({ persisted: [], pending: [] });

      await act(() => {
        connection.onControlMessage?.(
          taskUpdateFixture({ ...task, image_input_unavailable: refusal }),
        );
        connection.onControlMessage?.({
          type: "draft_updated",
          tid,
          rev: rev + 2,
          op: "return",
          text: draft,
          prefix: "",
          draft_images: returned,
          outbox: [],
        });
      });
      expect(manager!.getByTid(tid)).toMatchObject({
        ending: false,
        imageInputUnavailable: refusal,
      });
      expect(composer(manager!.getByTid(tid)!).canCompose).toBe(true);
      expect(publishedView()).toEqual({ persisted: [image], pending: [] });
      await act(() => {
        expect(manager!.send(uuid, draft, [image])).toBe(false);
      });
      expect(sealRequests(connection)).toEqual([]);

      historyEvent(1);
      historyEvent(2);
      connection.onControlMessage?.({ type: "task_history_end", tid });
      await flushAnimationFrames();
      expect(publishedView()).toEqual({ persisted: [image], pending: [] });
    });
  });

  it("keeps the cleanup write pending until its correlated result", async () => {
    const manager = await renderManager();
    const connection = testState.connection!;
    const tid = 900;
    await act(() => {
      connection.onControlMessage?.(taskUpdateFixture(activeSnapshot(tid)));
      manager.requestDiskCleanup(tid);
      manager.requestDiskCleanup(tid);
    });

    expect(connection.requestDiskCleanup).toHaveBeenCalledTimes(1);
    expect(manager.getByTid(tid)?.diskCleanup).toEqual({ pending: true });
    const [, correlation_id] = connection.requestDiskCleanup.mock.calls[0]!;
    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid,
        correlation_id,
        error: "Task is busy",
      });
    });
    expect(manager.getByTid(tid)?.diskCleanup).toEqual({
      pending: false,
      error: "Task is busy",
    });
  });

  it("ignores stale disk replies and sends one queued refresh after the current reply", async () => {
    const manager = await renderManager();
    const connection = testState.connection!;
    const tid = 901;
    const reply = (correlation_id: string, usage = diskUsageView) =>
      act(() =>
        connection.onControlMessage?.({
          type: "task_disk_usage",
          tid,
          correlation_id,
          usage,
          error: null,
        }),
      );
    await act(() => {
      connection.onControlMessage?.(taskUpdateFixture(activeSnapshot(tid)));
      manager.requestDiskUsage(tid);
      manager.requestDiskUsage(tid);
      manager.requestDiskUsage(tid);
    });

    expect(connection.requestDiskUsage).toHaveBeenCalledTimes(1);
    const [, first] = connection.requestDiskUsage.mock.calls[0]!;
    expect(manager.getByTid(tid)?.diskUsage).toMatchObject({
      requestId: first,
      pending: true,
      queued: true,
    });
    await reply("stale");
    expect(connection.requestDiskUsage).toHaveBeenCalledTimes(1);
    expect(manager.getByTid(tid)?.diskUsage?.view).toBeUndefined();

    await reply(first);
    expect(connection.requestDiskUsage).toHaveBeenCalledTimes(2);
    const [, second] = connection.requestDiskUsage.mock.calls[1]!;
    expect(second).not.toBe(first);
    expect(manager.getByTid(tid)?.diskUsage).toMatchObject({
      requestId: second,
      pending: true,
      queued: false,
      view: diskUsageView,
    });
    const updated = {
      ...diskUsageView,
      measured_at: diskUsageView.measured_at + 1,
    };
    await reply(second, updated);
    await reply(first);
    expect(manager.getByTid(tid)?.diskUsage).toMatchObject({
      pending: false,
      view: updated,
    });
    expect(connection.requestDiskUsage).toHaveBeenCalledTimes(2);
  });

  it("requests panel settings only after an import preview is promoted", async () => {
    const manager = await renderManager();
    const connection = testState.connection!;
    const tid = 901;
    const task = { ...activeSnapshot(tid), alive: false, isProcessing: false };
    await act(() => {
      connection.onControlMessage?.(
        taskUpdateFixture({
          ...task,
          status: "importable",
          import_workspaces: ["source"],
        }),
      );
      manager.requestTaskSettings(tid);
    });
    expect(connection.requestTaskSettings).not.toHaveBeenCalled();
    expect(connection.requestTaskPrompts).not.toHaveBeenCalled();

    await act(() => {
      connection.onControlMessage?.(
        taskUpdateFixture({ ...task, status: "completed" }),
      );
      manager.requestTaskSettings(tid);
    });
    expect(connection.requestTaskSettings).toHaveBeenCalledExactlyOnceWith(tid);
    expect(connection.requestTaskPrompts).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
    );
  });

  const defaults = {
    model_class: "large",
    model: "old-model",
    effort: "medium",
    supports_effort: true,
    read_only: false,
    allow_native_subagents: false,
    status_file: false,
    native_subagents_permitted: false,
    unsandboxed_command_execution: "ask",
    isolate_filesystem: true,
    isolate_processes: true,
    isolate_environment: true,
    allow_privileged_overrides: false,
    prompt_template: "",
    system_prompt_template: null,
  };

  it.each(["task type", "project catalog"] as const)(
    "drops a launched draft's cached preview when its %s changes before the existing panel opens",
    async (input) => {
      const draft = await prepareEditableDraft();
      const connection = testState.connection!;
      const tid = 71;
      const snapshot = persistedSnapshot(tid, draft.text);
      const prompts = {
        type: "task_prompts",
        tid,
        first_message: { outcome: "none" },
        first_message_template: "",
        system_prompt: { outcome: "rendered", text: "Stale draft preview" },
        system_prompt_template: "Old source",
      } as const;
      await act(() => {
        connection.onControlMessage?.(taskUpdateFixture(snapshot));
        draft.requestPrompts();
        connection.onControlMessage?.(prompts);
      });
      expect(connection.requestTaskPrompts).toHaveBeenCalledWith(
        tid,
        draft.text,
      );
      expect((await renderManager()).draftView).toMatchObject({ prompts });

      const launched = {
        ...snapshot,
        alive: true,
        isProcessing: true,
        status: "active",
      } as const;
      await act(() => {
        draft.onSubmit([]);
        connection.onControlMessage?.(taskUpdateFixture(launched));
      });
      const before = await renderManager();
      expect(before.getByTid(tid)?.status).toBe("active");
      expect(before.taskSettings.has(tid)).toBe(false);
      expect(before.taskPrompts[tid]).toEqual(prompts);

      await act(() => {
        connection.onControlMessage?.(
          input === "task type"
            ? taskUpdateFixture({ ...launched, task_type: "other" })
            : {
                type: "project_task_types_list",
                workspace: "source",
                project_path: "/source-project",
                entry_points: [],
                type_info: [],
              },
        );
      });
      const freshDefaults = {
        ...defaults,
        system_prompt_template: "New source",
      };
      await act(() => {
        before.requestTaskSettings(tid);
        connection.onControlMessage?.({
          type: "task_settings",
          tid,
          agent_name: snapshot.agent_name,
          task_type: input === "task type" ? "other" : snapshot.task_type,
          task_types: { options: [] },
          defaults: freshDefaults,
          overrides: {},
        });
      });
      const opened = await renderManager();
      expect(connection.requestTaskSettings).toHaveBeenCalledExactlyOnceWith(
        tid,
      );
      expect(opened.taskSettings.get(tid)?.defaults?.values).toEqual(
        freshDefaults,
      );
      const html = renderToString(
        h(TaskSettingsForm, {
          mode: "existing",
          alive: true,
          defaults: opened.taskSettings.get(tid)!.defaults!.values,
          agent: agentInfoEntry({
            name: "agent",
            driver: "claude",
            supports_steering: true,
            availability: "available" as const,
          }),
          prompts: opened.taskPrompts[tid],
          overrides: opened.taskSettings.get(tid)!.edit.desiredOverrides,
          errors: [],
          onOverridesChange: vi.fn(),
        }),
      );
      expect(html).toContain("New source");
      expect(html).not.toContain("Stale draft preview");
    },
  );

  it.each([
    { task_type: "other" },
    { entry_point: "other" },
    { agent_name: "other" },
    { workspace: "other" },
    { project_path: "/other" },
    null,
  ])(
    "invalidates cached panel settings and prompts when %j changes",
    async (change) => {
      await renderManager();
      const connection = testState.connection!;
      const tid = 901;
      const typeChoice = { options: ["before", "another"] };
      const snapshot = {
        ...activeSnapshot(tid),
        task_type: "before",
        entry_point: "before",
        agent_name: "before",
        overrides: { effort: "high" },
      };
      const prompts = {
        type: "task_prompts",
        tid,
        first_message: { outcome: "none" },
        system_prompt: { outcome: "none" },
        first_message_template: "",
        system_prompt_template: null,
      } as const;
      await act(() => {
        connection.onControlMessage?.(taskUpdateFixture(snapshot));
        connection.onControlMessage?.({
          type: "task_settings",
          tid,
          agent_name: snapshot.agent_name,
          task_type: snapshot.task_type,
          task_types: typeChoice,
          defaults,
          overrides: snapshot.overrides,
        });
        connection.onControlMessage?.(prompts);
      });
      const populated = await renderManager();
      expect(populated.taskSettings.get(tid)?.defaults?.values).toEqual(
        defaults,
      );
      expect(populated.taskPrompts[tid]).toEqual(prompts);

      await act(() => {
        connection.onControlMessage?.(
          change === null
            ? {
                type: "project_task_types_list",
                workspace: "source",
                project_path: snapshot.project_path,
                entry_points: [],
                type_info: [],
              }
            : taskUpdateFixture({ ...snapshot, ...change }),
        );
      });
      const invalidated = await renderManager();
      expect(invalidated.taskSettings.get(tid)?.defaults).toBeUndefined();
      expect(invalidated.taskSettings.get(tid)?.loadingIdentity).toBe(
        change && "task_type" in change
          ? "taskType"
          : change && "agent_name" in change
            ? "agent"
            : undefined,
      );
      expect(invalidated.taskSettings.get(tid)?.edit.desiredOverrides).toEqual(
        snapshot.overrides,
      );
      expect(invalidated.taskPrompts[tid]).toBeUndefined();

      if (change === null || "task_type" in change) {
        expect(invalidated.taskSettings.get(tid)?.typeChoice).toEqual(
          change === null
            ? undefined
            : { ...typeChoice, taskType: snapshot.task_type },
        );
      }

      const freshDefaults = { ...defaults, model: "new-model" };
      const currentAgent =
        change && "agent_name" in change
          ? change.agent_name!
          : snapshot.agent_name;
      const currentType =
        change && "task_type" in change
          ? change.task_type!
          : snapshot.task_type;
      expect(invalidated.taskSettings.get(tid)?.edit.observedTaskType).toBe(
        currentType,
      );
      const refreshedChoice = { options: [currentType, "another"] };
      await act(() => {
        connection.onControlMessage?.({
          type: "task_settings",
          tid,
          agent_name: currentAgent,
          task_type: currentType,
          task_types: refreshedChoice,
          defaults: freshDefaults,
          overrides: snapshot.overrides,
        });
      });
      if (
        currentAgent !== snapshot.agent_name ||
        currentType !== snapshot.task_type
      ) {
        await act(() => {
          connection.onControlMessage?.({
            type: "task_settings",
            tid,
            agent_name: snapshot.agent_name,
            task_type: snapshot.task_type,
            task_types: { options: [] },
            defaults,
            overrides: {},
          });
        });
      }
      const refreshed = (await renderManager()).taskSettings.get(tid)!;
      expect(refreshed.defaults).toEqual({
        agentName: currentAgent,
        taskType: currentType,
        values: freshDefaults,
      });
      expect(refreshed.typeChoice).toEqual({
        ...refreshedChoice,
        taskType: currentType,
      });
      expect(refreshed.loadingIdentity).toBeUndefined();
      expect(refreshed.edit.observedOverrides).toEqual(snapshot.overrides);
    },
  );

  it("correlates type writes and restores the observed type after rejection", async () => {
    const manager = await renderManager();
    const connection = testState.connection!;
    const tid = 901;
    const task = { ...persistedSnapshot(tid), status: "completed" } as const;
    await act(() => {
      connection.onControlMessage?.(taskUpdateFixture(task));
      connection.onControlMessage?.({
        type: "task_settings",
        tid,
        agent_name: "agent",
        task_type: "blank",
        task_types: { options: ["blank", "write_mode"] },
        defaults,
        overrides: {},
      });
    });
    await act(() => {
      manager.onExistingTaskTypeChange(tid, "write_mode");
    });
    expect(connection.setTaskType).toHaveBeenCalledExactlyOnceWith(
      tid,
      "write_mode",
      expect.any(String) as unknown,
    );
    const correlation_id = connection.setTaskType.mock.lastCall![2];
    expect(correlation_id).not.toBe("");
    expect(
      (await renderManager()).taskSettings.get(tid)?.edit.desiredTaskType,
    ).toBe("write_mode");

    const error = "End the task to change type";
    await act(() =>
      connection.onControlMessage?.({
        type: "task_write_result",
        tid,
        correlation_id,
        error,
        error_field: "task_type",
      }),
    );
    expect((await renderManager()).taskSettings.get(tid)?.edit).toMatchObject({
      desiredTaskType: "blank",
      error: { field: "task_type", message: error },
    });

    await act(() => {
      manager.onExistingTaskTypeChange(tid, "write_mode");
    });
    expect(connection.setTaskType).toHaveBeenCalledTimes(2);
    expect(connection.setTaskType.mock.lastCall![2]).not.toBe(correlation_id);
  });

  it("routes panel title results to the global error or the save callback", async () => {
    const manager = await renderManager();
    const connection = testState.connection!;
    const onResult = vi.fn();
    const tid = 901;
    await act(() => {
      manager.setTaskTitle(tid, "Invalid title", onResult);
      manager.setTaskTitle(tid, "Second editor title", onResult);
    });
    expect(connection.setTaskTitle).toHaveBeenCalledTimes(1);
    expect((await renderManager()).pendingTitleSaves.has(tid)).toBe(true);
    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid,
        correlation_id: connection.setTaskTitle.mock.calls[0]![2] as string,
        error: "Rejected title",
      });
    });
    expect(onResult).toHaveBeenCalledExactlyOnceWith(false);
    expect((await renderManager()).pendingTitleSaves.has(tid)).toBe(false);
    expect((await renderManager()).serverError).toEqual({
      message: "Rejected title",
      tid,
    });
    await act(() => {
      manager.setTaskTitle(tid, "\ufeffTitle", onResult);
      connection.onControlMessage?.({
        type: "task_write_result",
        tid,
        correlation_id: connection.setTaskTitle.mock.calls[1]![2] as string,
      });
    });
    expect(onResult.mock.calls).toEqual([[false], [true]]);
    expect((await renderManager()).pendingTitleSaves.has(tid)).toBe(false);
  });

  it.each([false, true])(
    "shows background create validation inline with queued Send=%s",
    async (queued) => {
      const correlationId = await prepareCreatingDraft();
      if (queued) {
        const draft = (await renderManager()).draftView as DraftViewSnapshot;
        await act(() => {
          draft.onSubmit([]);
        });
      }
      const reason = "The entry point was removed";
      const connection = testState.connection!;
      await act(() => {
        connection.onControlMessage?.({
          type: "task_write_result",
          tid: -1,
          correlation_id: correlationId,
          error: reason,
        });
      });
      const result = await renderManager();
      expect(result.draftView).toMatchObject({
        text: "editing create before acknowledgement",
        errors: [{ message: reason }],
        disabled: false,
      });
      expect(result.serverError).toBeNull();
      expect(sealRequests(connection)).toEqual([]);
    },
  );

  it.each([
    {
      scenario: "rolls back a draft entry re-default refusal beside the picker",
      picker: "entry",
      error: "No allowed default agent",
      wire: { error_field: "agent" },
    },
    {
      scenario: "rolls back a draft agent refusal beside the picker",
      picker: "agent",
      error: "This task cannot use agent 'alternate'",
      wire: {},
    },
  ] as const)("$scenario", async ({ picker, error, wire }) => {
    await prepareEditableDraft();
    const connection = testState.connection!;
    const entry = {
      name: "entry",
      task_type: "blank",
      default_agent: "agent",
      allowed_agents: ["agent", "alternate"],
      description: "",
      model_class: "",
      read_only: false,
    };
    await act(() => {
      connection.onControlMessage?.({
        type: "project_task_types_list",
        workspace: "source",
        project_path: "/source-project",
        entry_points: [
          entry,
          { ...entry, name: "other", default_agent: "alternate" },
        ],
        type_info: [{ name: "blank", allowed_agents: entry.allowed_agents }],
      });
      connection.onControlMessage?.({
        type: "agents_list",
        agents: [
          agentInfoEntry({
            name: "agent",
            driver: "claude",
            supports_steering: true,
            availability: "available" as const,
          }),
          agentInfoEntry({
            name: "alternate",
            driver: "claude",
            supports_steering: true,
            availability: "available" as const,
          }),
        ],
        default_agent: "agent",
      });
    });
    showDraftComposer = true;
    await renderManager();

    const selectedEntry = () =>
      root.querySelector(".task-type-picker .selected .task-type-name")
        ?.textContent;
    const agentPicker = () =>
      root.querySelector<HTMLSelectElement>("select.agent-picker")!;
    const pickerSelector =
      picker === "entry" ? ".task-type-picker" : "select.agent-picker";
    const selection =
      picker === "entry" ? selectedEntry : () => agentPicker().value;
    expect(selection()).toBe(picker === "entry" ? "entry" : "agent");
    await act(() => {
      if (picker === "entry") {
        const other = [
          ...root.querySelectorAll<HTMLButtonElement>(".task-type-row"),
        ].find(
          (button) =>
            button.querySelector(".task-type-name")?.textContent === "other",
        )!;
        expect(other.disabled).toBe(false);
        other.click();
      } else {
        const select = agentPicker();
        expect(select.disabled).toBe(false);
        select.value = "alternate";
        select.dispatchEvent(new Event("change", { bubbles: true }));
      }
    });
    expect(selection()).toBe(picker === "entry" ? "other" : "alternate");
    const write = connection.setDraftSelection;
    expect(write).toHaveBeenCalledExactlyOnceWith(
      71,
      picker === "entry"
        ? expect.objectContaining({ entryPoint: "other" })
        : expect.objectContaining({ agent: "alternate" }),
      fieldWriteId(),
    );
    const correlation_id = requireWriteId(write.mock.lastCall![2]);
    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid: 71,
        correlation_id,
        error,
        ...wire,
      });
    });

    expect(selection()).toBe(picker === "entry" ? "entry" : "agent");
    expect.soft(manager!.serverError).toBeNull();
    expect(
      root.querySelector(`${pickerSelector} + [role="alert"]`)?.textContent,
    ).toBe(error);
  });

  it.each([
    { scenario: "while it is adopted", reconnect: false },
    { scenario: "after it is re-adopted on reconnect", reconnect: true },
  ])(
    "requests history when a peer starts a pristine draft $scenario",
    async ({ reconnect }) => {
      const draft = persistedSnapshot(71);
      testState.route.tid = "71";
      await bootstrapProject();
      const connection = testState.connection!;
      await act(() => {
        deliverTaskList(connection.onControlMessage, [draft]);
      });
      expect((await renderManager()).draftView?.text).toBe(draft.draft);
      expect(connection.requestHistory).not.toHaveBeenCalled();

      if (reconnect) {
        await act(() => connection.onStatusChange?.("disconnected"));
        await act(() => {
          connection.onStatusChange?.("connected");
          connection.onControlMessage?.(serverStatus());
        });
        await bootstrapProject();
        await act(() => {
          deliverTaskList(connection.onControlMessage, [draft]);
        });
        expect((await renderManager()).draftView?.text).toBe(draft.draft);
        expect(connection.requestHistory).not.toHaveBeenCalled();
      }

      await act(() => {
        connection.onControlMessage?.(
          taskUpdateFixture({ ...activeSnapshot(71), draft: "" }),
        );
      });
      expect((await renderManager()).draftView).toBeNull();
      expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
        71,
        "",
        500,
        0,
      );
    },
  );

  it("settles settings refusals inline independent of global keyed errors", async () => {
    const draft = await prepareEditableDraft();
    const connection = testState.connection!;
    await act(() => {
      draft.onTitleChange("Invalid title");
    });
    const writeId = connection.setTaskTitle.mock.calls[0]![2] as string;
    await act(() => {
      connection.onControlMessage?.({
        type: "error",
        tid: 71,
        message: "Other task error",
      });
    });
    const beforeReceipt = await renderManager();
    expect(beforeReceipt.serverError).toEqual({
      message: "Other task error",
      tid: 71,
    });
    expect(beforeReceipt.draftView).toMatchObject({
      title: "Invalid title",
      errors: [],
    });
    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid: 71,
        correlation_id: writeId,
        error: "Title refused",
      });
    });
    expect((await renderManager()).draftView).toMatchObject({
      title: "Invalid title",
      errors: [{ message: "Title refused", field: "title" }],
    });
  });

  it("settles a settings write the capability gate refuses as an error", async () => {
    const draft = await prepareEditableDraft();
    const connection = testState.connection!;
    await act(() => {
      draft.onAgentChange("other");
    });
    expect((await renderManager()).draftView).toMatchObject({ errors: [] });
    const writeId = requireWriteId(
      connection.setDraftSelection.mock.lastCall![2],
    );
    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid: 71,
        correlation_id: writeId,
        error: "This agent does not support task settings",
      });
    });
    expect((await renderManager()).draftView).toMatchObject({
      errors: [{ message: "This agent does not support task settings" }],
    });
  });

  it("rejects a task write receipt with no registered owner", async () => {
    await renderManager();
    await act(() => {
      expect(() => {
        testState.connection!.onControlMessage?.({
          type: "task_write_result",
          tid: 901,
          correlation_id: "unknown-write",
        });
      }).toThrow("Unknown task write result: unknown-write");
    });
  });

  it("publishes only progress and reuses the batch after the first replay row", async () => {
    const projection = await prepareSealedTask();
    const connection = testState.connection!;
    testState.hidden = false;

    const copiedEntries = new Map<number, number>();
    const orderedState = (task: TaskState) =>
      JSON.stringify(task, (_, value: unknown) =>
        value instanceof Map ? [...value] : value,
      );

    testState.route.tid = "71";
    connection.requestHistory.mockReturnValue(true);
    connection.onControlMessage?.(serverStatus());
    await flushAnimationFrames();

    for (const count of [100, 1_000]) {
      if (count !== 100) {
        connection.onControlMessage?.({
          type: "task_reload",
          tid: 71,
          reason: "exit",
        });
        await flushAnimationFrames();
      }
      expect(manager!.getByTid(71)?.historyRequests).toEqual(["replace"]);
      const events = generatedEvents(count, projection.agentName);
      connection.onControlMessage?.({
        type: "task_history_start",
        outline: [],
        tid: 71,
        total: count,
        window_start: 0,
        history_length: count,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
      await flushAnimationFrames();
      const start = manager!.getByTid(71)!;
      expect(start).toMatchObject({
        historyLoaded: false,
        historyReceived: 0,
        ...projection,
      });
      const { event, seq, ts, refs } = events[0]!;
      deliverFixtureEvent(connection.onTaskMessage, 71, event, seq, ts, refs);
      await flushAnimationFrames();
      const firstPublication = manager!.getByTid(71)!;
      expect(firstPublication.historyReceived).toBe(1);
      expect(firstPublication.messages.length).toBeGreaterThan(0);
      manager!.store.forEachTask((task) => deepFreeze(task));

      const object = vi.spyOn(WriteBatch.prototype, "object");
      const close = vi.spyOn(WriteBatch.prototype, "close");
      try {
        for (let offset = 1; offset < count; offset += 20) {
          const before = manager!.store.version;
          const chunk = events.slice(offset, offset + 20);
          for (const { event, seq, ts, refs } of chunk) {
            deliverFixtureEvent(
              connection.onTaskMessage,
              71,
              event,
              seq,
              ts,
              refs,
            );
          }
          expect(manager!.store.version).toBe(before);
          await flushAnimationFrames();

          const progress = manager!.getByTid(71)!;
          expect(progress).toEqual({
            ...firstPublication,
            historyReceived: offset + chunk.length,
            publishedReplay: {
              canCompose: true,
              composerSendBlock: taskComposerSendBlock(firstPublication),
              draftIndicatorPresent: false,
              suggestionSendAllowed: !start.everLoaded,
            },
          });
          expect(progress.messages).toBe(firstPublication.messages);
          expect(progress.blocks).toBe(firstPublication.blocks);
          expect(progress.itemIdMap).toBe(firstPublication.itemIdMap);
          expect(close).not.toHaveBeenCalled();
          manager!.store.forEachTask((task) => deepFreeze(task));
        }

        const batches = new Set(object.mock.contexts as WriteBatch[]);
        expect(batches.size).toBe(1);
        const [batch] = batches;
        copiedEntries.set(count, batch!.copiedEntries);
        connection.onControlMessage?.({ type: "task_history_end", tid: 71 });
        await flushAnimationFrames();
        expect(close).toHaveBeenCalledOnce();
        expect(close.mock.contexts[0]).toBe(batch);
      } finally {
        object.mockRestore();
        close.mockRestore();
      }

      const reduced = events.reduce(reduceEvent, start);
      const expected: TaskState = {
        ...reduced,
        historyCheckpoint: reduced.pendingCheckpoint,
        pendingCheckpoint: undefined,
        historyLoaded: true,
        everLoaded: true,
        historyTotal: undefined,
        historyReceived: undefined,
        preReloadDrafts: undefined,
        historyRequests: [],
        historyReplyStarted: false,
        historyReloadCycle: undefined,
        recoveredDrafts: [],
        sessionStatus: reduced.isProcessing ? reduced.sessionStatus : null,
      };
      const final = manager!.getByTid(71)!;
      expect(final).toMatchObject(projection);
      expect(JSON.parse(orderedState(final))).toEqual(
        JSON.parse(orderedState(expected)),
      );
    }

    expect(copiedEntries.get(1_000)).toBeLessThanOrEqual(
      12 * Math.max(copiedEntries.get(100)!, 100),
    );
  });

  describe("protocol mismatch reload", () => {
    const reloadKey = "cydo.protocolReload.v1";
    const localBuild = "page-build";
    const serverBuild = "disk-build";
    let script: HTMLScriptElement;
    const reload = testState.reload;

    beforeEach(() => {
      testState.autoConnect = false;
      script = document.createElement("script");
      script.type = "module";
      script.src = `/_/assets/index-${localBuild}.js`;
      document.head.append(script);
      reload.mockReset();
      sessionStorage.removeItem(reloadKey);
    });

    afterEach(() => {
      reload.mockReset();
      script.remove();
      sessionStorage.removeItem(reloadKey);
    });

    it("offers manual reload after an automatic reload for the same build pair", async () => {
      sessionStorage.setItem(
        reloadKey,
        JSON.stringify({ from: localBuild, to: serverBuild }),
      );
      await renderManager();

      await act(() => testState.connection!.onProtocolMismatch?.(serverBuild));

      expect(reload).not.toHaveBeenCalled();
      expect(manager!.localNotices.protocol_mismatch).toMatchObject({
        level: "alert",
        action_kind: "reload",
      });
    });

    it("allows an automatic reload when the target build changes", async () => {
      sessionStorage.setItem(
        reloadKey,
        JSON.stringify({ from: localBuild, to: "previous-disk-build" }),
      );
      await renderManager();

      await act(() => testState.connection!.onProtocolMismatch?.(serverBuild));

      expect(reload).toHaveBeenCalledOnce();
      expect(JSON.parse(sessionStorage.getItem(reloadKey)!)).toEqual({
        from: localBuild,
        to: serverBuild,
      });
    });
  });

  it("reconciles a detached current acknowledgement with its latest form before generic focus resumes", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.({
        type: "project_task_types_list",
        workspace: "source",
        project_path: "/source-project",
        entry_points: [
          {
            name: "entry",
            task_type: "blank",
            default_agent: "agent",
            allowed_agents: ["agent", "alternate", "replacement-agent"],
            description: "",
            model_class: "",
            read_only: false,
          },
          {
            name: "latest-entry",
            task_type: "latest-blank",
            default_agent: "agent",
            allowed_agents: ["agent", "alternate", "replacement-agent"],
            description: "",
            model_class: "",
            read_only: false,
          },
        ],
        type_info: [],
      } satisfies ControlMessage);
    });

    const sourceDraft = (await renderManager()).draftView;
    if (!sourceDraft || sourceDraft.kind !== "resolved") {
      throw new Error("Source draft did not resolve");
    }

    await act(() => {
      sourceDraft.onTextChange("initial text");
      vi.advanceTimersByTime(16);
    });
    expect(connection.createTask).toHaveBeenCalledWith(
      "source",
      "/source-project",
      "entry",
      "",
      undefined,
      sourceDraft.editorId.slice("composition:".length),
    );

    await act(() => {
      sourceDraft.onTextChange("latest detached text");
      sourceDraft.onEntryPointChange("latest-entry");
      sourceDraft.onAgentChange("latest-agent");
    });

    testState.route.workspace = "other";
    testState.route.project = "other-project";
    testState.route.tid = null;
    await renderManager();
    connection.setEntryPoint.mockClear();
    connection.setAgentName.mockClear();
    connection.writeComposer.mockClear();
    connection.requestHistory.mockClear();
    testState.navigate.mockClear();

    const tid = 951;
    await act(() => {
      connection.onControlMessage?.(
        taskCreatedMessage({
          agent_name: "agent",
          tid,
          workspace: "source",
          project_path: "/source-project",
          correlation_id: sourceDraft.editorId.slice("composition:".length),
        }) satisfies ControlMessage,
      );
    });

    expect(testState.navigate).not.toHaveBeenCalled();
    expect(connection.requestHistory).not.toHaveBeenCalled();
    expect(connection.setDraftSelection).not.toHaveBeenCalled();
    expect(connection.writeComposer).not.toHaveBeenCalled();
    const acknowledged = await renderManager();
    expect(acknowledged.getByTid(tid)).toMatchObject({
      tid,
      status: "pending",
      title: "latest detached text",
      detailsLoaded: false,
      taskType: undefined,
    });
    expect(acknowledged.getByTid(tid)?.serverDraft).toBeUndefined();
    expect(
      [...publishedTasks(acknowledged.store).values()].filter(
        (task) => task.tid === tid,
      ),
    ).toHaveLength(1);

    await act(() => {
      connection.onControlMessage?.({
        type: "focus_hint",
        from_tid: 0,
        to_tid: tid,
      } satisfies ControlMessage);
    });
    expect(testState.navigate).not.toHaveBeenCalled();

    await act(() => {
      connection.onControlMessage?.(
        taskUpdateFixture(activeSnapshot(tid)) satisfies ControlMessage,
      );
    });
    expect(connection.writeComposer).toHaveBeenCalledTimes(1);
    expect(connection.writeComposer).toHaveBeenCalledWith(
      expect.objectContaining({
        type: "set_draft",
        tid: tid,
        content: "latest detached text",
        trigger: "controlled_edit",
        correlation_id: expect.any(String) as unknown,
      }),
    );
    expect((await renderManager()).getByTid(tid)).toMatchObject({
      tid,
      status: "active",
      alive: true,
      isProcessing: true,
    });

    await act(() => {
      connection.onControlMessage?.({
        type: "focus_hint",
        from_tid: 0,
        to_tid: tid,
      } satisfies ControlMessage);
    });
    expect(testState.navigate).toHaveBeenCalledTimes(1);
    expect(testState.navigate).toHaveBeenCalledWith("/source/project/task/951");
  });

  it("abandons expected focus on reset before an ordinary reused task ID arrives", async () => {
    await prepareCreatingDraft();
    const connection = testState.connection!;
    const tid = 952;
    await act(() => {
      connection.onControlMessage?.(
        taskCreatedMessage({
          agent_name: "agent",
          tid,
          workspace: "source",
          project_path: "/source-project",
          correlation_id: "submission-uuid",
        }) satisfies ControlMessage,
      );
    });

    testState.navigateBrowser("/source/project");
    await act(() => {
      connection.onStatusChange?.("disconnected");
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(
        tasksListFixture([activeSnapshot(tid)], true) satisfies ControlMessage,
      );
    });

    const fresh = await renderManager();
    expect(fresh.getByTid(tid)).toMatchObject({
      tid,
      status: "active",
      alive: true,
      isProcessing: true,
    });
    testState.navigate.mockClear();

    await act(() => {
      connection.onControlMessage?.({
        type: "focus_hint",
        from_tid: 0,
        to_tid: tid,
      } satisfies ControlMessage);
    });

    expect(testState.navigate).toHaveBeenCalledTimes(1);
    expect(testState.navigate).toHaveBeenCalledWith("/source/project/task/952");
  });

  it("materializes an unknown create correlation exactly once as an ordinary task", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    const tid = 953;

    await act(() => {
      connection.onControlMessage?.(
        taskCreatedMessage({
          agent_name: "agent",
          tid,
          workspace: "source",
          project_path: "/source-project",
          correlation_id: "unknown-correlation",
        }) satisfies ControlMessage,
      );
    });

    const snapshot = await renderManager();
    expect(snapshot.getByTid(tid)).toMatchObject({
      tid,
      status: "pending",
      workspace: "source",
      projectPath: "/source-project",
    });
    expect(
      [...publishedTasks(snapshot.store).values()].filter(
        (task) => task.tid === tid,
      ),
    ).toHaveLength(1);
    expect(connection.deleteTask).not.toHaveBeenCalled();
  });

  it("keeps an MCP action disabled when Task details is reopened and shows its error until the next snapshot", async () => {
    const tid = 42;
    const { connection } = await seedOrdinaryTask(tid);
    const snapshot: McpStatusSnapshot = {
      live: true,
      observed_at: 1,
      servers: [
        { name: "fixture", state: "connected", native_status: "connected" },
      ],
      source: {},
    };
    const publish = (observed_at: number) =>
      connection.onControlMessage?.({
        type: "task_mcp_status",
        tid,
        snapshot: { ...snapshot, observed_at },
      });
    let open = true;
    function Details({ manager }: { manager: TaskManager }) {
      const task = useTidProjection(tid, sessionChrome, manager.store)!;
      return open
        ? h(McpServerList, {
            servers: [],
            snapshot: task.mcpStatus,
            controls: {
              rowWrites: task.mcpRowWrites,
              refreshRefusal: "The owning session is not running",
              reconnect: (server: string) => manager.mcpReconnect(tid, server),
            },
          })
        : null;
    }
    const row = () => {
      const element = root.querySelector("li");
      expect(element?.textContent).toContain("fixture");
      return element!;
    };
    const reconnect = () => {
      const button = row().querySelector("button");
      expect(button?.textContent).toBe("Reconnect");
      return button!;
    };
    renderOrdinaryComposer = (manager) => h(Details, { manager });
    await act(() => publish(1));
    await renderManager();
    expect(reconnect().disabled).toBe(false);
    await act(() => {
      reconnect().click();
    });
    const id = requireWriteId(connection.mcpReconnect.mock.lastCall?.[2]);
    expect(reconnect().disabled).toBe(true);

    open = false;
    await renderManager();
    expect(root.querySelector("li")).toBeNull();
    await act(() => publish(2));
    open = true;
    await renderManager();
    expect(reconnect().disabled).toBe(true);

    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid,
        correlation_id: id,
        error: "Reconnect refused",
      });
    });
    expect(reconnect().disabled).toBe(false);
    expect(row().textContent).toContain("Reconnect refused");
    await act(() => publish(3));
    expect(row().textContent).not.toContain("Reconnect refused");
  });

  it("clears a detached MCP refusal when history reattaches and keeps pending writes", async () => {
    const tid = 42;
    testState.route.tid = String(tid);
    await bootstrapProject();
    const { connection } = await seedOrdinaryTask(tid);
    expect(connection.requestHistory).toHaveBeenCalledTimes(1);
    const state = {
      type: "task_state",
      tid,
      status_file: null,
      mcp_status: {
        live: true,
        observed_at: 1,
        servers: [
          { name: "fixture", state: "connected", native_status: "connected" },
          { name: "other", state: "connected", native_status: "connected" },
        ],
        source: {},
      },
      session_status: null,
      session_status_ts: null,
      turn_working_ts: null,
      ask_user_question: null,
      permission_prompt: null,
      agent_dialog: null,
      history_operations: null,
      permission_mode: null,
    } satisfies Extract<ControlMessage, { type: "task_state" }>;
    await act(() => {
      replyWithEmptyHistory(connection, tid, state);
      void manager!.mcpReconnect(tid, "fixture");
      void manager!.mcpReconnect(tid, "other");
    });
    const [refused, pending] = connection.mcpReconnect.mock.calls;
    const refusalId = requireWriteId(refused?.[2]);
    const pendingId = requireWriteId(pending?.[2]);

    testState.route.tid = null;
    await renderManager();
    await act(() => {
      manager!.retainHistory(new Set());
    });
    expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(tid);

    const refreshed = { ...state.mcp_status, observed_at: 2 };
    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid,
        correlation_id: refusalId,
        error: "Reconnect refused",
      });
      connection.onControlMessage?.({
        type: "task_mcp_status",
        tid,
        snapshot: refreshed,
      });
    });
    const detached = manager!.getByTid(tid)!;
    expect(detached.mcpStatus).toBeNull();
    expect(detached.mcpRowWrites.get("fixture")).toEqual({
      error: "Reconnect refused",
    });

    testState.route.tid = String(tid);
    await renderManager();
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);
    await act(() => {
      replyWithEmptyHistory(connection, tid, {
        ...state,
        mcp_status: refreshed,
      });
    });
    const reattached = manager!.getByTid(tid)!;
    expect(reattached.mcpStatus).toEqual(refreshed);
    expect(reattached.mcpRowWrites).toEqual(new Map([["other", {}]]));

    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid,
        correlation_id: pendingId,
      });
    });
    expect(manager!.getByTid(tid)!.mcpRowWrites.size).toBe(0);
  });

  it("applies the first peer draft update after a timeline reload without a snapshot", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid, "Before");
    const { ordinaryDraftStore } = manager!;
    await act(() => {
      connection.onControlMessage?.({
        type: "task_reload",
        tid,
        reason: "exit",
      });
    });
    expect(manager!.getByTid(tid)?.serverDraft).toBe("Before");
    await act(() => {
      connection.onControlMessage?.(draftUpdatedMessage(tid, 1, "After"));
    });
    expect(ordinaryDraftStore.read(task.uuid)).toBe("After");
    expect(manager!.getByTid(tid)?.serverDraft).toBe("After");
  });

  it("preserves a newer local edit that returns to the previous server draft", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid, "original");
    const { ordinaryDraftStore } = manager!;
    ordinaryDraftStore.edit(task.uuid, "saved");
    await act(() => {
      manager!.saveDraft(tid, "edit");
    });
    ordinaryDraftStore.edit(task.uuid, "original");

    await act(() => {
      connection.onControlMessage?.(
        draftUpdatedMessage(
          tid,
          1,
          "saved",
          requireWriteId(
            connection.writeComposer.mock.lastCall![0].correlation_id,
          ),
        ),
      );
    });
    expect(manager!.getByTid(tid)).toMatchObject({
      serverDraft: "saved",
      draftRev: 1,
    });
    expect(ordinaryDraftStore.read(task.uuid)).toBe("original");

    ordinaryDraftStore.edit(task.uuid, "saved");
    await act(() => {
      connection.onControlMessage?.(draftUpdatedMessage(tid, 2, "peer"));
    });
    expect(ordinaryDraftStore.read(task.uuid)).toBe("peer");
  });

  it("CAS-reduces same-rAF ordinary A to B to C updates", async () => {
    const { connection, task } = await seedOrdinaryTask(42, "A");
    const received: string[] = [];
    const unregister = manager!.ordinaryDraftStore.register(
      task.uuid,
      (text) => {
        received.push(text);
      },
    );
    received.length = 0;

    testState.hidden = false;
    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 42,
      rev: 1,
      op: "set",
      text: "B",
    } satisfies ControlMessage);
    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 42,
      rev: 2,
      op: "set",
      text: "C",
    } satisfies ControlMessage);
    await flushAnimationFrames();

    expect(received).toEqual(["B", "C"]);
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe("C");
    expect(manager!.getByTid(42)?.serverDraft).toBe("C");
    unregister();
    expect(manager!.getByTid(42)?.draftRev).toBe(2);
  });

  it("CAS-reduces a same-rAF ordinary A to B to clear sequence", async () => {
    const { connection, task } = await seedOrdinaryTask(42, "A");

    testState.hidden = false;
    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 42,
      rev: 1,
      op: "set",
      text: "B",
    } satisfies ControlMessage);
    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 42,
      rev: 2,
      op: "set",
      text: "",
    } satisfies ControlMessage);
    await flushAnimationFrames();

    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe("");
    expect(manager!.getByTid(42)?.serverDraft).toBeUndefined();
    expect(manager!.getByTid(42)?.draftRev).toBe(2);
  });

  it("adopts peer drafts while clean and preserves a divergent local edit", async () => {
    const { connection, task } = await seedOrdinaryTask(42, "");

    testState.hidden = false;
    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 42,
      rev: 1,
      op: "set",
      text: "B",
    } satisfies ControlMessage);
    await flushAnimationFrames();
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe("B");

    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 42,
      rev: 2,
      op: "set",
      text: "C",
    } satisfies ControlMessage);
    await flushAnimationFrames();
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe("C");

    await act(() => {
      manager!.ordinaryDraftStore.edit(task.uuid, "local");
    });
    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 42,
      rev: 3,
      op: "set",
      text: "D",
    } satisfies ControlMessage);
    await flushAnimationFrames();
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe("local");
  });

  it("retires ordinary scalars on replacement and deletion, and recovers them on reconnect", async () => {
    const { connection, task } = await seedOrdinaryTask();
    manager!.ordinaryDraftStore.edit(task.uuid, "local A");

    expect(manager!.store.getTask(task.uuid)).toBeDefined();
    await act(() => {
      connection.onControlMessage?.(
        taskCreatedMessage({
          agent_name: "agent",
          tid: 42,
          workspace: "source",
          project_path: "/source-project",
          correlation_id: "unowned-replacement",
        }) satisfies ControlMessage,
      );
      const replacement = manager!.getByTid(42);
      if (!replacement) throw new Error("Expected replacement task");
      expect(manager!.ordinaryDraftStore.read(task.uuid)).toBeUndefined();
    });
    const replaced = manager!.getByTid(42)!;
    expect(replaced.uuid).toMatch(/^t:\d+$/);
    expect(replaced.uuid).not.toBe(task.uuid);
    expect(manager!.store.getTask(replaced.uuid)).toBeDefined();
    expect(manager!.store.getTask(task.uuid)).toBeUndefined();

    await act(() => {
      manager!.ordinaryDraftStore.edit(replaced.uuid, "local B");
      connection.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 42,
      } satisfies ControlMessage);
      expect(manager!.ordinaryDraftStore.read(replaced.uuid)).toBeUndefined();

      connection.onControlMessage?.(
        taskUpdateFixture({
          ...activeSnapshot(43),
          isProcessing: false,
        }) satisfies ControlMessage,
      );
      const fresh = manager!.getByTid(43);
      if (!fresh) throw new Error("Expected fresh ordinary task");
      manager!.ordinaryDraftStore.edit(fresh.uuid, "local C");
      connection.onStatusChange?.("disconnected");
      expect(manager!.ordinaryDraftStore.read(fresh.uuid)).toBe("local C");
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      deliverTaskList(connection.onControlMessage, [activeSnapshot(43)]);
    });
    const recovered = manager!.getByTid(43)!;
    expect(manager!.ordinaryDraftStore.read(recovered.uuid)).toBe("local C");
  });

  it("retires an ordinary scalar when controlled ownership takes its task", async () => {
    const { task } = await seedOrdinaryTask(71, "ordinary A");
    manager!.ordinaryDraftStore.edit(task.uuid, "ordinary local");

    expect(manager!.store.getTask(task.uuid)).toBeDefined();
    const correlationId = await prepareCreatingDraft();
    await act(() => {
      acknowledgeSubmission(71, correlationId);
    });

    expect(manager!.getByTid(71)?.uuid).not.toBe(task.uuid);
    expect(manager!.store.getTask(task.uuid)).toBeUndefined();
    expect(
      [...publishedTasks(manager!.store).values()].filter(
        (published) => published.tid === 71,
      ),
    ).toHaveLength(1);
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBeUndefined();
  });

  it("reconciles a catalog row for a controlled task with a local edit", async () => {
    await compareCatalogPaths(async (ordinary) => {
      const tid = 71;
      const view = await prepareEditableDraft();
      const connection = testState.connection!;
      const { draftRev } = manager!.getByTid(tid)!;
      await act(() => {
        view.onTextChange("Unsaved controlled edit");
        if (ordinary) forceOrdinaryCatalog(connection, tid);
        connection.onControlMessage?.(
          tasksList([
            { ...persistedSnapshot(tid, view.text), draft_rev: draftRev },
          ]),
        );
      });

      const controlled = catalogTask(tid);
      expect(manager!.draftView?.text).toBe("Unsaved controlled edit");
      expect(controlled.local).toBe("Unsaved controlled edit");
      expect(controlled.task.ordinaryDraftPresent).toBeFalsy();
      return controlled;
    });
  });

  it("preserves the shared composer when a snapshot keeps the same controlled task", async () => {
    const view = await prepareEditableDraft();
    const task = manager!.getByTid(71)!;
    await act(() => {
      view.onTextChange("unsaved local edit");
      testState.connection!.onControlMessage?.(
        taskUpdateFixture(persistedSnapshot(71, view.text)),
      );
    });

    expect(manager!.draftView?.text).toBe("unsaved local edit");
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(
      "unsaved local edit",
    );
    expect(manager!.getByTid(71)?.ordinaryDraftPresent).toBeFalsy();
  });

  it("discards peer draft deltas while a numeric clear waits for its deletion acknowledgement", async () => {
    const view = await prepareEditableDraft();
    const task = manager!.getByTid(71)!;
    const connection = testState.connection!;
    const peerUpdate = {
      type: "draft_updated",
      tid: 71,
      rev: 1,
      op: "set",
      text: "peer edit during deletion",
    } satisfies ControlMessage;

    testState.hidden = false;
    connection.onControlMessage?.(peerUpdate);
    await act(() => {
      view.onTextChange("");
    });
    expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(71);

    connection.onControlMessage?.(peerUpdate);
    await flushAnimationFrames();
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBeUndefined();
    expect(manager!.getByTid(71)).toBeUndefined();

    connection.onControlMessage?.({
      type: "task_deleted",
      catalog_rev: 1,
      tid: 71,
    });
    await flushAnimationFrames();
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBeUndefined();
  });

  it.each([
    "clear",
    "submit",
    "external delete",
    "activity",
    "disconnect",
  ] as const)(
    "retires attachments on numeric editor %s and preserves them while detached",
    async (retirement) => {
      const view = await prepareEditableDraft();
      const entry = seedEditorImage(view.editorId);
      testState.route.tid = null;
      const rootView = (await renderManager()).draftView as DraftViewSnapshot;
      const rootEntry = seedEditorImage(rootView.editorId);
      expect(imageStore.entries.get(view.editorId)).toBe(entry);
      testState.route.tid = "71";
      const attached = (await renderManager()).draftView as DraftViewSnapshot;
      expect(attached.editorId).toBe(view.editorId);
      const connection = testState.connection!;
      await act(() => {
        switch (retirement) {
          case "clear":
            attached.onTextChange("");
            break;
          case "submit":
            testState.uuid = "attachment-send";
            attached.onSubmit([]);
            acceptSubmission(71, "attachment-send", attached.text);
            break;
          case "external delete":
            connection.onControlMessage?.({
              type: "task_deleted",
              catalog_rev: 1,
              tid: 71,
            });
            break;
          case "activity":
            connection.onControlMessage?.(
              taskUpdateFixture(activeSnapshot(71)),
            );
            break;
          case "disconnect":
            connection.onStatusChange?.("disconnected");
            break;
        }
      });
      expect(entry.images).toEqual([]);
      expect(imageStore.entries.has(view.editorId)).toBe(false);
      if (retirement === "disconnect") {
        expect(imageStore.entries.size).toBe(0);
      } else {
        expect(imageStore.entries.get(rootView.editorId)).toBe(rootEntry);
      }
    },
  );

  it("settles a pending numeric save on pagehide while detached", async () => {
    const pageEvents = new EventTarget();
    const previousWindow = Object.getOwnPropertyDescriptor(
      globalThis,
      "window",
    );
    Object.defineProperty(globalThis, "window", {
      value: pageEvents,
      configurable: true,
    });
    try {
      const view = await prepareEditableDraft();
      const connection = testState.connection!;
      connection.writeComposer.mockClear();
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      await act(() => {
        view.onTextChange("detached pagehide edit");
      });
      testState.route.tid = null;
      await renderManager();
      expect(connection.writeComposer).not.toHaveBeenCalled();
      await act(() => {
        pageEvents.dispatchEvent(new Event("pagehide"));
        pageEvents.dispatchEvent(new Event("pagehide"));
        vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
      });
      expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
        expect.objectContaining({
          type: "set_draft",
          tid: 71,
          content: "detached pagehide edit",
          trigger: "controlled_pagehide",
          correlation_id: expect.any(String) as unknown,
        }),
      );
    } finally {
      await act(() => {
        render(null, root);
      });
      if (previousWindow)
        Object.defineProperty(globalThis, "window", previousWindow);
      else Reflect.deleteProperty(globalThis, "window");
    }
  });

  it("flushes a pending numeric save when the manager unmounts", async () => {
    const view = await prepareEditableDraft();
    const connection = testState.connection!;
    connection.writeComposer.mockClear();
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("pending teardown edit");
    });
    expect(connection.writeComposer).not.toHaveBeenCalled();

    await act(() => {
      render(null, root);
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 71,
        content: "pending teardown edit",
        trigger: "controlled_teardown",
        correlation_id: expect.any(String) as unknown,
      }),
    );
  });

  it.each([
    [false, false],
    [true, false],
    [false, true],
    [true, true],
  ])(
    "preserves the sealed task transcript through full replay with status=%s and working=%s",
    async (status, working) => {
      await prepareSealedTask();
      const connection = testState.connection!;
      const tid = 71;
      const event = {
        type: "item/started",
        item_type: "user_message",
        item_id: "history-user",
        content: [{ type: "text", text: "Stored user prompt" }],
      } satisfies AgnosticEvent;
      const historyStart: TaskHistoryStartMessage = {
        type: "task_history_start",
        outline: [],
        tid,
        total: 1,
        window_start: 1,
        history_length: 2,
        user_before_window: true,
        epoch: "test-epoch",
        generation: 1,
      };
      await act(() => {
        connection.onControlMessage?.(historyStart);
      });
      await act(() => {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          event,
          1,
          undefined,
          {
            base: null,
          },
        );
      });

      await act(() => {
        connection.onControlMessage?.({
          type: "task_state",
          mcp_status: null,
          tid,
          session_status: status
            ? { type: "session/status", status: "compacting" }
            : null,
          session_status_ts: status ? 1 : null,
          turn_working_ts: working ? 2 : null,
          ask_user_question: null,
          permission_prompt: null,
          agent_dialog: null,
          history_operations: null,
          status_file: null,
          permission_mode: null,
        });
        connection.onControlMessage?.({ type: "task_history_end", tid });
      });
      expect(manager!.getByTid(tid)?.historyLoaded).toBe(true);
      expect(manager!.getByTid(tid)?.messages).toMatchObject([
        { content: event.content },
      ]);

      const boundary = { kind: "user", anchor: "history-anchor" } as const;
      for (const target of [0, 1]) {
        await act(() => {
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            {
              type: "cydo/event_patch",
              boundary,
              native_uuid_ambiguous: false,
            },
            target + 2,
            undefined,
            { base: target },
          );
        });
      }
      expect(getLiveTaskForTest!(tid)?.replacementEvents.get(1)).toMatchObject({
        history_boundary: boundary,
      });

      await act(() => {
        connection.onUnconfirmedUserMessage?.(
          tid,
          {
            ...event,
            content: [{ type: "text", text: "Live prompt" }],
            pending: true,
          },
          undefined,
          "peer-native-id",
          false,
          4,
          undefined,
          null,
        );
      });
      expect(manager!.getByTid(tid)?.messages).toMatchObject([
        { content: event.content },
        { content: [{ type: "text", text: "Live prompt" }] },
      ]);
    },
  );

  it.each([
    [false, false],
    [true, false],
    [false, true],
    [true, true],
  ])(
    "preserves editor handoff on resume with status=%s and working=%s",
    async (status, working) => {
      await prepareEditableDraft();
      const connection = testState.connection!;
      const tid = 71;
      await act(() => {
        connection.onControlMessage?.({
          type: "task_reload",
          tid,
          reason: "exit",
        });
      });
      await act(() => {
        replyWithEmptyHistory(connection, tid);
      });
      await act(() => {
        connection.onStatusChange?.("disconnected");
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(serverStatus());
        connection.onControlMessage?.(workspaceCatalog());
        connection.onControlMessage?.(globalTaskTypes("entry", "blank"));
        connection.onControlMessage?.(agents("agent"));
        connection.onControlMessage?.(projectTaskTypes("entry", "blank"));
        connection.onControlMessage?.(
          tasksList([
            {
              ...persistedSnapshot(tid, "Draft from the catalog"),
              draft_rev: 2,
            },
          ]),
        );
      });
      expect(connection.requestHistory).toHaveBeenLastCalledWith(
        tid,
        "",
        500,
        0,
        { epoch: "test-epoch", generation: 1, length: 0, window_start: 0 },
      );
      await act(() => {
        connection.onControlMessage?.(
          taskDetailsFixture(persistedSnapshot(tid, "Draft from the catalog")),
        );
      });
      expect((await renderManager()).draftView?.lifecycle).toBe("present");

      const reduceDraft = vi.spyOn(draftReconciler, "reduceDraft");
      try {
        await act(() => {
          connection.onControlMessage?.({
            type: "task_history_resume",
            outline: [],
            tid,
            epoch: "test-epoch",
            generation: 1,
            from_length: 0,
            history_length: 0,
          });
          connection.onControlMessage?.({
            type: "task_state",
            mcp_status: null,
            tid,
            session_status: status
              ? { type: "session/status", status: "compacting" }
              : null,
            session_status_ts: status ? 1 : null,
            turn_working_ts: working ? 2 : null,
            ask_user_question: null,
            permission_prompt: null,
            agent_dialog: null,
            history_operations: null,
            status_file: null,
            permission_mode: null,
          });
          connection.onControlMessage?.({ type: "task_history_end", tid });
        });
        const activity = reduceDraft.mock.calls
          .map(([, event]) => event)
          .filter(
            (event) =>
              event.type === "task-observed" && event.observation.hasMessages,
          );
        expect(activity).toMatchObject(
          status || working
            ? [
                {
                  type: "task-observed",
                  editorId: "task:71",
                  observation: { tid, hasMessages: true },
                },
              ]
            : [],
        );
      } finally {
        reduceDraft.mockRestore();
      }
    },
  );

  it("rebases a detached pending save after reconnect", async () => {
    const view = await prepareEditableDraft();
    const connection = testState.connection!;
    connection.writeComposer.mockClear();
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("unsaved offline edit");
    });
    testState.route.tid = null;
    await renderManager();
    expect(connection.writeComposer).not.toHaveBeenCalled();
    await act(() => {
      connection.onStatusChange?.("disconnected");
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(globalTaskTypes("entry", "blank"));
      connection.onControlMessage?.(agents("agent"));
      connection.onControlMessage?.(projectTaskTypes("entry", "blank"));
      deliverTaskList(connection.onControlMessage, [
        {
          ...persistedSnapshot(71, "server text in new epoch"),
          draft_rev: 2,
        },
      ]);
    });
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 71,
        content: "server text in new epoch\n\nunsaved offline edit",
      }),
    );
    testState.route.tid = "71";
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:71",
      text: "server text in new epoch\n\nunsaved offline edit",
    });
  });

  it("typing before metadata still files the draft if the user navigates away first", async () => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(globalTaskTypes("entry", "global-type"));
      connection.onControlMessage?.(agents("agent"));
      deliverTaskList(connection.onControlMessage, [activeSnapshot(72)]);
    });
    const view = (await renderManager()).draftView as DraftViewSnapshot;
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("before metadata while attached");
    });
    testState.route.tid = "72";
    await renderManager();
    await act(() => {
      connection.onControlMessage?.(projectTaskTypes("entry", "global-type"));
    });
    await act(() => {
      vi.advanceTimersByTime(10000);
    });
    expect(connection.createTask).toHaveBeenCalledTimes(1);
  });

  it("a rejecting catalog keeps a detached editor and saves once", async () => {
    const attached = await seedPreCatalogPersistedDraft(
      persistedSnapshot(95, "start"),
    );
    const connection = testState.connection!;
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      attached.onTextChange("one local edit");
      attached.onEntryPointChange("ignored before catalog");
      attached.onAgentChange("ignored before catalog");
    });
    testState.route.tid = null;
    await renderManager();
    await act(() => {
      connection.onControlMessage?.(catalogWithoutEntry);
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 95,
        content: "one local edit",
        trigger: "controlled_edit",
        correlation_id: expect.any(String) as unknown,
      }),
    );
    expect(connection.setEntryPoint).not.toHaveBeenCalled();
    expect(connection.setAgentName).not.toHaveBeenCalled();
    testState.route.tid = "95";
    const controlled = await renderManager();
    expect(controlled.draftView).toMatchObject({
      editorId: attached.editorId,
      text: "one local edit",
      submitReady: false,
    });
    expect(
      controlled.ordinaryDraftStore.read(controlled.getByTid(95)!.uuid),
    ).toBe("one local edit");
  });

  it.each(["snapshot-first", "catalog-first"] as const)(
    "%s keeps an empty saved agent unresolved",
    async (order) => {
      testState.route.tid = "95";
      await renderManager();
      const connection = testState.connection!;
      const snapshot = { ...persistedSnapshot(95, "start"), agent_name: "" };
      await act(() => {
        connection.onControlMessage?.(workspaceCatalog());
        if (order === "snapshot-first")
          deliverTaskList(connection.onControlMessage, [snapshot]);
      });
      if (order === "snapshot-first") {
        const preCatalog = (await renderManager())
          .draftView as DraftViewSnapshot;
        expect(preCatalog.metadataReady).toBe(false);
        await act(() => {
          preCatalog.onTextChange("changed before metadata");
        });
      }
      await act(() => {
        connection.onControlMessage?.(globalTaskTypes("entry", "global-type"));
        connection.onControlMessage?.(projectTaskTypes("entry", "global-type"));
        connection.onControlMessage?.(agents("agent"));
        if (order === "catalog-first")
          deliverTaskList(connection.onControlMessage, [snapshot]);
      });
      const view = (await renderManager()).draftView as DraftViewSnapshot;
      expect(view).toMatchObject({
        agent: "",
        metadataReady: true,
        submitReady: false,
      });
    },
  );

  it("scheduled save survives routing to an ordinary task and another project", async () => {
    const view = await prepareEditableDraft();
    const connection = testState.connection!;
    await act(() =>
      connection.onControlMessage?.(taskUpdateFixture(activeSnapshot(72))),
    );
    connection.writeComposer.mockClear();
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("two route changes");
    });
    testState.route.tid = "72";
    expect((await renderManager()).draftView).toBeNull();
    testState.route.workspace = "other";
    testState.route.project = "other-project";
    testState.route.tid = null;
    await renderManager();
    expect(connection.writeComposer).not.toHaveBeenCalled();
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 71,
        content: "two route changes",
        trigger: "controlled_edit",
        correlation_id: expect.any(String) as unknown,
      }),
    );
  });

  it("immediate submit uses the still-debounced text and clear cancels its sibling write", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() => {
      deliverTaskList(connection.onControlMessage, [
        persistedSnapshot(95, "clear this"),
        persistedSnapshot(96, "submit this"),
      ]);
    });
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    testState.route.tid = "95";
    const first = (await renderManager()).draftView as DraftViewSnapshot;
    await act(() => {
      first.onTextChange("cancel pending write");
    });
    await act(() => {
      first.onTextChange("");
    });
    testState.route.tid = "96";
    const second = (await renderManager()).draftView as DraftViewSnapshot;
    await act(() => {
      second.onTextChange("latest submitted text");
      second.onSubmit([]);
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    await act(() => {
      replyWithEmptyHistory(connection, 96);
    });
    expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(95);
    expect(connection.writeComposer).toHaveBeenLastCalledWith(
      expect.objectContaining({
        type: "seal_draft",
        tid: 96,
        text: "latest submitted text",
        composer: "",
        image_ids: [],
      }),
    );
    expect(connection.writeComposer.mock.calls).toHaveLength(1);
  });

  it("a pre-save snapshot queued behind a rejecting catalog keeps the controlled text", async () => {
    const snapshot = persistedSnapshot(95, "server draft");
    const view = await seedPreCatalogPersistedDraft(snapshot);
    const connection = testState.connection!;
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("latest local edit");
    });
    testState.hidden = false;
    connection.onControlMessage?.(catalogWithoutEntry);
    connection.onControlMessage?.(taskUpdateFixture(snapshot));
    await flushAnimationFrames();
    expect((await renderManager()).draftView).toMatchObject({
      editorId: view.editorId,
      text: "latest local edit",
      submitReady: false,
    });
    expect(connection.writeComposer).not.toHaveBeenCalled();
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 95,
        content: "latest local edit",
        trigger: "controlled_edit",
        correlation_id: expect.any(String) as unknown,
      }),
    );
  });

  it("keeps settled text controlled after bootstrap and repeated catalog changes", async () => {
    const snapshot = persistedSnapshot(95, "old server text");
    const view = await seedPreCatalogPersistedDraft(snapshot);
    const connection = testState.connection!;
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("settled local text");
    });
    testState.hidden = false;
    connection.onControlMessage?.(catalogWithoutEntry);
    connection.onControlMessage?.(taskUpdateFixture(snapshot));
    await flushAnimationFrames();
    expect(connection.writeComposer).not.toHaveBeenCalled();
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:95",
      text: "settled local text",
      submitReady: false,
    });

    connection.onControlMessage?.(projectTaskTypes("entry", "blank"));
    await flushAnimationFrames();
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:95",
      text: "settled local text",
      submitReady: true,
    });
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 95,
        content: "settled local text",
        trigger: "controlled_edit",
        correlation_id: expect.any(String) as unknown,
      }),
    );
  });

  it("keeps the shared composer through catalog changes for a controlled pending task", async () => {
    const snapshot = persistedSnapshot(95, "old server text");
    testState.route.tid = "95";
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(globalTaskTypes("entry", "blank"));
      connection.onControlMessage?.(agents("agent"));
      connection.onControlMessage?.(taskUpdateFixture(snapshot));
    });
    const first = (await renderManager()).draftView as DraftViewSnapshot;
    const task = manager!.getByTid(95)!;
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    const frames = [
      catalogWithoutEntry,
      taskUpdateFixture(snapshot),
      projectTaskTypes("entry", "blank"),
      tasksList([snapshot, activeSnapshot(96)]),
      catalogWithoutEntry,
    ] satisfies ControlMessage[];
    let submitReady = false;
    for (const [index, frame] of frames.entries()) {
      const text = `edit ${index}`;
      const current = (await renderManager()).draftView as DraftViewSnapshot;
      await act(() => {
        current.onTextChange(text);
        connection.onControlMessage?.(frame);
      });
      if (frame.type === "tasks_list")
        expect(manager!.getByTid(96)).toBeDefined();
      if (frame.type === "project_task_types_list")
        submitReady = frame.entry_points.some(({ name }) => name === "entry");
      const controlled = await renderManager();
      expect(controlled.draftView).toMatchObject({
        editorId: first.editorId,
        text,
        submitReady,
      });
      expect(controlled.getByTid(task.tid!)?.ordinaryDraftPresent).toBeFalsy();
      expect(connection.writeComposer).not.toHaveBeenCalled();
    }
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 95,
        content: "edit 4",
        trigger: "controlled_edit",
        correlation_id: expect.any(String) as unknown,
      }),
    );
  });

  it.each([false, true])(
    "keeps settled text across two catalog round trips (batched stale frame: %s)",
    async (batched) => {
      const snapshot = persistedSnapshot(95, "old server text");
      const opened = await seedPreCatalogPersistedDraft(snapshot);
      const connection = testState.connection!;
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      for (const text of ["first settled edit", "second settled edit"]) {
        testState.hidden = true;
        const active = (await renderManager()).draftView as DraftViewSnapshot;
        await act(() => {
          active.onTextChange(text);
          vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
          connection.onControlMessage?.(catalogWithoutEntry);
        });
        expect((await renderManager()).draftView).toMatchObject({
          editorId: opened.editorId,
          text,
          submitReady: false,
        });
        testState.hidden = !batched;
        await act(() => {
          connection.onControlMessage?.(projectTaskTypes("entry", "blank"));
          connection.onControlMessage?.(taskUpdateFixture(snapshot));
        });
        if (batched) await flushAnimationFrames();
        expect((await renderManager()).draftView).toMatchObject({
          editorId: opened.editorId,
          text,
          submitReady: true,
        });
        await acknowledgeComposerSave(connection);
      }
      expect(connection.writeComposer.mock.calls).toEqual([
        [
          expect.objectContaining({
            type: "set_draft",
            tid: 95,
            content: "first settled edit",
            trigger: "controlled_edit",
          }),
        ],
        [
          expect.objectContaining({
            type: "set_draft",
            tid: 95,
            content: "second settled edit",
            trigger: "controlled_edit",
          }),
        ],
      ]);
    },
  );

  it("keeps the same editor and retains unsent text through peer changes", async () => {
    const opened = await seedPreCatalogPersistedDraft(
      persistedSnapshot(95, "baseline"),
    );
    const connection = testState.connection!;
    let rev = 0;
    const peer = (text: string) =>
      connection.onControlMessage?.({
        type: "draft_updated",
        tid: 95,
        rev: ++rev,
        op: "set",
        text,
      });
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    let current = opened;
    for (const turn of [1, 2]) {
      const local = `local ${turn}`;
      const accepted = `accepted peer ${turn}`;
      await act(() => {
        current.onTextChange(local);
        connection.onControlMessage?.(catalogWithoutEntry);
        peer("rejected peer");
      });
      expect((await renderManager()).draftView).toMatchObject({
        editorId: opened.editorId,
        text: local,
        submitReady: false,
      });
      await act(() => {
        connection.onControlMessage?.(projectTaskTypes("entry", "blank"));
        peer(accepted);
      });
      current = (await renderManager()).draftView as DraftViewSnapshot;
      expect(current).toMatchObject({
        editorId: opened.editorId,
        text: local,
        submitReady: true,
      });
    }
    await act(() => {
      current.onTextChange("");
    });
    expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(95);
  });

  it("retains a catalog received before a project first appears in the workspace list", async () => {
    testState.route.tid = "95";
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.({
        type: "workspaces_list",
        workspaces: [
          {
            name: "source",
            projects: [],
            default_agent: "",
            default_task_type: "",
            discovery: "ready",
          },
        ],
      });
      connection.onControlMessage?.(catalogWithoutEntry);
      connection.onControlMessage?.(globalTaskTypes("entry", "blank"));
      connection.onControlMessage?.(agents("agent"));
      connection.onControlMessage?.(
        taskUpdateFixture(persistedSnapshot(95, "server text")),
      );
    });
    expect((await renderManager()).draftView).toBeNull();
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
    });
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:95",
      text: "server text",
      metadataReady: false,
      submitReady: false,
    });
    await act(() => {
      connection.onControlMessage?.(projectTaskTypes("entry", "blank"));
    });
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:95",
      text: "server text",
      agent: "agent",
      metadataReady: true,
      submitReady: true,
    });
  });

  it("reopens with its unsaved text when a same-epoch snapshot omits its draft", async () => {
    const view = await seedPreCatalogPersistedDraft(
      persistedSnapshot(95, "server baseline"),
    );
    const connection = testState.connection!;
    const pending = persistedSnapshot(95, "server baseline");
    const active = { ...activeSnapshot(95), draft: "server baseline" };
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("unsaved sidebar projection");
    });
    expect(manager!.getByTid(95)?.title).toBe("unsaved sidebar projection");
    expect(manager!.getByTid(95)?.serverDraft).toBe("server baseline");
    await act(() => {
      connection.onControlMessage?.(taskUpdateFixture(active));
    });
    expect((await renderManager()).draftView).toBeNull();
    await act(() => {
      connection.onControlMessage?.(taskUpdateFixture(pending));
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:95",
      text: "unsaved sidebar projection",
    });
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        type: "set_draft",
        tid: 95,
        content: "unsaved sidebar projection",
      }),
    );
  });

  const permutations = (items: readonly number[]): number[][] =>
    items.length === 0
      ? [[]]
      : items.flatMap((item) =>
          permutations(items.filter((other) => other !== item)).map((rest) => [
            item,
            ...rest,
          ]),
        );

  const orderingCases = permutations([0, 1, 2, 3]).flatMap((order) =>
    [false, true].flatMap((detached) =>
      [false, true].flatMap((batched) =>
        [false, true].map((rejecting) => ({
          order: order.join(""),
          detached,
          batched,
          rejecting,
        })),
      ),
    ),
  );

  it.each(orderingCases)(
    "verification ordering $order detached=$detached batched=$batched rejecting=$rejecting",
    async ({ order, detached, batched, rejecting }) => {
      const snapshot = persistedSnapshot(95, "old server text");
      testState.route.tid = "95";
      await renderManager();
      const connection = testState.connection!;
      const emit = (msg: ControlMessage) => connection.onControlMessage?.(msg);
      await act(() => {
        emit(workspaceCatalog());
        emit(globalTaskTypes("entry", "blank"));
        emit(taskUpdateFixture(snapshot));
      });
      const view = (await renderManager()).draftView as DraftViewSnapshot;
      expect(view.editorId).toBe("task:95");
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      await act(() => {
        view.onTextChange("settled local text");
      });
      if (detached) {
        testState.route.tid = null;
        await renderManager();
      }
      const frames = [
        projectTaskTypes(rejecting ? "replacement" : "entry", "blank"),
        agents("agent"),
        taskUpdateFixture(snapshot),
        tasksList([snapshot]),
      ];
      testState.hidden = false;
      for (const n of order) {
        emit(frames[Number(n)]!);
        if (!batched) await flushAnimationFrames();
      }
      if (batched) await flushAnimationFrames();
      await act(() => {
        vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
      });
      expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
        expect.objectContaining({
          type: "set_draft",
          tid: 95,
          content: "settled local text",
          trigger: "controlled_edit",
          correlation_id: expect.any(String) as unknown,
        }),
      );
      testState.route.tid = "95";
      const controlled = await renderManager();
      const task = controlled.getByTid(95)!;
      expect(controlled.draftView).toMatchObject({
        editorId: "task:95",
        text: "settled local text",
        agent: "agent",
        submitReady: !rejecting,
      });
      expect(controlled.getByTid(task.tid!)?.ordinaryDraftPresent).toBeFalsy();
      if (rejecting) {
        emit(projectTaskTypes("entry", "blank"));
        await flushAnimationFrames();
        expect((await renderManager()).draftView).toMatchObject({
          editorId: "task:95",
          text: "settled local text",
          agent: "agent",
          submitReady: true,
        });
        expect(
          controlled.getByTid(task.tid!)?.ordinaryDraftPresent,
        ).toBeFalsy();
      }
    },
  );

  it("drops pending snapshots, history controls, and events queued on both sides of a numeric clear", async () => {
    const view = await prepareEditableDraft();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.({
        type: "task_reload",
        tid: 71,
        reason: "exit",
      });
    });
    expect(connection.requestHistory).toHaveBeenCalledTimes(1);
    testState.hidden = false;
    connection.onControlMessage?.({
      type: "task_history_start",
      outline: [],
      tid: 71,
      total: 0,
      window_start: 0,
      history_length: 0,
      user_before_window: false,
      epoch: "test-epoch",
      generation: 1,
    });
    const emitPeerTraffic = () => {
      connection.onControlMessage?.(
        taskUpdateFixture(persistedSnapshot(71, "stale snapshot")),
      );
      const event = {
        type: "item/started",
        item_id: "stale",
        item_type: "user_message",
        content: [{ type: "text", text: "stale history" }],
        history_boundary: { anchor: "stale", kind: "user" },
      } satisfies AgnosticEvent;
      deliverFixtureEvent(connection.onTaskMessage, 71, event, 1, undefined, {
        base: null,
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        71,
        {
          type: "cydo/event_patch",
          boundary: event.history_boundary,
          native_uuid_ambiguous: false,
        },
        2,
        undefined,
        { base: 1 },
      );
    };
    emitPeerTraffic();
    await act(() => {
      view.onTextChange("");
    });
    emitPeerTraffic();
    connection.onControlMessage?.({ type: "task_history_end", tid: 71 });
    await flushAnimationFrames();
    expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(71);
    const settled = await renderManager();
    expect(settled.getByTid(71)).toBeUndefined();
    expect(
      Array.from(publishedTasks(settled.store).values()).some(
        (task) => task.tid === 71,
      ),
    ).toBe(false);
  });

  const retirementCases = (
    ["task_updated", "tasks_list", "task_deleted"] as const
  ).flatMap((retirement) =>
    [false, true].flatMap((detached) =>
      [false, true].map((batched) => ({ retirement, detached, batched })),
    ),
  );

  it.each(retirementCases)(
    "verification $retirement settles pending edits detached=$detached batched=$batched",
    async ({ retirement, detached, batched }) => {
      const tid = 95;
      testState.route.tid = String(tid);
      await renderManager();
      const conn = testState.connection!;
      const pending = persistedSnapshot(tid);
      const active = { ...activeSnapshot(tid), draft: "" };
      await act(() => {
        emitGlobalDefaultProjectBootstrap("entry", "blank", "agent");
        conn.onControlMessage?.(taskUpdateFixture(pending));
      });
      const view = (await renderManager()).draftView as DraftViewSnapshot;
      expect(view.editorId).toBe(`task:${tid}`);
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      await act(() => {
        view.onTextChange("pending local edit");
      });
      if (detached) {
        testState.route.tid = null;
        await renderManager();
      }
      testState.hidden = false;
      conn.onControlMessage?.(taskUpdateFixture(pending));
      if (!batched) await flushAnimationFrames();
      switch (retirement) {
        case "task_updated":
          conn.onControlMessage?.(taskUpdateFixture(active));
          break;
        case "tasks_list":
          deliverTaskList(conn.onControlMessage, [active]);
          break;
        case "task_deleted":
          conn.onControlMessage?.({ type: retirement, tid, catalog_rev: 1 });
          break;
      }
      await flushAnimationFrames();
      await act(() => {
        vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
      });
      expect(conn.deleteTask).not.toHaveBeenCalled();
      testState.route.tid = String(tid);
      const settled = await renderManager();
      expect(settled.draftView).toBeNull();
      if (retirement === "task_deleted") {
        expect(settled.getByTid(tid)).toBeUndefined();
        expect(conn.writeComposer).not.toHaveBeenCalled();
      } else {
        expect(settled.getByTid(tid)?.serverDraft).toBeUndefined();
        expect(settled.readInputDraft(tid)).toBe("pending local edit");
        expect(conn.writeComposer).toHaveBeenCalledExactlyOnceWith(
          expect.objectContaining({
            type: "set_draft",
            tid,
            content: "pending local edit",
          }),
        );
      }
    },
  );

  it("ignores a duplicate late acknowledgement while deletion is outstanding", async () => {
    const correlationId = await prepareCreatingDraft();
    const connection = testState.connection!;
    const a = manager!.draftView;
    if (a?.kind !== "resolved") throw new Error("A did not open");
    await act(() => {
      a.onTextChange("");
    });
    const b = (await renderManager()).draftView;
    if (b?.kind !== "resolved") throw new Error("B did not open");
    expect(b.editorId).not.toBe(a.editorId);
    await act(() => {
      b.onTextChange("B survives");
    });
    await waitForManagerCall(() => {
      expect(connection.createTask).toHaveBeenCalledTimes(2);
    });

    connection.writeComposer.mockClear();
    testState.navigate.mockClear();
    const ack = taskCreatedMessage({
      agent_name: "agent",
      tid: 71,
      workspace: "source",
      project_path: "/source-project",
      correlation_id: correlationId,
    }) satisfies ControlMessage;
    await act(() => {
      connection.onControlMessage?.(ack);
      connection.onControlMessage?.(ack);
    });
    expect(connection.deleteTask.mock.calls).toEqual([[71]]);
    expect(connection.writeComposer).not.toHaveBeenCalled();
    expect(testState.navigate).not.toHaveBeenCalled();
    expect(manager!.getByTid(71)).toBeUndefined();
    expect(manager!.draftView).toMatchObject({
      editorId: b.editorId,
      remoteTid: null,
      text: "B survives",
    });

    await act(() => {
      connection.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 71,
      });
      connection.onControlMessage?.({
        ...ack,
        tid: 72,
        correlation_id: connection.createTask.mock.calls[1]![5] as string,
      });
    });
    testState.route.tid = "72";
    expect((await renderManager()).draftView).toMatchObject({
      editorId: b.editorId,
      remoteTid: 72,
      text: "B survives",
    });
  });

  it("isolates A/B/A through a single numeric clear", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() => {
      for (const task of [
        persistedSnapshot(91, "A"),
        persistedSnapshot(92, "B"),
      ])
        connection.onControlMessage?.(taskUpdateFixture(task));
    });
    for (const [tid, text] of [
      [91, "A"],
      [92, "B"],
      [91, "A"],
    ] as const) {
      testState.route.tid = String(tid);
      expect((await renderManager()).draftView).toMatchObject({
        editorId: `task:${tid}`,
        text,
      });
    }
    expect(connection.createTask).not.toHaveBeenCalled();
    expect(connection.deleteTask).not.toHaveBeenCalled();
    const a = manager!.draftView;
    if (a?.kind !== "resolved") throw new Error("A did not open");
    await act(() => {
      a.onTextChange("");
      connection.onControlMessage?.({
        type: "task_deleted",
        catalog_rev: 1,
        tid: 91,
      });
    });
    expect(connection.deleteTask.mock.calls).toEqual([[91]]);
    expect(connection.writeComposer).not.toHaveBeenCalled();
    expect(manager!.getByTid(91)).toBeUndefined();
    testState.route.tid = null;
    expect((await renderManager()).draftView).toMatchObject({
      text: "",
      remoteTid: null,
    });
    testState.route.tid = "92";
    expect((await renderManager()).draftView).toMatchObject({
      text: "B",
      remoteTid: 92,
    });
  });

  it("disables an open persisted draft when its capabilities are revoked", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    const task = persistedSnapshot(91, "original draft");
    await act(() => connection.onControlMessage?.(taskUpdateFixture(task)));
    testState.route.tid = "91";
    const open = (await renderManager()).draftView;
    if (open?.kind !== "resolved") throw new Error("Draft did not open");
    expect(open.disabled).toBe(false);
    expect(open.metadataReady).toBe(true);
    expect(open.submitReady).toBe(true);

    await act(() =>
      connection.onControlMessage?.(
        taskUpdateFixture({
          ...task,
          action_refusals: {
            ...task.action_refusals,
            draft: "Draft editing is unavailable",
            configure: "Task settings are unavailable",
            overrides: "Task settings are unavailable",
            send: "Sending is unavailable",
          },
        }),
      ),
    );
    const revoked = (await renderManager()).draftView;
    expect(revoked).toMatchObject({
      editorId: open.editorId,
      text: "original draft",
      textLocked: true,
      metadataReady: false,
      submitReady: false,
    });
  });

  it("settles a revoked draft save after the earlier in-flight save", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    const task = persistedSnapshot(91, "original draft");
    await act(() => connection.onControlMessage?.(taskUpdateFixture(task)));
    testState.route.tid = "91";
    const open = (await renderManager()).draftView;
    if (open?.kind !== "resolved") throw new Error("Draft did not open");
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });

    await act(() => {
      open.onTextChange("edit A");
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        type: "set_draft",
        tid: task.tid,
        content: "edit A",
        trigger: "controlled_edit",
        correlation_id: expect.any(String) as unknown,
      }),
    );

    const editing = (await renderManager()).draftView as DraftViewSnapshot;
    await act(() => {
      editing.onTextChange("edit B");
    });
    expect(connection.writeComposer).toHaveBeenCalledTimes(1);
    await act(() =>
      connection.onControlMessage?.(
        taskUpdateFixture({
          ...task,
          action_refusals: {
            ...task.action_refusals,
            draft: "Draft editing is unavailable",
          },
        }),
      ),
    );

    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.writeComposer).toHaveBeenCalledTimes(1);
    expect(manager!.serverError).toBeNull();

    await acknowledgeComposerSave(connection);
    expect(connection.writeComposer).toHaveBeenCalledTimes(2);
    await act(() =>
      connection.onControlMessage?.({
        type: "task_write_result",
        tid: task.tid,
        correlation_id: requireWriteId(
          connection.writeComposer.mock.lastCall![0].correlation_id,
        ),
        error: "This agent does not support drafts",
      }),
    );
    expect((await renderManager()).draftView).toMatchObject({
      editorId: open.editorId,
      remoteTid: task.tid,
      text: "edit B",
      textLocked: true,
    });
    expect(testState.addToast).toHaveBeenCalledWith(
      "error",
      "This agent does not support drafts",
    );
  });

  it("commits a queued peer update after editor release and adopts later peer updates", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() =>
      connection.onControlMessage?.(
        taskUpdateFixture(persistedSnapshot(91, "same")),
      ),
    );
    testState.route.tid = "91";
    const old = (await renderManager()).draftView;
    if (old?.kind !== "resolved") throw new Error("A did not open");
    testState.hidden = false;
    const receipt = {
      type: "draft_updated",
      tid: 91,
      rev: 1,
      op: "set",
      text: "peer during release",
    } satisfies ControlMessage;
    await act(() => {
      connection.onControlMessage?.(
        taskUpdateFixture({ ...activeSnapshot(91), draft: "same" }),
      );
      connection.onControlMessage?.(receipt);
    });
    await flushAnimationFrames();
    expect(manager!.getByTid(91)).toMatchObject({
      serverDraft: "peer during release",
      draftRev: 1,
    });
    await act(() =>
      connection.onControlMessage?.(
        taskUpdateFixture({
          ...persistedSnapshot(91, "peer during release"),
          draft_rev: 1,
        }),
      ),
    );
    await flushAnimationFrames();
    expect((await renderManager()).draftView).toMatchObject({
      editorId: old.editorId,
      text: "peer during release",
    });

    await act(() =>
      connection.onControlMessage?.({
        ...receipt,
        rev: 2,
        text: "peer after reopening",
      }),
    );
    await flushAnimationFrames();
    expect(manager!.draftView).toMatchObject({ text: "peer after reopening" });
    await act(() =>
      connection.onControlMessage?.({
        ...receipt,
        rev: 3,
        text: "fresh lifetime",
      }),
    );
    await flushAnimationFrames();
    expect(manager!.draftView).toMatchObject({ text: "fresh lifetime" });
  });
  it("drops create aliases, pending frames, and delete tombstones at reset", async () => {
    const correlationId = await prepareCreatingDraft();
    const connection = testState.connection!;
    for (const task of [
      persistedSnapshot(91, "deleting"),
      persistedSnapshot(92, "discarded in epoch"),
    ]) {
      await act(() => connection.onControlMessage?.(taskUpdateFixture(task)));
    }
    testState.route.tid = "91";
    const old = (await renderManager()).draftView;
    if (old?.kind !== "resolved") throw new Error("91 did not open");
    await act(() => {
      old.onTextChange("");
    });
    expect(connection.deleteTask.mock.calls).toEqual([[91]]);

    testState.hidden = false;
    await act(() => {
      connection.onControlMessage?.(
        taskCreatedMessage({
          agent_name: "agent",
          tid: 93,
          workspace: "source",
          project_path: "/source-project",
          correlation_id: correlationId,
        }),
      );
      connection.onStatusChange?.("disconnected");
    });
    await flushAnimationFrames();
    expect(manager!.getByTid(93)).toBeUndefined();
    expect(manager!.getByTid(92)).toBeUndefined();
    expect(manager!.draftView).toBeNull();
    expect(connection.writeComposer).not.toHaveBeenCalled();

    testState.hidden = true;
    testState.route.tid = null;
    await act(() => connection.onStatusChange?.("connected"));
    await bootstrapProject();
    // The text went with the acknowledged task, not back to New Task.
    expect((await renderManager()).draftView).toMatchObject({
      text: "",
      remoteTid: null,
    });
    await act(() =>
      connection.onControlMessage?.(
        taskUpdateFixture(persistedSnapshot(91, "new epoch")),
      ),
    );
    testState.route.tid = "91";
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:91",
      text: "new epoch",
    });
    expect(connection.deleteTask.mock.calls).toEqual([[91]]);
  });
  describe("a write whose acknowledgement is dropped by a disconnect", () => {
    const tid = 42;
    const typed = "typed before the disconnect";

    async function reconnect(draft: string, draftRev: number) {
      const connection = testState.connection!;
      await act(() => {
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(serverStatus());
        connection.onControlMessage?.(
          tasksList([
            {
              ...activeSnapshot(tid),
              isProcessing: false,
              draft,
              draft_rev: draftRev,
            },
          ]),
        );
      });
      await flushAnimationFrames();
      return manager!.ordinaryDraftStore.read(manager!.getByTid(tid)!.uuid);
    }

    /** Write, then disconnect with the receipt unapplied or never received. */
    async function writeAndDisconnect(
      kind: "set_draft" | "seal_draft",
      receipt: boolean,
    ) {
      const { connection, task } = await seedOrdinaryTask(tid, "");
      await act(() => {
        manager!.ordinaryDraftStore.edit(task.uuid, typed);
        if (kind === "set_draft") manager!.saveDraft(tid, "edit");
        else expect(manager!.send(task.uuid, typed, [])).toBe(true);
      });
      const request = connection.writeComposer.mock.lastCall![0];
      expect(request.type).toBe(kind);
      testState.hidden = false;
      await act(() => {
        if (receipt)
          connection.onControlMessage?.(
            draftUpdatedMessage(
              tid,
              request.base_rev + 1,
              kind === "set_draft" ? typed : "",
              requireWriteId(request.correlation_id),
            ),
          );
        connection.onStatusChange?.("disconnected");
      });
      testState.hidden = true;
      return connection;
    }

    it.each([true, false])(
      "saves a draft again only if unacknowledged (received: %s)",
      async (received) => {
        const connection = await writeAndDisconnect("set_draft", received);
        // Another client has rewritten an acknowledged save meanwhile.
        const text = received
          ? await reconnect("written elsewhere", 2)
          : await reconnect("", 0);
        expect(text).toBe(received ? "written elsewhere" : typed);
        expect(connection.writeComposer).toHaveBeenCalledTimes(
          received ? 1 : 2,
        );
      },
    );

    it.each([true, false])(
      "keeps one copy of a sent message (received: %s)",
      async (received) => {
        const connection = await writeAndDisconnect("seal_draft", received);
        expect(await reconnect("", received ? 1 : 0)).toBe(
          received ? "" : typed,
        );
        expect(sealRequests(connection)).toHaveLength(1);
      },
    );

    it("returns a Send queued behind an acknowledged save", async () => {
      const { connection, task } = await seedOrdinaryTask(tid, "");
      await act(() => {
        manager!.ordinaryDraftStore.edit(task.uuid, typed);
        manager!.saveDraft(tid, "edit");
        expect(manager!.send(task.uuid, typed, [])).toBe(true);
      });
      const save = connection.writeComposer.mock.lastCall![0];
      testState.hidden = false;
      await act(() => {
        connection.onControlMessage?.(
          draftUpdatedMessage(
            tid,
            save.base_rev + 1,
            typed,
            requireWriteId(save.correlation_id),
          ),
        );
        connection.onStatusChange?.("disconnected");
      });
      testState.hidden = true;

      expect(await reconnect(typed, 1)).toBe(typed);
      expect(sealRequests(connection)).toEqual([]);
    });

    it.each([true, false])(
      "creates a task again only if unacknowledged (received: %s)",
      async (received) => {
        const correlationId = await prepareCreatingDraft();
        const connection = testState.connection!;
        testState.hidden = false;
        await act(() => {
          if (received)
            connection.onControlMessage?.(
              taskCreatedMessage({
                agent_name: "agent",
                tid: 93,
                workspace: "source",
                project_path: "/source-project",
                correlation_id: correlationId,
              }),
            );
          connection.onStatusChange?.("disconnected");
        });
        testState.hidden = true;
        await act(() => connection.onStatusChange?.("connected"));
        await bootstrapProject();
        // Unacknowledged text returns to New Task, to be created again.
        if (!received) {
          expect((await renderManager()).draftView).toMatchObject({
            text: "editing create before acknowledgement",
            remoteTid: null,
          });
          return;
        }
        await act(() =>
          connection.onControlMessage?.(
            taskUpdateFixture(persistedSnapshot(93, "")),
          ),
        );
        testState.route.tid = "93";
        expect((await renderManager()).draftView).toMatchObject({
          editorId: "task:93",
          text: "editing create before acknowledgement",
        });
        expect(connection.createTask).toHaveBeenCalledTimes(1);
      },
    );
  });

  it("flushes two detached deferred saves to their exact tids on pagehide", async () => {
    const window = new EventTarget();
    const restoreWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
    Object.defineProperty(globalThis, "window", {
      configurable: true,
      value: window,
    });
    try {
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      await bootstrapProject();
      const connection = testState.connection!;
      await act(() => {
        for (const task of [
          persistedSnapshot(91, "A"),
          persistedSnapshot(92, "B"),
        ]) {
          connection.onControlMessage?.(taskUpdateFixture(task));
        }
      });
      for (const tid of [91, 92]) {
        testState.route.tid = String(tid);
        const draft = (await renderManager()).draftView;
        if (draft?.kind !== "resolved")
          throw new Error("Numeric draft did not open");
        await act(() => {
          draft.onTextChange(`edit ${tid}`);
        });
      }
      testState.route.tid = null;
      await renderManager();
      expect(connection.writeComposer).not.toHaveBeenCalled();
      await act(() => {
        window.dispatchEvent(new Event("pagehide"));
      });
      expect(connection.writeComposer.mock.calls).toEqual([
        [
          expect.objectContaining({
            type: "set_draft",
            tid: 91,
            content: "edit 91",
            trigger: "controlled_pagehide",
          }),
        ],
        [
          expect.objectContaining({
            type: "set_draft",
            tid: 92,
            content: "edit 92",
            trigger: "controlled_pagehide",
          }),
        ],
      ]);
      await act(() => {
        vi.runOnlyPendingTimers();
      });
      expect(connection.writeComposer).toHaveBeenCalledTimes(2);
    } finally {
      await act(() => {
        render(null, root);
      });
      if (restoreWindow)
        Object.defineProperty(globalThis, "window", restoreWindow);
      else Reflect.deleteProperty(globalThis, "window");
    }
  });

  type ReplayEvent = Extract<ReplayOperation, { kind: "event" }>;

  function generatedEvents(count: number, agent: string): ReplayEvent[] {
    const events: ReplayEvent[] = [];
    for (const operation of replayStream("claude", 7, { firstSeq: 0 })) {
      if (operation.kind !== "event") continue;
      const { event } = operation;
      events.push(
        event.type === "session/init"
          ? { ...operation, event: { ...event, agent } }
          : operation,
      );
      if (events.length === count) break;
    }
    expect(events).toHaveLength(count);
    return events;
  }

  function reduceEvent(task: TaskState, { event, seq, ts, refs }: ReplayEvent) {
    return reduceTaskEvent(task, event, seq, ts, refs);
  }

  async function prepareSealedTask() {
    await prepareSubmittingDraft();
    await act(() => {
      acknowledgeSubmission(71);
    });
    testState.route.tid = "71";
    await renderManager();
    await acknowledgeComposerSave(testState.connection!);
    const draft = (await renderManager()).draftView as DraftViewSnapshot;
    await act(() => {
      draft.onSubmit([]);
    });
    const task = manager!.getByTid(71)!;
    return {
      title: task.title,
      entryPoint: task.entryPoint,
      agentName: "agent",
      taskType: task.taskType,
    };
  }

  describe("sealed task history", () => {
    it("seals and publishes once per loaded-task flush", async () => {
      const projection = await prepareSealedTask();
      const connection = testState.connection!;
      await act(() => {
        connection.onControlMessage?.({
          type: "task_history_start",
          outline: [],
          tid: 71,
          total: 0,
          window_start: 0,
          history_length: 0,
          user_before_window: false,
          epoch: "test-epoch",
          generation: 1,
        });
        connection.onControlMessage?.({ type: "task_history_end", tid: 71 });
      });
      const start = manager!.getByTid(71)!;
      expect(start.historyLoaded).toBe(true);
      manager!.store.forEachTask((task) => deepFreeze(task));
      const events = generatedEvents(90, projection.agentName);
      testState.hidden = false;

      const close = vi.spyOn(WriteBatch.prototype, "close");
      try {
        for (let offset = 0; offset < events.length; offset += 30) {
          const before = manager!.store.version;
          close.mockClear();
          for (const { event, seq, ts, refs } of events.slice(
            offset,
            offset + 30,
          )) {
            deliverFixtureEvent(
              connection.onTaskMessage,
              71,
              event,
              seq,
              ts,
              refs,
            );
          }
          expect(manager!.store.version).toBe(before);
          await flushAnimationFrames();
          expect(close).toHaveBeenCalledOnce();
          expect(manager!.store.version).toBe(before + 1);
          manager!.store.forEachTask((task) => deepFreeze(task));
        }
        expect(manager!.getByTid(71)).toEqual(
          events.reduce(reduceEvent, start),
        );
        expect(manager!.getByTid(71)).toMatchObject(projection);
      } finally {
        close.mockRestore();
      }
    });
  });
});
