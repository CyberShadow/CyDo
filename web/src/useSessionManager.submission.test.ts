import {
  agentInfoEntry,
  taskListEntry,
  taskCreatedMessage,
  draftUpdatedMessage,
} from "./testFixtures/controlMessages";
import { reduceTaskEvent } from "./taskFrames";
import { dispatchServerFrame } from "./frameDispatch";
import { submissionIdentityCases } from "./testing/submissionIdentityCases";
import {
  deliverFixtureEvent,
  fixtureEventStream,
} from "./testing/isolatedEventFixtures";
import { testTaskCapabilities } from "./testFixtures/taskCapabilities";
/** @vitest-environment jsdom */

import { draftBannerMetadata, sidebarRow } from "./taskProjections";
import { projectSidebarTasks } from "./sidebarLayout";
import { TaskStoreContext, useTidProjection } from "./useTaskStore";

import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import { OverlayProvider } from "./overlay";
import { expectSendWireOrder } from "./test-support/sendWireOrder";
import type { Connection } from "./connection";
import { InputBox } from "./components/InputBox";
import {
  createDraftImageUploads,
  type DraftImageUploader,
  type DraftImageUploads,
} from "./draftImageUploads";
import { DraftImageUploadRefused } from "./draftImages";
import type { DraftImageUploadResponse } from "./protocol";
import { DraftSessionView, SessionView } from "./components/SessionView";
import { DevModeContext } from "./devMode";
import { TaskSettingsForm } from "./components/TaskSettingsForm";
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
import { isPendingSend, outbox, type OutboxEntry } from "./outbox";
import type {
  TaskHistoryStartMessage,
  AgnosticEvent,
  ContentBlock,
  ControlMessage,
  ErrorMessage,
  TaskListEntry,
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
  TaskSnapshotEntry,
} from "./useSessionManager";

const fieldWriteId = (): unknown => expect.stringMatching(/^draft-write:.+$/);

function requireWriteId(value: unknown): string {
  if (typeof value !== "string") throw new Error("Expected a field write ID");
  return value;
}

const testState = vi.hoisted(() => {
  const emptySnapshot = [] as const;
  const state = {
    uuid: "submission-uuid",
    issuedUuids: new Set<string>(),
    nextUuid: 0,
    hidden: true,
    animationFrames: new Map<number, (timestamp: number) => void>(),
    nextAnimationFrame: 0,
    useRealOutbox: false,
    outboxEntries: [] as OutboxEntry[],
    outboxListeners: new Set<() => void>(),
    outbox: {
      all: vi.fn(),
      add: vi.fn(),
      remove: vi.fn(),
      acceptSend: vi.fn(),
      acknowledgeDraft: vi.fn(),
      removeForTask: vi.fn(),
      forgetAcceptedDraftImages: vi.fn(),
      byTid: vi.fn(),
      hasTask: vi.fn(),
      byTidSnapshot: vi.fn(() => emptySnapshot),
      hiddenDraftImageIds: vi.fn(),
      subscribe: vi.fn((listener: () => void) => {
        state.outboxListeners.add(listener);
        return () => state.outboxListeners.delete(listener);
      }),
    },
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
      onControlMessage:
        | ((message: ControlMessage, ownDraftEcho?: true) => void)
        | null;
      onStatusChange: Connection["onStatusChange"];
      onProtocolMismatch: Connection["onProtocolMismatch"];
      createTask: ReturnType<typeof vi.fn>;
      deleteTask: ReturnType<typeof vi.fn>;
      saveDraft: ReturnType<typeof vi.fn>;
      removeDraftImages: ReturnType<typeof vi.fn>;
      sendMessage: ReturnType<typeof vi.fn<Connection["sendMessage"]>>;
      sendSuggestionOutcome: ReturnType<
        typeof vi.fn<Connection["sendSuggestionOutcome"]>
      >;
      requestTaskTypes: ReturnType<typeof vi.fn>;
      requestHistory: ReturnType<typeof vi.fn>;
      setTaskTitle: ReturnType<typeof vi.fn>;
      setTaskOverrides: ReturnType<typeof vi.fn>;
      setDraftSelection: ReturnType<typeof vi.fn>;
      requestTaskPrompts: ReturnType<typeof vi.fn>;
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

  state.outbox.all.mockImplementation(() => [...state.outboxEntries]);
  state.outbox.add.mockImplementation((...additions: OutboxEntry[]) => {
    for (const entry of additions) {
      state.outboxEntries = state.outboxEntries.filter(
        (candidate) =>
          candidate.nonce !== entry.nonce &&
          !(
            candidate.tid === entry.tid &&
            candidate.recoveredDraft !== undefined &&
            entry.recoveredDraft !== undefined
          ),
      );
      state.outboxEntries.push(entry);
    }
    for (const listener of state.outboxListeners) listener();
    return true;
  });
  state.outbox.remove.mockImplementation((nonce: string) => {
    state.outboxEntries = state.outboxEntries.filter(
      (entry) => entry.nonce !== nonce,
    );
    for (const listener of state.outboxListeners) listener();
  });
  state.outbox.acceptSend.mockImplementation((tid: number, nonce: string) => {
    const previous = state.outboxEntries;
    state.outboxEntries = previous.filter(
      (entry) =>
        entry.tid !== tid ||
        entry.nonce !== nonce ||
        entry.recoveredDraft !== undefined ||
        entry.cancelledWithAttachments,
    );
    if (previous.length !== state.outboxEntries.length) {
      for (const listener of state.outboxListeners) listener();
    }
  });
  state.outbox.acknowledgeDraft.mockImplementation(
    (tid: number, nonce: string) => {
      state.outboxEntries = state.outboxEntries.filter(
        (entry) =>
          entry.tid !== tid ||
          entry.nonce !== nonce ||
          entry.recoveredDraft === undefined,
      );
    },
  );
  state.outbox.removeForTask.mockImplementation(
    (tid: number, keepRecoveredDraft = false) => {
      state.outboxEntries = state.outboxEntries.filter(
        (entry) =>
          entry.tid !== tid ||
          (keepRecoveredDraft && entry.recoveredDraft !== undefined),
      );
    },
  );
  state.outbox.hasTask.mockImplementation((tid: number) =>
    state.outboxEntries.some((entry) => entry.tid === tid),
  );
  state.outbox.byTid.mockImplementation((tid: number) =>
    state.outboxEntries.filter((entry) => entry.tid === tid),
  );
  state.outbox.hiddenDraftImageIds.mockImplementation((tid: number) => {
    const ids = new Set<string>();
    for (const entry of state.outbox.byTid(tid) as OutboxEntry[]) {
      if (!isPendingSend(entry) || !Array.isArray(entry.content)) continue;
      for (const block of entry.content as ContentBlock[]) {
        if (block.type === "draft_image") ids.add(block.id!);
      }
    }
    return ids;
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
    onControlMessage:
      | ((message: ControlMessage, ownDraftEcho?: true) => void)
      | null = null;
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
    readonly createTask = vi.fn();
    readonly deleteTask = vi.fn();
    readonly setTaskTitle = vi.fn();
    readonly setTaskOverrides = vi.fn();
    readonly setDraftSelection = vi.fn();
    readonly requestTaskPrompts = vi.fn();
    readonly requestTaskSettings = vi.fn();
    readonly setEntryPoint = vi.fn();
    readonly setAgentName = vi.fn();
    readonly setTaskType = vi.fn<Connection["setTaskType"]>();
    readonly saveDraft = vi.fn();
    readonly removeDraftImages = vi.fn();
    readonly sendMessage = vi.fn<Connection["sendMessage"]>(() => true);
    readonly sendSuggestionOutcome =
      vi.fn<Connection["sendSuggestionOutcome"]>();
    readonly requestTaskTypes = vi.fn();
    readonly requestHistory = vi.fn(() => true);
    readonly sendAgentDialogResponse = vi.fn();
    readonly sendAskUserResponse = vi.fn();

    constructor() {
      testState.connection = this;
    }
  }

  return { Connection: MockConnection };
});

vi.mock("./outbox", async (importOriginal) => {
  const actual = await importOriginal<typeof import("./outbox")>();
  return {
    ...actual,
    outbox: new Proxy(testState.outbox, {
      get(mock, method): unknown {
        return Reflect.get(
          testState.useRealOutbox ? actual.outbox : mock,
          method,
        );
      },
    }),
  };
});

import {
  getLiveTaskForTest,
  useDraftComposer,
  useTaskManager,
} from "./useSessionManager";

type ManagerUnderTest = TaskManager & { draftView: DraftView | null };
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

function serverStatus(initialEvents = 500): ControlMessage {
  return {
    type: "server_status",
    protocol_fingerprint: PROTOCOL_FINGERPRINT,
    dev_mode: false,
    build_id: "",
    ui: {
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
  connection.onControlMessage?.({ type: "task_history_end", tid });
}

async function subscribeToOrdinaryHistory(
  connection: NonNullable<typeof testState.connection>,
  tid: number,
): Promise<void> {
  await act(() => connection.onControlMessage?.(workspaceCatalog()));
  const previousTid = testState.route.tid;
  testState.route.tid = String(tid);
  await renderManager();
  await act(() => {
    replyWithEmptyHistory(connection, tid);
  });
  testState.route.tid = previousTid;
  await renderManager();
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
): ControlMessage {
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
    draftView.onSubmit("submit before acknowledgement", []);
  });
  expect(testState.connection!.createTask).toHaveBeenCalledWith(
    "source",
    "/source-project",
    "entry",
    [{ type: "text", text: "submit before acknowledgement" }],
    undefined,
    "submission-uuid",
  );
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
      undefined,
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
    testState.connection!.onControlMessage?.({
      type: "task_updated",
      task: persistedSnapshot(71, ""),
    });
  });
  const connection = testState.connection!;
  await act(() => {
    connection.onControlMessage?.({
      type: "task_write_result",
      tid: 71,
      correlation_id: requireWriteId(connection.saveDraft.mock.lastCall![3]),
    });
  });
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
      undefined,
      undefined,
      correlationId,
    );
  });
  return correlationId;
}

function activeSnapshot(tid: number): TaskSnapshotEntry {
  return taskListEntry({
    capabilities: testTaskCapabilities,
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
  });
}

function persistedSnapshot(
  tid: number,
  draft = "persisted draft B",
): TaskSnapshotEntry {
  return taskListEntry({
    capabilities: testTaskCapabilities,
    tid,
    child_count: 0,
    browse_only: false,
    alive: false,
    resumable: false,
    input_state: "stopped" as const,
    agent_bound: false,
    isProcessing: false,
    status: "pending",
    workspace: "source",
    project_path: "/source-project",
    draft,
    task_type: "blank",
    entry_point: "entry",
    agent_name: "agent",
  });
}

function tasksList(
  tasks: TaskSnapshotEntry[],
  complete = true,
): ControlMessage {
  return { type: "tasks_list", complete, tasks };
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
    connection.onControlMessage?.(
      tasksList([
        {
          ...activeSnapshot(tid),
          isProcessing: false,
          draft,
        },
      ]),
    );
  });
  const task = manager!.getByTid(tid);
  if (!task) throw new Error("Expected seeded ordinary task");
  return { connection, task };
}

async function seedPreCatalogPersistedDraft(
  snapshot: TaskSnapshotEntry,
): Promise<DraftViewSnapshot> {
  testState.route.tid = String(snapshot.tid);
  await renderManager();
  const connection = testState.connection!;
  await act(() => {
    connection.onControlMessage?.(workspaceCatalog());
    connection.onControlMessage?.(globalTaskTypes("entry", "global-type"));
    connection.onControlMessage?.(agents("agent"));
    testState.uuid = `pre-catalog-${snapshot.tid}-uuid`;
    connection.onControlMessage?.({
      type: "tasks_list",
      complete: true,
      tasks: [snapshot],
    } satisfies ControlMessage);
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
  testState.connection!.onControlMessage?.({
    type: "task_updated",
    task: persistedSnapshot(tid, ""),
  });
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

function rejectSubmission(correlationId: string, tid?: number) {
  testState.connection!.onControlMessage?.({
    type: "cydo/submission_rejected",
    correlation_id: correlationId,
    ...(tid === undefined ? {} : { tid }),
    kind: "delivery_failed",
    reason: "Agent rejected the submission",
  });
}

type MockSocket = NonNullable<typeof testState.connection>;

const observeInvalidation = vi.fn<(socket: MockSocket, tid: number) => void>();

function historyError(socket: MockSocket, tid: number) {
  observeInvalidation(socket, tid);
  socket.onControlMessage?.({
    type: "error",
    tid,
    operation: "request_history",
    message: "Task history is unavailable",
  });
}

function rejectAdmission(socket: MockSocket, tid: number, nonce: string) {
  socket.onControlMessage?.({
    type: "cydo/submission_rejected",
    tid,
    correlation_id: nonce,
    kind: "validation",
    reason: "Request task history before sending a message",
  });
}

function assertWire(socket: MockSocket, tid: number, ...nonces: string[]) {
  expectSendWireOrder(
    socket,
    new Map([[tid, nonces]]),
    observeInvalidation.mock.calls.flatMap(([source, tid], index) =>
      source === socket
        ? [{ tid, order: observeInvalidation.mock.invocationCallOrder[index]! }]
        : [],
    ),
  );
}

describe("submission acknowledgement routing", () => {
  beforeEach(() => {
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
    observeInvalidation.mockClear();
    testState.outboxEntries = [];
    for (const method of Object.values(testState.outbox)) method.mockClear();
    manager = null;
    showDraftComposer = false;
    renderOrdinaryComposer = undefined;
    root = document.createElement("div");
    imageStore = createControlledImageStore();
    draftImageUploads = createDraftImageUploads(
      vi.fn<DraftImageUploader>(() => new Promise(() => {})),
    );
  });

  afterEach(async () => {
    await act(() => {
      render(null, root);
    });
    if (testState.useRealOutbox) {
      outbox.removeForTask(901);
      localStorage.removeItem("cydo.outbox.v1");
      localStorage.removeItem("cydo.outbox.accepted-draft-images.v1");
      testState.useRealOutbox = false;
    }
    vi.useRealTimers();
    testState.hidden = true;
    testState.animationFrames.clear();
  });

  it("updates the sidebar when a snapshot only requests End", async () => {
    await bootstrapProject();
    const snapshot = activeSnapshot(42);
    await act(() => {
      testState.connection!.onControlMessage?.(tasksList([snapshot]));
    });
    const store = (await renderManager()).store;
    const before = store.projectTid(42, sidebarRow);
    expect(before?.statusClass).toBe("processing");

    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "task_updated",
        task: { ...snapshot, end_requested: true },
      });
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
            input_state: "stopped" as const,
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

  it("reconciles a harness receipt by native UUID alone", async () => {
    const { connection } = await seedOrdinaryTask(42);
    const nativeUuid = "a32a27af-7cc1-429d-888d-637c6cfcf9dd";
    const event = {
      type: "item/started",
      item_id: "harness-user",
      item_type: "user_message",
      content: [{ type: "text", text: "harness prompt" }],
    } satisfies AgnosticEvent;
    const receipt = (seq: number, base: number | null) =>
      connection.onUnconfirmedUserMessage?.(
        42,
        event,
        undefined,
        nativeUuid,
        false,
        seq,
        undefined,
        base,
      );

    await act(() => {
      receipt(1, null);
    });

    const messages = manager!.getByTid(42)?.messages;
    expect(messages).toMatchObject([
      { type: "user", isProvisional: true, nativeSubmissionUuid: nativeUuid },
    ]);
    expect(messages?.[0]?.uuid).toBeUndefined();
    expect(messages?.[0]?.nonce).toBeUndefined();

    await act(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        42,
        {
          ...event,
          uuid: nativeUuid,
          is_replay: true,
        },
        2,
        undefined,
        { base: 1, echoPending: true },
      );
    });
    const echoed = manager!.getByTid(42)!.messages.map((message) => ({
      id: message.id,
      uuid: message.uuid,
      pending: message.pending,
    }));
    expect(echoed).toMatchObject([{ uuid: nativeUuid }]);
    await act(() => {
      receipt(3, 2);
    });
    expect(manager!.getByTid(42)!.messages).toMatchObject(echoed);
    expect(testState.outbox.acceptSend).not.toHaveBeenCalled();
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

  it("retires a composition cleared before its creation timer", async () => {
    await bootstrapProject();
    const initial = (await renderManager()).draftView;
    if (initial?.kind !== "resolved") throw new Error("Missing editor");

    await act(() => {
      initial.onTextChange("discard before the create timer");
      initial.onTextChange("");
    });
    const successor = (await renderManager()).draftView;
    expect(successor).toMatchObject({ text: "", remoteTid: null });
    expect(successor?.viewKey).not.toBe(initial.viewKey);
    expect(testState.connection!.createTask).not.toHaveBeenCalled();
    expect(testState.connection!.saveDraft).not.toHaveBeenCalled();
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
      testState.connection!.onControlMessage?.(
        tasksList(
          Array.from({ length: 160 }, (_, index) => ({
            ...activeSnapshot(index + 1),
            project_path: projects[index % projects.length]!.path,
          })),
        ),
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
      connection.onControlMessage?.(tasksList([root], false));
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
      connection.onControlMessage?.(tasksList([], false));
      connection.onControlMessage?.(tasksList([child], true));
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
      connection.onControlMessage?.(
        tasksList([activeSnapshot(1), activeSnapshot(2)]),
      );
    });
    expect(connection.requestHistory).toHaveBeenCalledWith(1, "", 500, 0);
    expect((await renderManager()).getByTid(1)?.historyLoaded).toBe(false);

    testState.route.tid = "2";
    await renderManager();
    expect(connection.requestHistory).toHaveBeenCalledWith(2, "", 500, 0);

    await act(() => {
      connection.onControlMessage?.({ type: "task_deleted", tid: 1 });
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
      connection.onControlMessage?.(tasksList([activeSnapshot(1)], false));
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
      connection.onControlMessage?.(tasksList([], true));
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
      connection.onControlMessage?.(tasksList([first], false));
    });
    expect(() =>
      connection.onControlMessage?.(tasksList([first], false)),
    ).toThrow("duplicate tid");
    expect(manager!.getByTid(1)).toBeDefined();

    const malformed = {
      type: "tasks_list",
      complete: false,
      tasks: {},
    } as unknown as ControlMessage;
    expect(() => connection.onControlMessage?.(malformed)).toThrow(
      "Invalid tasks list packet",
    );

    const invalid = {
      type: "tasks_list",
      complete: false,
      tasks: [{ ...activeSnapshot(2), child_count: -1 }],
    } as unknown as ControlMessage;
    expect(() => connection.onControlMessage?.(invalid)).toThrow(
      "Invalid tasks list entry",
    );
    expect(manager!.getByTid(2)).toBeUndefined();

    const invalidTid = {
      type: "tasks_list",
      complete: false,
      tasks: [{ ...activeSnapshot(3), tid: 0 }],
    } as unknown as ControlMessage;
    expect(() => connection.onControlMessage?.(invalidTid)).toThrow(
      "Invalid tasks list entry",
    );
    expect(manager!.getByTid(3)).toBeUndefined();

    expect(() =>
      connection.onControlMessage?.(
        tasksList([activeSnapshot(4), activeSnapshot(4)], false),
      ),
    ).toThrow("duplicate tid");
    expect(manager!.getByTid(4)).toBeUndefined();

    await act(() => {
      connection.onControlMessage?.(tasksList([activeSnapshot(5)], true));
    });
    expect(() =>
      connection.onControlMessage?.(tasksList([activeSnapshot(6)], false)),
    ).toThrow("after completion");
    expect(manager!.getByTid(6)).toBeUndefined();
  });

  it.each([
    [
      "a missing alive flag",
      (entry: TaskSnapshotEntry): Record<string, unknown> => {
        const { alive: _alive, ...withoutAlive } = entry;
        return withoutAlive;
      },
    ],
    [
      "a non-boolean resumable flag",
      (entry: TaskSnapshotEntry): Record<string, unknown> => ({
        ...entry,
        resumable: "false",
        agent_bound: false,
      }),
    ],
    [
      "a missing browse_only flag",
      (entry: TaskSnapshotEntry): Record<string, unknown> => {
        const { browse_only: _browseOnly, ...withoutBrowseOnly } = entry;
        return withoutBrowseOnly;
      },
    ],
    [
      "a non-boolean browse_only flag",
      (entry: TaskSnapshotEntry): Record<string, unknown> => ({
        ...entry,
        browse_only: "false",
      }),
    ],
    [
      "a non-boolean isProcessing flag",
      (entry: TaskSnapshotEntry): Record<string, unknown> => ({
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
        type: "tasks_list",
        complete: false,
        tasks: [first, invalidate(second)],
      } as unknown as ControlMessage;

      expect(() => connection.onControlMessage?.(malformed)).toThrow(
        "Invalid tasks list entry",
      );
      expect((await renderManager()).getByTid(first.tid)).toBeUndefined();
      expect(manager!.getByTid(second.tid)).toBeUndefined();

      await act(() => {
        connection.onControlMessage?.(tasksList([first, second]));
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
    const invalid = {
      type: "tasks_list",
      complete: false,
      tasks: [{ ...activeSnapshot(23), ...overrides }],
    } as unknown as ControlMessage;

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

    connection.onControlMessage?.(tasksList([activeSnapshot(24)]));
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
      connection.onControlMessage?.(tasksList([task], false));
    });
    expect((await renderManager()).getByTid(task.tid)).toBeDefined();

    await act(() => {
      connection.onStatusChange?.("disconnected");
    });
    expect((await renderManager()).getByTid(task.tid)).toBeUndefined();

    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(tasksList([task]));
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
        testState.outboxEntries = [];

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
          receive(tasksList([activeSnapshot(1), activeSnapshot(2)]));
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
          tid: 2,
        });

        expect(manager!.getByTid(2)?.uuid).not.toBe(beforeUuid);
        expect(manager!.getByTid(2)?.resume).toBeUndefined();
        expect(connection.requestHistory).not.toHaveBeenCalled();
      });

      it("preserves the stash when no invalidation arrives before close", async () => {
        const { connection, receive, beforeUuid, checkpoint } =
          await seedAdoptedTask(2);

        await closeAndReconnect(connection, receive);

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
        receive({ type: "task_updated", task: persistedSnapshot(71, "") });
      });

      expect(connection.deleteTask.mock.calls).toEqual([[71]]);
      expect(manager!.getByTid(71)).toBeUndefined();
      await act(() => {
        receive({ type: "task_deleted", tid: 71 });
      });
      expect(testState.outbox.removeForTask).toHaveBeenCalledWith(71);
      expect(manager!.getByTid(71)).toBeUndefined();
    },
  );

  it("cleans up an outbox-only task deleted before the catalog completes", async () => {
    await renderManager();
    const receive = testState.connection!.onControlMessage!;
    await act(() => {
      receive(tasksList([], false));
    });
    testState.outboxEntries = [
      { tid: 71, nonce: "queued-send", content: [], createdAt: 0 },
    ];
    await act(() => {
      receive({ type: "task_deleted", tid: 71 });
    });
    expect(manager!.tasksLoaded).toBe(false);
    expect(manager!.getByTid(71)).toBeUndefined();
    expect(testState.outboxEntries).toEqual([]);
  });

  it("uses the later list row after a live upsert for an unlisted task", async () => {
    await renderManager();
    const receive = testState.connection!.onControlMessage!;
    await act(() => {
      receive(tasksList([activeSnapshot(1)], false));
      receive({
        type: "task_updated",
        task: {
          ...activeSnapshot(2),
          title: "Live title",
          draft: "Live draft",
        },
      });
    });
    expect(manager!.getByTid(2)).toMatchObject({
      title: "Live title",
      serverDraft: "Live draft",
    });

    await act(() => {
      receive(
        tasksList([
          { ...activeSnapshot(2), title: "List title", draft: "List draft" },
        ]),
      );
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
    { type: "task_deleted", tid: 2 },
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
  ])(
    "ignores $type for an unknown task while receiving the catalog",
    async (frame) => {
      await renderManager();
      const connection = testState.connection!;
      const receive = connection.onControlMessage!;
      await act(() => {
        receive(tasksList([activeSnapshot(1)], false));
      });
      const task = manager!.getByTid(1);
      testState.outboxEntries = [
        {
          tid: 3,
          nonce: "unrelated-outbox",
          content: [{ type: "text", text: "Queued while offline" }],
          createdAt: 0,
        },
      ];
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
      expect(testState.outbox.removeForTask).not.toHaveBeenCalled();
      expect(testState.outboxEntries.map(({ nonce }) => nonce)).toEqual([
        "unrelated-outbox",
      ]);
    },
  );

  it("retires a listed task deleted before the catalog completes", async () => {
    await renderManager();
    const connection = testState.connection!;
    const receive = connection.onControlMessage!;
    testState.outboxEntries = [
      {
        tid: 2,
        nonce: "deleted-task-outbox",
        content: [{ type: "text", text: "Must not replay" }],
        createdAt: 0,
      },
    ];

    await act(() => {
      receive(tasksList([activeSnapshot(2)], false));
    });
    expect(manager!.getByTid(2)).toBeDefined();
    expect(testState.outboxEntries).toHaveLength(1);
    await act(() => {
      receive({ type: "task_deleted", tid: 2 });
    });
    expect(manager!.getByTid(2)).toBeUndefined();
    expect(manager!.tasksLoaded).toBe(false);
    await act(() => {
      receive(tasksList([]));
    });

    expect(manager!.getByTid(2)).toBeUndefined();
    expect(manager!.tasksLoaded).toBe(true);
    expect(testState.outboxEntries).toEqual([]);
    expect(connection.sendMessage).not.toHaveBeenCalled();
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
    testState.outboxEntries = [];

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

  it("consumes a stashed task once when task_updated precedes its list row", async () => {
    const { connection, receive, beforeUuid } = await seedStashedReconnect(2);

    await act(() => {
      receive({
        type: "task_updated",
        task: { ...activeSnapshot(2), title: "Live title" },
      });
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
      const liveUpdate: ControlMessage = {
        type: "task_updated",
        task: activeSnapshot(2),
      };
      const reload: ControlMessage = {
        type: "task_reload",
        tid: 2,
        reason: "exit",
      };
      const deleted: ControlMessage = { type: "task_deleted", tid: 2 };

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
        const { connection, receive, beforeUuid } =
          await seedStashedReconnect(2);

        await receiveAndReconnect(connection, receive, frames);

        expect(manager!.getByTid(2)?.uuid).not.toBe(beforeUuid);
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

  it("defers outbox reconciliation until a terminal packet proves the task set", async () => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
    });
    testState.outboxEntries = [
      {
        tid: 91,
        nonce: "later-packet-outbox",
        content: [{ type: "text", text: "arrives later" }],
        createdAt: 0,
      },
    ];

    await act(() => {
      connection.onControlMessage?.(tasksList([], false));
    });
    await renderManager();
    expect(testState.outbox.remove).not.toHaveBeenCalled();
    expect(connection.sendMessage).not.toHaveBeenCalled();

    await act(() => {
      connection.onControlMessage?.(tasksList([activeSnapshot(91)], true));
    });
    await renderManager();
    await act(() => {
      replyWithEmptyHistory(connection, 91);
    });
    expect(connection.sendMessage).toHaveBeenCalledWith(
      91,
      [{ type: "text", text: "arrives later" }],
      "later-packet-outbox",
    );
    expect(testState.outbox.remove).not.toHaveBeenCalled();
  });

  it("does not surface an unmatched submission rejection to the user", async () => {
    await renderManager();

    expect(testState.connection!.onControlMessage).not.toBeNull();
    await act(() => {
      testState.connection!.onControlMessage!({
        type: "cydo/submission_rejected",
        correlation_id: "submission-uuid",
        tid: 17,
        kind: "delivery_failed",
        reason: "Agent session closed before accepting message submission",
      } satisfies ControlMessage);
    });

    expect(manager!.serverError).toBeNull();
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
    historyError(connection, tid);
    expect(testState.animationFrames.size).toBe(1);

    testState.uuid = "quick-second-send";
    await act(() => {
      manager!.send(task.uuid, "Second");
    });
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);
    expect(connection.sendMessage.mock.calls.map((call) => call[2])).toEqual([
      "quick-first-send",
      "quick-second-send",
    ]);
    await flushAnimationFrames();
    replyWithEmptyHistory(connection, tid);
    await flushAnimationFrames();
    expect(connection.sendMessage).toHaveBeenCalledTimes(2);
    assertWire(connection, tid, "quick-first-send", "quick-second-send");
  });

  it("keeps the replacement request when an older history request fails", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid);
    testState.hidden = false;
    testState.uuid = "before-reload";
    await act(() => {
      manager!.send(task.uuid, "First");
    });
    observeInvalidation(connection, tid);
    connection.onControlMessage?.({ type: "task_reload", tid, reason: "exit" });
    await flushAnimationFrames();
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);

    historyError(connection, tid);
    testState.uuid = "after-reload";
    await act(() => {
      manager!.send(task.uuid, "Second");
    });
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);
    expect(connection.sendMessage.mock.calls.map((call) => call[2])).toEqual([
      "before-reload",
      "after-reload",
    ]);

    replyWithEmptyHistory(connection, tid);
    await flushAnimationFrames();
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);
  });

  it("does not resend an already written nonce when reloads surround a history reply", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid);
    testState.hidden = false;
    testState.uuid = "queued-across-reloads";
    await act(() => {
      manager!.send(task.uuid, "Wait for the latest history");
    });
    expect(connection.requestHistory).toHaveBeenCalledTimes(1);
    expect(connection.sendMessage).toHaveBeenCalledTimes(1);

    const reload = () => {
      observeInvalidation(connection, tid);
      connection.onControlMessage?.({
        type: "task_reload",
        tid,
        reason: "exit",
      });
    };
    reload();
    replyWithEmptyHistory(connection, tid);
    reload();
    expect(testState.animationFrames.size).toBe(1);
    await flushAnimationFrames();

    expect(connection.requestHistory).toHaveBeenCalledTimes(3);
    replyWithEmptyHistory(connection, tid);
    replyWithEmptyHistory(connection, tid);
    await flushAnimationFrames();
    expect(connection.sendMessage).toHaveBeenCalledTimes(1);
    assertWire(connection, tid, "queued-across-reloads");
  });

  it("replays earlier unacknowledged sends before newer declined writes", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid);
    testState.uuid = "earlier";
    await act(() => {
      manager!.send(task.uuid, "A");
    });
    replyWithEmptyHistory(connection, tid);

    testState.uuid = "later";
    connection.sendMessage.mockReturnValueOnce(false);
    await act(() => {
      manager!.send(task.uuid, "B");
    });
    expect(connection.sendMessage.mock.calls.map((call) => call[2])).toEqual([
      "earlier",
      "later",
    ]);
    expect(testState.outboxEntries.map((entry) => entry.nonce)).toEqual([
      "earlier",
      "later",
    ]);

    assertWire(connection, tid, "earlier", "later");

    connection.sendMessage.mockClear();
    connection.requestHistory.mockClear();
    await act(() => connection.onStatusChange?.("disconnected"));
    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(serverStatus());
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(tasksList([activeSnapshot(tid)]));
    });
    expect(connection.sendMessage.mock.calls.map((call) => call[2])).toEqual([
      "earlier",
      "later",
    ]);
    await act(() => {
      replyWithEmptyHistory(connection, tid);
    });
    expect(connection.sendMessage).toHaveBeenCalledTimes(2);
    assertWire(connection, tid, "earlier", "later");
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
    expect(manager!.getByTid(tid)?.historyLoaded).toBe(true);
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
    expect(connection.sendMessage).not.toHaveBeenCalled();
  });

  it("restores the controlled editor on server rejection after a failed history request", async () => {
    const view = await prepareEditableDraft();
    const connection = testState.connection!;
    const image = seedEditorImage(view.editorId);
    testState.uuid = "first-controlled-send";
    await act(() => {
      view.onSubmit(view.text, [storedDraftImage]);
    });
    expect(manager!.draftView?.lifecycle).toBe("submitting");
    expect(connection.requestHistory).toHaveBeenCalledTimes(1);
    expect(connection.sendMessage).toHaveBeenCalledTimes(1);

    await act(() => {
      historyError(connection, 71);
    });
    expect(manager!.draftView?.lifecycle).toBe("submitting");
    await act(() => {
      rejectAdmission(connection, 71, "first-controlled-send");
    });
    const recovered = manager!.draftView;
    expect(recovered).toMatchObject({
      editorId: view.editorId,
      lifecycle: "present",
      disabled: false,
      text: view.text,
    });
    if (recovered?.kind !== "resolved")
      throw new Error("Missing recovered editor");
    expect(imageStore.entries.get(view.editorId)).toBe(image);
    expect(image.images).toHaveLength(1);
    expect(testState.outboxEntries).toMatchObject([
      { nonce: "first-controlled-send", cancelledWithAttachments: true },
    ]);

    testState.uuid = "retried-controlled-send";
    await act(() => {
      manager!.dismissServerError();
      recovered.onSubmit(view.text, [storedDraftImage]);
    });
    expect(connection.requestHistory).toHaveBeenCalledTimes(2);
    expect(connection.sendMessage).toHaveBeenCalledTimes(2);
    await act(() => {
      replyWithEmptyHistory(connection, 71);
    });
    expect(connection.sendMessage.mock.calls.slice(1)).toEqual([
      [
        71,
        [
          { type: "text", text: view.text },
          { type: "draft_image", id: "image" },
        ],
        "retried-controlled-send",
      ],
    ]);
    assertWire(
      connection,
      71,
      "first-controlled-send",
      "retried-controlled-send",
    );
  });

  it.each(["receipt", "validation rejection"] as const)(
    "replays a persisted send after remount and leaves it settled after a %s",
    async (outcome) => {
      const tid = 42;
      const nonce = "pending-across-page-reload";
      const text = "persisted across page reload";
      const { connection: origin, task } = await seedOrdinaryTask(tid);
      testState.uuid = nonce;
      await act(() => {
        manager!.send(task.uuid, text);
      });
      expect(origin.sendMessage).toHaveBeenCalledExactlyOnceWith(
        tid,
        [{ type: "text", text }],
        nonce,
      );
      assertWire(origin, tid, nonce);

      const remount = async () => {
        await act(() => {
          render(null, root);
        });
        const { connection } = await seedOrdinaryTask(tid, "");
        await act(() => connection.onControlMessage?.(workspaceCatalog()));
        return connection;
      };
      const replay = await remount();
      expect(replay.sendMessage).toHaveBeenCalledExactlyOnceWith(
        tid,
        [{ type: "text", text }],
        nonce,
      );
      await act(() => {
        replyWithEmptyHistory(replay, tid);
      });
      await act(() => {
        if (outcome === "receipt") acceptSubmission(tid, nonce, text, replay);
        else rejectAdmission(replay, tid, nonce);
      });
      expect(testState.outboxEntries.filter(isPendingSend)).toEqual([]);
      if (outcome === "validation rejection") {
        expect(replay.saveDraft).toHaveBeenCalledExactlyOnceWith(
          tid,
          text,
          "recovery",
          expect.any(String),
        );
      }
      expect(replay.sendMessage).toHaveBeenCalledTimes(1);
      assertWire(replay, tid, nonce);

      const next = await remount();
      testState.route.tid = String(tid);
      await renderManager();
      await act(() => {
        replyWithEmptyHistory(next, tid);
      });
      expect(next.requestHistory).toHaveBeenCalledTimes(1);
      expect(next.sendMessage).not.toHaveBeenCalled();
      assertWire(next, tid, nonce);
    },
  );

  it("retries a declined persisted send on the same socket before writing the next send", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid);
    testState.uuid = "declined";
    connection.sendMessage
      .mockReturnValueOnce(false)
      .mockReturnValueOnce(false);
    await act(() => {
      manager!.send(task.uuid, "First");
    });
    expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
      tid,
      [{ type: "text", text: "First" }],
      "declined",
    );
    expect(
      testState.outboxEntries.filter(isPendingSend).map((entry) => entry.nonce),
    ).toEqual(["declined"]);

    testState.uuid = "next";
    await act(() => {
      manager!.send(task.uuid, "Second");
    });
    expect(connection.sendMessage.mock.calls.map((call) => call[2])).toEqual([
      "declined",
      "declined",
    ]);
    expect(
      testState.outboxEntries.filter(isPendingSend).map((entry) => entry.nonce),
    ).toEqual(["declined", "next"]);

    testState.uuid = "latest";
    await act(() => {
      manager!.send(task.uuid, "Third");
    });
    expect(connection.sendMessage.mock.calls.map((call) => call[2])).toEqual([
      "declined",
      "declined",
      "declined",
      "next",
      "latest",
    ]);
    await act(() => {
      replyWithEmptyHistory(connection, tid);
    });
    expect(connection.sendMessage).toHaveBeenCalledTimes(5);
    assertWire(connection, tid, "declined", "next", "latest");
  });

  describe("with an already-connected peer tab", () => {
    const storageKey = "cydo.outbox.v1";
    let peerRoot: HTMLDivElement;
    let peer: TaskManager;
    let peerSocket: MockSocket;
    let sharedOutbox: (typeof import("./outbox"))["outbox"];
    let usePeerTaskManager: typeof useTaskManager;
    let restoreOutbox: () => void;

    function PeerProbe() {
      peer = usePeerTaskManager(() => {});
      return null;
    }

    async function visitPeer(tid?: number) {
      const route = tid === undefined ? "/" : `/source/project/task/${tid}`;
      await act(() => {
        render(
          h(TestRoute.Provider, { value: route }, h(PeerProbe, {})),
          peerRoot,
        );
      });
    }

    beforeEach(async () => {
      ({ outbox: sharedOutbox } =
        await vi.importActual<typeof import("./outbox")>("./outbox"));
      const methods = Object.keys(
        testState.outbox,
      ) as (keyof typeof testState.outbox)[];
      const implementations = methods.map((key) =>
        testState.outbox[key].getMockImplementation(),
      );
      restoreOutbox = () => {
        methods.forEach((key, index) => {
          testState.outbox[key].mockImplementation(implementations[index]!);
        });
        localStorage.removeItem(storageKey);
      };
      for (const key of methods) {
        const mock: ReturnType<typeof vi.fn> = testState.outbox[key];
        mock.mockImplementation(sharedOutbox[key]);
      }
      // Each browser tab loads its own module-level task index.
      vi.resetModules();
      ({ useTaskManager: usePeerTaskManager } =
        await import("./useSessionManager"));
      peerRoot = document.createElement("div");
      await visitPeer();
      peerSocket = testState.connection!;
      await act(() => peerSocket.onControlMessage?.(workspaceCatalog()));
    });

    afterEach(async () => {
      await act(() => {
        render(null, peerRoot);
      });
      restoreOutbox();
    });

    it.each(["before", "after"] as const)(
      "leaves recovery with the origin when the peer visits %s rejection",
      async (when) => {
        const tid = 71;
        const nonce = "rejected-controlled-send";
        const view = await prepareEditableDraft();
        const origin = testState.connection!;
        const image = seedEditorImage(view.editorId);
        await act(() =>
          peerSocket.onControlMessage?.(
            tasksList([
              {
                ...activeSnapshot(tid),
                draft: "peer's existing draft",
                isProcessing: false,
              },
            ]),
          ),
        );
        const peerTask = peer.getByTid(tid)!;
        peer.ordinaryDraftStore.ensure(peerTask.uuid, "peer's existing draft");

        testState.uuid = nonce;
        await act(() => {
          view.onSubmit(view.text, [storedDraftImage]);
        });
        expect(origin.sendMessage).toHaveBeenCalledTimes(1);
        await act(() => {
          historyError(origin, tid);
        });
        expect(manager!.draftView?.lifecycle).toBe("submitting");

        if (when === "before") {
          await visitPeer(tid);
          await act(() => {
            replyWithEmptyHistory(peerSocket, tid);
          });
          expect(peerSocket.sendMessage).toHaveBeenCalledExactlyOnceWith(
            tid,
            origin.sendMessage.mock.calls[0]![1],
            nonce,
          );
        }
        await act(() => {
          rejectAdmission(origin, tid, nonce);
        });
        expect(manager!.draftView).toMatchObject({
          editorId: view.editorId,
          lifecycle: "present",
          text: view.text,
        });
        const recoveredImages = imageStore.entries.get(view.editorId)?.images;
        expect(recoveredImages).toHaveLength(1);
        expect(recoveredImages).toEqual(image.images);
        expect(sharedOutbox.all().filter(isPendingSend)).toEqual([]);

        if (when === "before") {
          await act(() => {
            rejectAdmission(peerSocket, tid, nonce);
          });
        } else {
          await visitPeer(tid);
          await act(() => {
            replyWithEmptyHistory(peerSocket, tid);
          });
          expect(peerSocket.requestHistory).toHaveBeenCalledTimes(1);
          expect(peerSocket.sendMessage).not.toHaveBeenCalled();
        }
        expect(peer.ordinaryDraftStore.read(peerTask.uuid)).toBe(
          "peer's existing draft",
        );
        expect(peerSocket.saveDraft).not.toHaveBeenCalled();
        expect(peer.serverError).toBeNull();
        assertWire(origin, tid, nonce);
        assertWire(peerSocket, tid, nonce);
      },
    );

    it("writes a shared pending send once on revisit after the origin closes", async () => {
      const tid = 42;
      const nonce = "shared-unwritten-send";
      const text = "Send from the closed tab";
      await act(() =>
        peerSocket.onControlMessage?.(
          tasksList([
            {
              ...activeSnapshot(tid),
              isProcessing: false,
            },
          ]),
        ),
      );
      await visitPeer(tid);
      await act(() => {
        replyWithEmptyHistory(peerSocket, tid);
      });
      await visitPeer();
      const { connection: origin, task } = await seedOrdinaryTask(tid);
      testState.uuid = nonce;
      origin.sendMessage.mockReturnValueOnce(false);
      await act(() => {
        manager!.send(task.uuid, text);
      });
      expect(origin.sendMessage).toHaveBeenCalledTimes(1);
      expect(sharedOutbox.all().filter(isPendingSend)).toMatchObject([
        { tid, nonce },
      ]);
      expect(peerSocket.sendMessage).not.toHaveBeenCalled();
      await act(() => {
        render(null, root);
      });

      await visitPeer(tid);
      expect(peerSocket.sendMessage).toHaveBeenCalledExactlyOnceWith(
        tid,
        [{ type: "text", text }],
        nonce,
      );
      expect(peerSocket.requestHistory).toHaveBeenCalledTimes(1);
      await act(() => {
        acceptSubmission(tid, nonce, text, peerSocket);
      });
      expect(sharedOutbox.all()).toEqual([]);
      expect(peerSocket.sendMessage).toHaveBeenCalledTimes(1);
      assertWire(origin, tid, nonce);
      assertWire(peerSocket, tid, nonce);
    });
  });

  it("keeps an acknowledged atomic create submitting until its user event", async () => {
    await prepareSubmittingDraft();

    await act(() => {
      acknowledgeSubmission(61);
    });

    expect(testState.navigate).toHaveBeenCalledWith(
      "/source/project/task/61",
      true,
    );
    expect(testState.connection!.requestHistory).not.toHaveBeenCalled();

    testState.route.tid = "61";
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "composition:submission-uuid",
      text: "submit before acknowledgement",
      lifecycle: "submitting",
      disabled: true,
    });
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.({
        type: "focus_hint",
        from_tid: 0,
        to_tid: 61,
      });
      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...activeSnapshot(61), draft: "" },
      });
    });
    expect(manager!.getByTid(61)?.isProcessing).toBe(true);
    expect(manager!.draftView).toMatchObject({
      lifecycle: "submitting",
      disabled: true,
    });

    await act(() => {
      connection.onControlMessage?.({
        type: "task_history_start",
        outline: [],
        tid: 61,
        total: 1,
        window_start: 0,
        history_length: 1,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
      connection.onTaskMessage?.(
        61,
        {
          type: "item/started",
          item_id: "history-prefix",
          item_type: "user_message",
          content: [{ type: "text", text: "History prefix" }],
        },
        0,
        0,
        { base: null },
      );
      connection.onControlMessage?.({ type: "task_history_end", tid: 61 });
    });
    expect(manager!.getByTid(61)?.historyLoaded).toBe(true);
    expect(manager!.getByTid(61)?.messages).toMatchObject([
      { content: [{ type: "text", text: "History prefix" }] },
    ]);

    await act(() => {
      acceptSubmission(
        61,
        "other-browser-nonce",
        "submit before acknowledgement",
      );
    });
    expect((await renderManager()).draftView?.lifecycle).toBe("submitting");
    expect(connection.createTask).toHaveBeenCalledTimes(1);
    expect(connection.sendMessage).not.toHaveBeenCalled();
    expect(connection.saveDraft).not.toHaveBeenCalled();

    await act(() => {
      acceptSubmission(61, "submission-uuid", "submit before acknowledgement");
    });
    expect(manager!.draftView).toBeNull();
    expect(manager!.getByTid(61)?.serverDraft ?? "").toBe("");
    await act(() => {
      connection.onControlMessage?.({
        type: "cydo/submission_duplicate",
        tid: 61,
        browser_nonce: "submission-uuid",
        correlation_id: "submission-uuid",
      });
    });
    expect(manager!.draftView).toBeNull();
    expect(connection.requestHistory).not.toHaveBeenCalled();
    expect(
      manager!.getByTid(61)?.messages.filter((row) => row.type === "user"),
    ).toMatchObject([
      { content: [{ type: "text", text: "History prefix" }] },
      { nonce: "other-browser-nonce" },
      { nonce: "submission-uuid" },
    ]);
    expect(testState.navigate).toHaveBeenCalledTimes(1);
  });

  it("publishes optimistic sends and new backend placeholders without mutating returned tasks", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid);
    await subscribeToOrdinaryHistory(connection, tid);
    manager!.store.forEachTask((task) => deepFreeze(task));

    const sentContent = [{ type: "text", text: "optimistic send" }];
    await act(() => {
      manager!.send(task.uuid, "optimistic send");
    });
    expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
      tid,
      sentContent,
      expect.any(String),
    );
    const sent = manager!.getByTid(tid)!;
    expect(sent.messages).toMatchObject([
      { type: "user", content: sentContent, pending: true },
    ]);
    manager!.store.forEachTask((task) => deepFreeze(task));

    const peerContent = [{ type: "text" as const, text: "sent by a peer" }];
    await act(() => {
      connection.onUnconfirmedUserMessage?.(
        tid,
        {
          type: "item/started",
          item_id: "peer-user",
          item_type: "user_message",
          content: peerContent,
        },
        "peer-nonce",
        undefined,
        undefined,
        undefined,
        undefined,
        null,
      );
    });
    const updated = manager!.getByTid(tid)!;
    expect(updated.messages).toMatchObject([
      { type: "user", content: sentContent, pending: true },
      { type: "user", content: peerContent, pending: true },
    ]);
    expect(updated.messages[1]!.id).not.toBe(updated.messages[0]!.id);
    manager!.store.forEachTask((task) => deepFreeze(task));
  });

  it.each(["receipt first", "echo first", "assistant before receipt"] as const)(
    "shows one confirmed bubble for an idle Claude plan_mode send (%s)",
    async (order) => {
      const tid = 42;
      await renderManager();
      const connection = testState.connection!;
      await act(() => {
        connection.onControlMessage?.(
          tasksList([
            {
              ...activeSnapshot(tid),
              driver: "claude",
              isProcessing: false,
              task_type: "plan_mode",
            },
          ]),
        );
      });
      await subscribeToOrdinaryHistory(connection, tid);
      const task = manager!.getByTid(tid)!;
      const text = "Review the plan";
      const content = [{ type: "text" as const, text }];
      const userEvent = {
        type: "item/started" as const,
        item_id: "cc-user-msg",
        item_type: "user_message",
        content,
      };

      await act(() => {
        manager!.send(task.uuid, text);
      });
      expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
        tid,
        content,
        expect.any(String),
      );
      const nonce = connection.sendMessage.mock.calls[0]![2];
      const receipt = () =>
        connection.onUnconfirmedUserMessage?.(
          tid,
          { ...userEvent, pending: true },
          nonce,
          nonce,
          false,
          order === "receipt first" ? 0 : order === "echo first" ? 1 : 2,
          nonce,
          order === "receipt first" ? null : 0,
        );
      const echo = () => {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            ...userEvent,
            is_replay: true,
            uuid: nonce,
            browser_nonce: nonce,
            correlation_id: nonce,
          },
          order === "receipt first" ? 1 : 0,
          undefined,
          { base: order === "receipt first" ? 0 : null },
        );
      };

      const reply = () => {
        const seq = order === "assistant before receipt" ? 1 : 2;
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            type: "item/started",
            item_id: "claude-reply",
            item_type: "text",
          },
          seq,
          undefined,
          { rowBase: seq },
        );
      };
      const userMessages = () =>
        manager!
          .getByTid(tid)!
          .messages.filter((message) => message.type === "user");

      if (order === "receipt first") {
        await act(receipt);
        await act(echo);
        await act(reply);
      } else {
        await act(echo);
        if (order === "assistant before receipt") await act(reply);
        const confirmed = userMessages().find((row) => row.uuid === nonce)!;
        expect(confirmed.pending).toBeUndefined();
        await act(receipt);
        expect(userMessages()).toEqual([confirmed]);
        if (order === "echo first") await act(reply);
      }

      expect(
        userMessages().map((message) => ({
          content: message.content,
          pending: message.pending === true,
        })),
      ).toEqual([{ content, pending: false }]);
    },
  );

  it("keeps identical text from distinct sends in separate bubbles", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid);
    await subscribeToOrdinaryHistory(connection, tid);
    const text = "Review the plan";
    const content = [{ type: "text" as const, text }];
    const event = {
      type: "item/started" as const,
      item_type: "user_message",
      content,
    };

    await act(() => {
      manager!.send(task.uuid, text);
    });
    const nonce = connection.sendMessage.mock.calls[0]![2];
    await act(() => {
      connection.onUnconfirmedUserMessage?.(
        tid,
        { ...event, item_id: "first-user", pending: true },
        nonce,
        nonce,
        false,
        0,
        nonce,
        null,
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          ...event,
          item_id: "first-user",
          uuid: nonce,
          browser_nonce: nonce,
          is_replay: true,
        },
        1,
        undefined,
        { base: 0 },
      );
    });

    const peerNonce = "peer-nonce";
    await act(() => {
      connection.onUnconfirmedUserMessage?.(
        tid,
        { ...event, item_id: "second-user", pending: true },
        peerNonce,
        peerNonce,
        false,
        2,
        peerNonce,
        null,
      );
    });
    expect(manager!.getByTid(tid)!.messages).toMatchObject([
      { type: "user", content, uuid: nonce },
      { type: "user", content, nonce: peerNonce, pending: true },
    ]);
  });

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
    expect(testState.connection!.requestHistory).not.toHaveBeenCalled();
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
        tid: 71,
      } satisfies ControlMessage);

      expect(testState.navigate).not.toHaveBeenCalled();
    });
    expect(testState.navigate).not.toHaveBeenCalled();
  });

  it("updates draft indicators from the initial snapshot and remote saves", async () => {
    const { connection, task } = await seedOrdinaryTask(42, "x");
    expect(manager!.store.projectTid(42, sidebarRow)?.hasOrdinaryDraft).toBe(
      true,
    );
    const readInputDraft = manager!.readInputDraft;
    expect(readInputDraft(42)).toBe("x");
    const { store, ordinaryDraftStore } = manager!;
    ordinaryDraftStore.ensure(task.uuid, "x");
    const versionBeforeClear = store.version;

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
    expect(store.version).toBe(versionBeforeClear + 1);
    expect(store.getByTid(42)).toMatchObject({
      serverDraft: undefined,
      ordinaryDraftPresent: false,
    });
    const versionBeforeSave = store.version;

    await act(() => {
      connection.onControlMessage?.({
        type: "draft_updated",
        tid: 42,
        rev: 1,
        op: "set",
        text: "y",
      } satisfies ControlMessage);
    });
    expect(manager!.store.projectTid(42, sidebarRow)?.hasOrdinaryDraft).toBe(
      true,
    );
    expect(manager!.readInputDraft).toBe(readInputDraft);
    expect(readInputDraft(42)).toBe("y");
    expect(store.version).toBe(versionBeforeSave + 1);
    expect(store.getByTid(42)).toMatchObject({
      serverDraft: "y",
      ordinaryDraftPresent: true,
    });
  });

  it("updates draft indicators on local blankness changes before saving", async () => {
    const { task } = await seedOrdinaryTask(42, "");
    const { ordinaryDraftStore, readInputDraft } = manager!;
    ordinaryDraftStore.ensure(task.uuid, "");

    await act(() => {
      ordinaryDraftStore.write(task.uuid, "a");
    });
    const inputDraftRow = manager!.store.projectTid(42, sidebarRow);
    expect(inputDraftRow?.hasOrdinaryDraft).toBe(true);
    expect(readInputDraft(42)).toBe("a");

    const afterFirstWrite = manager;
    await act(() => {
      ordinaryDraftStore.write(task.uuid, "ab");
    });
    expect(manager).toBe(afterFirstWrite);
    expect(manager!.store.projectTid(42, sidebarRow)).toBe(inputDraftRow);
    expect(readInputDraft(42)).toBe("ab");

    await act(() => {
      ordinaryDraftStore.write(task.uuid, "");
    });
    expect(manager!.store.projectTid(42, sidebarRow)?.hasOrdinaryDraft).toBe(
      false,
    );
    expect(testState.connection!.saveDraft).not.toHaveBeenCalled();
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
      manager!.saveDraft(73, "ordinary local draft", "edit");
    });

    const task = (await renderManager()).getByTid(73);
    expect(testState.connection!.saveDraft).toHaveBeenCalledWith(
      73,
      "ordinary local draft",
      "edit",
    );
    expect(task?.serverDraft).toBeUndefined();
    expect(task?.title).toBe("ordinary local draft");
  });

  it("consumes a tombstoned expected focus hint before later generic routing", async () => {
    await bootstrapProject();
    await act(() => {
      testState.connection!.onControlMessage?.(tasksList([], false));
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
      undefined,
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
      connection.onControlMessage?.({
        type: "task_updated",
        task: activeSnapshot(tidA),
      } satisfies ControlMessage);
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
      unavailable.onSubmit("", [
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
      undefined,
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
        type: "cydo/submission_rejected",
        correlation_id: correlationId,
        kind: "validation",
        reason:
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
    expect(connection.saveDraft).not.toHaveBeenCalled();
    const next = controlled.draftView as DraftViewSnapshot;
    await act(() => {
      next.onTextChange("next local edit");
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      95,
      "next local edit",
      "controlled_edit",
      fieldWriteId(),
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
      testState.connection!.onControlMessage?.(
        tasksList([persistedSnapshot(95, "snapshot")]),
      );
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
      testState.connection!.onControlMessage?.({
        type: "task_updated",
        task: activeSnapshot(71),
      });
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
        connection.onControlMessage?.({
          type: "task_updated",
          task: activeSnapshot(71),
        });
      });
      testState.route.tid = direction === "back" ? "71" : null;
      await renderManager();
      testState.hidden = false;
      acknowledgeRouteProbe(correlation);
      publishRouteProjects([]);
      connection.onControlMessage?.({ type: "task_deleted", tid: 95 });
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
        connection.onControlMessage?.({
          type: "task_updated",
          task: activeSnapshot(tid),
        });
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
        connection.onControlMessage?.({
          type: "task_updated",
          task: activeSnapshot(tid),
        });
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
          connection.onControlMessage?.({ type: "task_deleted", tid: 95 });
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
        editing.onSubmit(text, []);
        vi.runOnlyPendingTimers();
      });
      expect(connection.createTask).not.toHaveBeenCalled();
      expect(connection.sendMessage).not.toHaveBeenCalled();

      await act(() => {
        connection.onControlMessage?.(workspaceCatalog());
      });
      expect((await renderManager()).draftView).toMatchObject({
        text,
        remoteTid: null,
        metadataReady: true,
        submitReady: true,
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
      connection.onControlMessage?.({
        type: "task_updated",
        task: activeSnapshot(72),
      } satisfies ControlMessage);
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
    connection.saveDraft.mockClear();

    testState.route.tid = "72";
    const realTaskRoute = await renderManager();
    expect(realTaskRoute.draftView).toBeNull();
    expect(realTaskRoute.getByTid(72)).toMatchObject({
      status: "active",
      alive: true,
      isProcessing: true,
    });

    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: persistedSnapshot(72, "unowned pending B"),
      } satisfies ControlMessage);
    });
    const pendingTaskRoute = await renderManager();
    expect(pendingTaskRoute.draftView).toMatchObject({
      editorId: "task:72",
      text: "unowned pending B",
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
    expect(connection.saveDraft).not.toHaveBeenCalled();
  });

  it("routes independently between persisted editors and saves each exact tid", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(
        tasksList([
          persistedSnapshot(91, "persisted A"),
          persistedSnapshot(92, "persisted B"),
        ]),
      );
    });
    testState.route.tid = "91";
    const a = (await renderManager()).draftView;
    if (a?.kind !== "resolved") throw new Error("A did not open");
    expect(a).toMatchObject({
      editorId: "task:91",
      viewKey: "task:91",
      text: "persisted A",
    });

    connection.saveDraft.mockClear();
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
    expect(connection.saveDraft).not.toHaveBeenCalled();

    await act(() => {
      b.onTextChange("local B");
    });
    testState.route.tid = "91";
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:91",
      text: "local A",
    });
    await waitForManagerCall(() => {
      expect(connection.saveDraft.mock.calls).toEqual([
        [91, "local A", "controlled_edit", fieldWriteId()],
        [92, "local B", "controlled_edit", fieldWriteId()],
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

    await act(() => {
      connection.onStatusChange?.("disconnected");
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(globalTaskTypes("entry", "type"));
      connection.onControlMessage?.(projectTaskTypes("entry", "type"));
      connection.onControlMessage?.(agents("agent"));
      testState.uuid = "persisted-reload-uuid";
      connection.onControlMessage?.({
        type: "tasks_list",
        complete: true,
        tasks: [persistedSnapshot(91, "reloaded persisted draft")],
      } satisfies ControlMessage);
      testState.uuid = "submission-uuid";
    });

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

  it("reduces a present owned task message before its controller handoff effect", async () => {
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
    const originalClearTimeout = globalThis.clearTimeout;
    let sawControllerHandoff = false;
    const clearTimeoutSpy = vi
      .spyOn(globalThis, "clearTimeout")
      .mockImplementation((handle) => {
        sawControllerHandoff = true;
        expect(getLiveTaskForTest!(71)?.messages).toContainEqual(
          expect.objectContaining(expected),
        );
        originalClearTimeout(handle);
      });

    try {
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
      expect(sawControllerHandoff).toBe(true);
      expect(manager!.getByTid(71)?.messages).toContainEqual(
        expect.objectContaining(expected),
      );
      expect((await renderManager()).draftView).toBeNull();
    } finally {
      clearTimeoutSpy.mockRestore();
    }
  });

  it("reduces a present owned agent acknowledgement before its controller handoff effect", async () => {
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
    const originalClearTimeout = globalThis.clearTimeout;
    let sawControllerHandoff = false;
    const clearTimeoutSpy = vi
      .spyOn(globalThis, "clearTimeout")
      .mockImplementation((handle) => {
        sawControllerHandoff = true;
        expect(getLiveTaskForTest!(71)?.messages).toContainEqual(
          expect.objectContaining(expected),
        );
        originalClearTimeout(handle);
      });

    try {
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
      expect(sawControllerHandoff).toBe(true);
      expect(manager!.getByTid(71)?.messages).toContainEqual(
        expect.objectContaining(expected),
      );
      expect((await renderManager()).draftView).toBeNull();
    } finally {
      clearTimeoutSpy.mockRestore();
    }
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
      waitingForMetadata.onSubmit("type before project metadata", []);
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
      undefined,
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

      resolved.onSubmit(text, []);
    });
    expect(connection.createTask).toHaveBeenCalledTimes(1);
    expect(connection.createTask).toHaveBeenCalledWith(
      "source",
      "/source-project",
      "project-entry",
      [{ type: "text", text }],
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
      view.onSubmit("edited before catalog", []);
    });
    const connection = testState.connection!;
    expect(connection.saveDraft).not.toHaveBeenCalled();
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.saveDraft).toHaveBeenCalledWith(
      91,
      "edited before catalog",
      "controlled_edit",
      fieldWriteId(),
    );
    expect(connection.setEntryPoint).not.toHaveBeenCalled();
    expect(connection.setAgentName).not.toHaveBeenCalled();
    expect(connection.createTask).not.toHaveBeenCalled();
    expect(connection.sendMessage).not.toHaveBeenCalled();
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
      connection.onControlMessage?.({
        type: "task_updated",
        task: {
          ...persistedSnapshot(95, "persisted B"),
          task_type: "type-b",
          entry_point: "entry-b",
          agent_name: "agent-b",
        },
      } satisfies ControlMessage);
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
  ] satisfies [string, Partial<TaskSnapshotEntry>][])(
    "does not open a direct editor for a snapshot that is %s",
    async (_condition, change) => {
      await bootstrapProject();
      testState.route.tid = "95";
      expect((await renderManager()).draftView).toBeNull();
      await act(() => {
        testState.connection!.onControlMessage?.({
          type: "task_updated",
          task: { ...persistedSnapshot(95), ...change },
        });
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
        testState.connection!.onControlMessage?.({
          type: "task_updated",
          task: { ...persistedSnapshot(95), draft },
        });
      });
      expect((await renderManager()).draftView).toMatchObject({
        editorId: "task:95",
        text: draft,
      });
      expect(testState.connection!.createTask).not.toHaveBeenCalled();
    },
  );

  it("keeps a pending task with messages on the ordinary path", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: persistedSnapshot(95),
      });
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
      view.onSubmit(view.text, []);
      view.onTextChange("");
    });
    expect(connection.sendMessage).not.toHaveBeenCalled();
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
    expect(connection.saveDraft).not.toHaveBeenCalled();
    expect(manager!.getByTid(95)?.serverDraft).toBe("old text");

    await act(() => {
      vi.advanceTimersByTime(1);
    });
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      95,
      "new text",
      "controlled_edit",
      fieldWriteId(),
    );
    expect(manager!.getByTid(95)?.serverDraft).toBe("old text");

    await act(() =>
      connection.onControlMessage?.({
        type: "task_updated",
        task: persistedSnapshot(95, "new text"),
      }),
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
      connection.onControlMessage?.(
        tasksList([persistedSnapshot(95, "server draft")]),
      );
    });
    const view = await renderManager();
    expect(view.draftView).toMatchObject({
      editorId: "task:95",
      text: "server draft",
      submitReady: false,
    });
    expect(view.getByTid(95)?.serverDraft).toBe("server draft");
    expect(connection.saveDraft).not.toHaveBeenCalled();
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
      expect(connection.saveDraft).toHaveBeenCalledTimes(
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
      expect(connection.saveDraft).toHaveBeenCalledTimes(
        variant === "already saved" ? 1 : 0,
      );
      await act(() => {
        vi.advanceTimersByTime(1);
      });
      if (variant === "unedited")
        expect(connection.saveDraft).not.toHaveBeenCalled();
      else
        expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
          95,
          "local edit",
          "controlled_edit",
          fieldWriteId(),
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
        connection.onControlMessage?.({
          type: "task_updated",
          task: persistedSnapshot(96),
        });
      });
      const view = (await renderManager()).draftView as DraftViewSnapshot;
      expect(view.editorId).toBe("task:96");
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      const edit = "pending local edit";
      await act(() => {
        view.onTextChange(edit);
      });
      expect(connection.saveDraft).not.toHaveBeenCalled();
      const snapshot = { ...persistedSnapshot(96), entry_point: "unavailable" };
      await act(() => {
        // Open via task_updated so this can be the epoch's first list entry.
        connection.onControlMessage?.(
          frame === "tasks_list"
            ? tasksList([snapshot])
            : { type: frame, task: snapshot },
        );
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
      expect(manager.ordinaryDraftStore.read(task.uuid)).toBeUndefined();
      expect(connection.saveDraft).not.toHaveBeenCalled();
      await act(() => {
        vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
      });
      expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
        96,
        edit,
        "controlled_edit",
        fieldWriteId(),
      );
    },
  );

  it("merges an unavailable-entry snapshot without writing its text back", async () => {
    await bootstrapProject();
    testState.route.tid = "96";
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: persistedSnapshot(96, "baseline"),
      });
    });
    const view = (await renderManager()).draftView as DraftViewSnapshot;
    expect(view.metadataReady).toBe(true);
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    const idleTimers = vi.getTimerCount();
    await act(() => {
      view.onTextChange("transient edit");
      view.onTextChange("baseline");
    });
    expect(vi.getTimerCount()).toBe(idleTimers + 1);
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: {
          ...persistedSnapshot(96, "merged server text"),
          entry_point: "unavailable",
        },
      });
    });
    expect(vi.getTimerCount()).toBe(idleTimers + 1);
    const controlled = await renderManager();
    expect(controlled.draftView).toMatchObject({
      editorId: "task:96",
      text: "merged server text",
      entryPoint: "unavailable",
      submitReady: false,
    });
    expect(connection.saveDraft).not.toHaveBeenCalled();
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.saveDraft).not.toHaveBeenCalled();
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
        undefined,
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
      fresh.onSubmit("create with fresh defaults", []);
    });
    expect(connection.createTask).toHaveBeenCalledWith(
      "source",
      "/source-project",
      "entry-b",
      [{ type: "text", text: "create with fresh defaults" }],
      undefined,
      fresh.editorId.slice("composition:".length),
    );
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
      fresh.onSubmit("create with closed-interval defaults", []);
    });
    expect(connection.createTask).toHaveBeenCalledWith(
      "source",
      "/source-project",
      "entry-b",
      [{ type: "text", text: "create with closed-interval defaults" }],
      undefined,
      fresh.editorId.slice("composition:".length),
    );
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
      fresh.onSubmit("create with fresh passive defaults", []);
    });
    expect(connection.createTask).toHaveBeenCalledWith(
      "source",
      "/source-project",
      "entry-b",
      [{ type: "text", text: "create with fresh passive defaults" }],
      undefined,
      fresh.editorId.slice("composition:".length),
    );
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
      draftView.onSubmit("create without an agent default", []);
    });
    expect(testState.connection!.createTask).not.toHaveBeenCalled();
  });

  it("keeps a present numeric draft submitting until its user event", async () => {
    const draftView = await prepareEditableDraft();
    testState.connection!.requestHistory.mockClear();
    testState.connection!.sendMessage.mockClear();
    testState.navigate.mockClear();
    const connection = testState.connection!;
    connection.saveDraft.mockClear();
    connection.setEntryPoint.mockClear();
    connection.setAgentName.mockClear();
    const image = seedEditorImage(draftView.editorId);
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: persistedSnapshot(71, draftView.text),
      });
    });

    await act(() => {
      testState.uuid = "present-send-nonce";
      draftView.onSubmit("draft to delete", []);
    });

    expect(testState.connection!.requestHistory).toHaveBeenCalledTimes(1);
    expect(testState.connection!.requestHistory).toHaveBeenCalledWith(
      71,
      "",
      500,
      0,
    );
    await act(() => {
      replyWithEmptyHistory(connection, 71);
    });
    expect(testState.connection!.sendMessage).toHaveBeenCalledWith(
      71,
      [{ type: "text", text: "draft to delete" }],
      "present-send-nonce",
    );
    expect(
      testState.connection!.requestHistory.mock.invocationCallOrder[0],
    ).toBeLessThan(
      testState.connection!.sendMessage.mock.invocationCallOrder[0]!,
    );
    expect(testState.navigate).not.toHaveBeenCalled();

    expect(connection.sendMessage).toHaveBeenCalledTimes(1);
    expect(connection.saveDraft).not.toHaveBeenCalled();
    expect(connection.setEntryPoint).not.toHaveBeenCalled();
    expect(connection.setAgentName).not.toHaveBeenCalled();
    expect(manager!.getByTid(71)?.isProcessing).toBe(false);
    expect(manager!.getByTid(71)?.messages).toEqual([]);
    expect(manager!.getByTid(71)?.serverDraft).toBe(draftView.text);
    const frozen = {
      editorId: draftView.editorId,
      text: "draft to delete",
      lifecycle: "submitting",
      disabled: true,
    };
    expect((await renderManager()).draftView).toMatchObject(frozen);
    expect(imageStore.entries.get(draftView.editorId)).toBe(image);

    await act(() => {
      connection.onControlMessage?.({
        type: "draft_updated",
        tid: 71,
        rev: 1,
        op: "set",
        text: "",
      });
      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...activeSnapshot(71), draft: "" },
      });
    });
    expect(manager!.getByTid(71)?.isProcessing).toBe(true);
    expect(manager!.draftView).toMatchObject(frozen);

    await act(() => {
      acceptSubmission(71, "other-browser-nonce", "draft to delete");
      acceptSubmission(72, "present-send-nonce", "draft to delete");
    });
    expect((await renderManager()).draftView).toMatchObject(frozen);
    await act(() => {
      acceptSubmission(71, "present-send-nonce", "draft to delete");
    });
    expect(manager!.draftView).toBeNull();
    expect(manager!.getByTid(71)?.serverDraft ?? "").toBe("");
    expect(imageStore.entries.get(draftView.editorId)?.images ?? []).toEqual(
      [],
    );
    expect(testState.navigate).not.toHaveBeenCalled();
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
      selected.onSubmit(selected.text, []);
    });
    expect(connection.setDraftSelection).toHaveBeenCalledExactlyOnceWith(
      71,
      expect.objectContaining({ agent: "alternate" }),
      fieldWriteId(),
    );
    expect(connection.setEntryPoint).not.toHaveBeenCalled();
    expect(connection.sendMessage).not.toHaveBeenCalled();
    const correlation_id = requireWriteId(
      connection.setDraftSelection.mock.lastCall![2],
    );
    testState.hidden = false;
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: {
          ...persistedSnapshot(71, selected.text),
          agent_name: "alternate",
        },
      });
      connection.onControlMessage?.({
        type: "task_write_result",
        tid: 71,
        correlation_id,
      });
    });
    expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
      71,
      [{ type: "text", text: selected.text }],
      expect.any(String),
    );
    expect(
      connection.setDraftSelection.mock.invocationCallOrder[0],
    ).toBeLessThan(connection.sendMessage.mock.invocationCallOrder[0]!);
    expect(
      connection.saveDraft.mock.calls.filter(([, text]) => text === ""),
    ).toEqual([]);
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
          undefined,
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
          expect(send().disabled).toBe(false);
          picker.dispatchEvent(new Event("change", { bubbles: true }));
          enter();
        });
        expect(send().disabled).toBe(true);
        await act(() => {
          send().click();
          enter();
        });
        expect(connection.createTask).not.toHaveBeenCalled();
        expect(connection.sendMessage).not.toHaveBeenCalled();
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
            undefined,
            undefined,
            "submission-uuid",
          );
          await act(() => {
            acknowledgeSubmission(71);
          });
          testState.route.tid = "71";
          await renderManager();
        }
        expect(upload).toHaveBeenCalledOnce();
        expect(send().disabled).toBe(true);
        expect(connection.sendMessage).not.toHaveBeenCalled();
        const [, image] = upload.mock.calls[0]!;
        await publishDraftImages(71, [
          { id: image.id, name: image.name, media_type: image.mediaType },
        ]);
        expect(send().disabled).toBe(false);
        testState.uuid = "send-after-read";
        await act(() => {
          send().click();
        });
        expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
          71,
          [
            { type: "text", text },
            { type: "draft_image", id: image.id },
          ],
          "send-after-read",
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
        connection.onControlMessage?.(tasksList([persistedSnapshot(71, "")]));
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
        testState.connection!.onControlMessage?.(
          tasksList([
            {
              ...persistedSnapshot(71, text),
              draft_images: { images: [storedDraftImage], seq: 1 },
            },
          ]),
        );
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
        connection.onControlMessage?.(
          tasksList([
            {
              ...persistedSnapshot(71, text),
              draft_images: { images, seq: 1 },
            },
          ]),
        );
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
      expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
        71,
        [
          { type: "text", text: "send this" },
          { type: "draft_image", id: second.id },
        ],
        expect.any(String),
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
        connection.onControlMessage?.(
          tasksList([
            {
              ...persistedSnapshot(tid, "erase this"),
              draft_images: {
                images: hasImage ? [] : [storedDraftImage],
                seq: 1,
              },
            },
          ]),
        );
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
          text: "",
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
      testState.connection!.onControlMessage?.(
        tasksList([
          {
            ...persistedSnapshot(71, ""),
            draft_images: { images: [storedDraftImage], seq: 1 },
          },
        ]),
      );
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

  it("keeps a controlled image-only draft editable when outbox staging fails", async () => {
    await bootstrapProject();
    testState.route.tid = "71";
    showDraftComposer = true;
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(
        tasksList([
          {
            ...persistedSnapshot(71, ""),
            draft_images: { images: [storedDraftImage], seq: 1 },
          },
        ]),
      );
    });
    await renderManager();
    testState.outbox.add.mockReturnValueOnce(false);
    await act(() => {
      root.querySelector<HTMLButtonElement>(".btn-send")!.click();
    });
    expect(connection.sendMessage).not.toHaveBeenCalled();
    expect(manager!.draftView).toMatchObject({
      remoteTid: 71,
      disabled: false,
    });
    expect(root.querySelector(".image-preview img")).not.toBeNull();
    expect(manager!.serverError?.message).toContain(
      "browser storage is full or unavailable",
    );
  });

  it.each([true, false])(
    "restores controlled previews after an attachment rejection (indexed = %s)",
    async (indexed) => {
      const view = await prepareEditableDraft();
      const connection = testState.connection!;
      const photos = [
        { id: "png", name: "a.png", media_type: "image/png" },
        { id: "heic", name: "IMG.HEIC", media_type: "image/jpeg" },
      ];
      await publishDraftImages(71, photos);
      showDraftComposer = true;
      await renderManager();

      const sendButton = () =>
        root.querySelector<HTMLButtonElement>(".btn-send")!;
      const previewUrls = () =>
        Array.from(root.querySelectorAll(".image-preview img"), (image) =>
          image.getAttribute("src"),
        );
      const urls = photos.map(({ id }) => `/_/api/draft-image?tid=71&id=${id}`);
      expect(previewUrls()).toEqual(urls);

      await act(() => {
        sendButton().click();
      });
      expect(testState.outboxEntries).toHaveLength(1);
      const { nonce, content } = testState.outboxEntries[0]!;
      expect(content).toEqual([
        { type: "text", text: view.text },
        { type: "draft_image", id: "png" },
        { type: "draft_image", id: "heic" },
      ]);
      expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
        71,
        content,
        nonce,
      );

      await act(() => {
        connection.onControlMessage?.({
          type: "cydo/submission_rejected",
          correlation_id: nonce,
          tid: 71,
          kind: "attachment_rejected",
          ...(indexed && { attachment: 1 }),
          reason: "image is no longer in the draft",
        });
      });
      expect(previewUrls()).toEqual(urls);
      expect(manager!.serverError?.message).toBe(
        indexed
          ? "Could not send IMG.HEIC: image is no longer in the draft"
          : "Could not send images: image is no longer in the draft",
      );
    },
  );

  it("recovers only the rejected normal-message attempt and permits a new nonce", async () => {
    const view = await prepareEditableDraft();
    const connection = testState.connection!;
    await publishDraftImages(71);
    testState.navigate.mockClear();
    testState.outbox.add({
      tid: 94,
      nonce: "another-attempt",
      content: [{ type: "text", text: "other task" }],
      createdAt: Date.now(),
    });
    testState.uuid = "rejected-nonce";
    await act(() => {
      view.onSubmit(view.text, [storedDraftImage]);
    });
    await act(() => {
      rejectSubmission("unmatched-nonce", 71);
    });
    expect(manager!.draftView?.lifecycle).toBe("submitting");
    expect(manager!.serverError).toBeNull();

    await act(() => {
      replyWithEmptyHistory(connection, 71);
    });
    await act(() => {
      rejectSubmission("rejected-nonce", 71);
    });
    const recovered = manager!.draftView as DraftViewSnapshot;
    expect(recovered).toMatchObject({
      editorId: view.editorId,
      remoteTid: 71,
      lifecycle: "present",
      disabled: false,
      text: view.text,
      entryPoint: view.entryPoint,
      agent: view.agent,
    });
    expect(manager!.getByTid(71)?.serverDraftImages.images).toEqual([
      storedDraftImage,
    ]);
    expect(testState.outboxEntries.map((entry) => entry.nonce)).toEqual([
      "another-attempt",
      "rejected-nonce",
    ]);
    expect(testState.outboxEntries[1]?.cancelledWithAttachments).toBe(true);
    expect(manager!.serverError?.message).toBe("Agent rejected the submission");
    expect(testState.navigate).not.toHaveBeenCalled();
    expect(connection.deleteTask).not.toHaveBeenCalled();

    await act(() => {
      manager!.dismissServerError();
    });
    testState.uuid = "retry-nonce";
    await act(() => {
      recovered.onSubmit(recovered.text, [storedDraftImage]);
    });
    await act(() => {
      rejectSubmission("rejected-nonce", 71);
    });
    expect(connection.sendMessage).toHaveBeenCalledTimes(2);
    expect(connection.sendMessage).toHaveBeenLastCalledWith(
      71,
      expect.any(Array),
      "retry-nonce",
    );
    expect(manager!.draftView?.lifecycle).toBe("submitting");
    expect(manager!.serverError).toBeNull();
  });

  it.each([
    ["validation", "error first"],
    ["validation", "receipt first"],
    ["native_undo_refused", "error first"],
    ["native_undo_refused", "receipt first"],
  ] as const)(
    "displays paired %s exactly once with %s",
    async (kind, order) => {
      const validation = kind === "validation";
      if (validation) await prepareSubmittingDraft();
      else await prepareEditableDraft();
      const view = manager!.draftView as DraftViewSnapshot;
      const connection = testState.connection!;
      const image = seedEditorImage(view.editorId);
      testState.navigate.mockClear();
      const tid = validation ? undefined : 71;
      const correlation = validation ? "submission-uuid" : "native-undo-nonce";
      if (!validation) {
        await publishDraftImages(71);
        testState.uuid = correlation;
        await act(() => {
          view.onSubmit(view.text, [storedDraftImage]);
        });
      }
      const reason = validation
        ? "Invalid draft configuration"
        : "Native undo in progress";
      // Legacy global errors can omit tid.
      const error = {
        type: "error",
        ...(tid === undefined ? {} : { tid }),
        message: reason,
      } satisfies Partial<ErrorMessage> as ErrorMessage;
      const receipt = {
        type: "cydo/submission_rejected",
        correlation_id: correlation,
        tid,
        kind,
        reason,
      } as const;
      const errorFirst = order === "error first";
      await act(() =>
        connection.onControlMessage?.(errorFirst ? error : receipt),
      );
      expect(manager!.serverError).toEqual(
        errorFirst ? { message: reason, tid } : null,
      );
      expect(manager!.draftView?.disabled).toBe(errorFirst);
      if (errorFirst)
        await act(() => {
          manager!.dismissServerError();
        });
      await act(() =>
        connection.onControlMessage?.(errorFirst ? receipt : error),
      );
      expect(manager!.serverError).toEqual(
        errorFirst ? null : { message: reason, tid },
      );
      if (!errorFirst)
        await act(() => {
          manager!.dismissServerError();
        });
      await act(() => connection.onControlMessage?.(receipt));
      expect(manager!.serverError).toBeNull();
      expect(manager!.draftView).toMatchObject({
        editorId: view.editorId,
        text: view.text,
        entryPoint: view.entryPoint,
        agent: view.agent,
        disabled: false,
        remoteTid: view.remoteTid,
      });
      expect(imageStore.entries.get(view.editorId)).toBe(image);
      expect(image.images).toHaveLength(1);
      if (validation) expect(connection.createTask).toHaveBeenCalledTimes(1);
      else
        expect(testState.outboxEntries).toEqual([
          expect.objectContaining({
            nonce: correlation,
            cancelledWithAttachments: true,
          }),
        ]);
      expect(connection.deleteTask).not.toHaveBeenCalled();
      expect(testState.navigate).not.toHaveBeenCalled();
    },
  );

  it.each([
    "task_unavailable",
    "task_archiving",
    "history_cancelled",
    "delivery_failed",
    "session_ended",
  ] as const)("displays unpaired %s exactly once", async (kind) => {
    const view = await prepareEditableDraft();
    testState.uuid = "unpaired-nonce";
    await act(() => {
      view.onSubmit(view.text, []);
    });
    const connection = testState.connection!;
    const receipt = {
      type: "cydo/submission_rejected",
      correlation_id: "unpaired-nonce",
      tid: 71,
      kind,
      reason: "Submission failed",
    } as const;
    await act(() => connection.onControlMessage?.(receipt));
    expect(manager!.serverError).toEqual(
      kind === "session_ended" ? null : { message: receipt.reason, tid: 71 },
    );
    if (kind === "session_ended") {
      expect(testState.addToast).toHaveBeenCalledExactlyOnceWith(
        "error",
        receipt.reason,
      );
    } else {
      expect(testState.addToast).not.toHaveBeenCalled();
    }
    expect(manager!.draftView).toMatchObject({
      editorId: view.editorId,
      disabled: false,
    });
    await act(() => {
      manager!.dismissServerError();
    });
    await act(() => connection.onControlMessage?.(receipt));
    expect(manager!.serverError).toBeNull();
    expect(testState.outbox.remove).toHaveBeenCalledExactlyOnceWith(
      "unpaired-nonce",
    );
    expect(testState.outboxEntries).toEqual([]);
  });

  it.each(["acceptance", "correlated rejection"] as const)(
    "keeps submitting after an unrelated same-tid error until %s",
    async (outcome) => {
      const view = await prepareEditableDraft();
      testState.uuid = "pending-nonce";
      await act(() => {
        view.onSubmit(view.text, []);
      });
      const connection = testState.connection!;
      await act(() =>
        connection.onControlMessage?.({
          type: "error",
          tid: 71,
          message: "Cannot archive a running task",
        }),
      );
      expect(manager!.serverError?.message).toBe(
        "Cannot archive a running task",
      );
      expect(manager!.draftView).toMatchObject({
        editorId: view.editorId,
        lifecycle: "submitting",
        disabled: true,
      });
      expect(testState.outboxEntries.map(({ nonce }) => nonce)).toEqual([
        "pending-nonce",
      ]);
      expect(testState.outbox.remove).not.toHaveBeenCalled();
      await act(() => {
        if (outcome === "acceptance")
          acceptSubmission(71, "pending-nonce", view.text);
        else rejectSubmission("pending-nonce", 71);
      });
      if (outcome === "acceptance") expect(manager!.draftView).toBeNull();
      else {
        expect(manager!.draftView).toMatchObject({
          editorId: view.editorId,
          disabled: false,
        });
        expect(testState.outbox.remove).toHaveBeenCalledExactlyOnceWith(
          "pending-nonce",
        );
      }
    },
  );

  it.each(["atomic", "waiting-for-tid"] as const)(
    "retries a rejected pre-tid %s submission only on explicit Submit",
    async (delivery) => {
      if (delivery === "atomic") await prepareSubmittingDraft();
      else {
        await prepareCreatingDraft();
        const view = manager!.draftView as DraftViewSnapshot;
        await act(() => {
          view.onSubmit(view.text, []);
        });
      }
      const pending = manager!.draftView as DraftViewSnapshot;
      const connection = testState.connection!;
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      await act(() => {
        rejectSubmission("submission-uuid");
        vi.runOnlyPendingTimers();
      });
      const recovered = manager!.draftView as DraftViewSnapshot;
      expect(recovered).toMatchObject({
        editorId: pending.editorId,
        text: pending.text,
        disabled: false,
      });
      expect(connection.createTask).toHaveBeenCalledTimes(1);
      expect(connection.sendMessage).not.toHaveBeenCalled();
      expect(testState.navigate).not.toHaveBeenCalled();
      await act(() => {
        recovered.onSubmit(recovered.text, []);
      });
      expect(connection.createTask).toHaveBeenCalledTimes(2);
      expect(connection.createTask).toHaveBeenLastCalledWith(
        "source",
        "/source-project",
        "entry",
        [{ type: "text", text: pending.text }],
        undefined,
        "submission-uuid",
      );
    },
  );

  it.each([
    "receipt",
    "session ended receipt",
    "initial delivery failure",
    "launch failure",
  ] as const)(
    "persists a rejected atomic draft through %s and retries it as a message",
    async (outcome) => {
      await prepareSubmittingDraft();
      await act(() => {
        acknowledgeSubmission(61);
        replyWithEmptyHistory(testState.connection!, 61);
      });
      testState.route.tid = "61";
      const pending = (await renderManager()).draftView as DraftViewSnapshot;
      expect(pending).toMatchObject({ lifecycle: "submitting", remoteTid: 61 });
      const connection = testState.connection!;
      testState.navigate.mockClear();
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      const cancelled = outcome === "session ended receipt";
      if (cancelled) {
        await act(() =>
          connection.onControlMessage?.({
            type: "cydo/submission_rejected",
            correlation_id: "submission-uuid",
            tid: 61,
            kind: "session_ended",
            reason: "Session ended",
          }),
        );
      } else if (outcome === "receipt") {
        await act(() => {
          rejectSubmission("submission-uuid", 61);
        });
      } else {
        const launchFailure = outcome === "launch failure";
        const reason = launchFailure
          ? "Agent executable missing"
          : "Agent rejected delivery";
        await act(() =>
          connection.onControlMessage?.({
            type: "task_updated",
            task: {
              ...persistedSnapshot(61, ""),
              status: "failed",
              error: reason,
            },
          }),
        );
        expect(manager!.serverError?.message).toBe(reason);
        await act(() => {
          manager!.dismissServerError();
        });
        await act(() => {
          deliverFixtureEvent(
            connection.onTaskMessage,
            61,
            {
              type: "cydo/task_diagnostic",
              severity: "error",
              subject: launchFailure
                ? "Failed to resume session"
                : "Failed to submit initial message",
              body: reason,
            },
            0,
            undefined,
            { rowBase: null },
          );
          rejectSubmission("submission-uuid", 61);
          connection.onControlMessage?.({
            type: "task_updated",
            task: {
              ...persistedSnapshot(61, ""),
              status: "failed",
              alive: true,
            },
          });
        });
        expect(manager!.serverError).toBeNull();
      }
      const recovered = (await renderManager()).draftView as DraftViewSnapshot;
      expect(recovered).toMatchObject({
        editorId: pending.editorId,
        text: pending.text,
        remoteTid: 61,
        disabled: false,
      });
      await act(() => {
        vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
      });
      if (outcome !== "receipt") {
        const [recovery] = testState.outboxEntries;
        expect(recovery).toMatchObject({
          tid: 61,
          recoveredDraft: pending.text,
        });
        expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
          61,
          pending.text,
          "controlled_edit",
          fieldWriteId(),
        );
        await act(() =>
          connection.onControlMessage?.({
            type: "task_write_result",
            tid: 61,
            correlation_id: requireWriteId(
              connection.saveDraft.mock.lastCall![3],
            ),
          }),
        );
        expect(testState.outboxEntries).toEqual([]);
      } else {
        expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
          61,
          pending.text,
          "controlled_edit",
          fieldWriteId(),
        );
      }
      await act(() => {
        rejectSubmission("submission-uuid", 61);
      });
      expect(connection.saveDraft).toHaveBeenCalledTimes(1);
      expect(connection.deleteTask).not.toHaveBeenCalled();
      expect(testState.navigate).not.toHaveBeenCalled();

      testState.uuid = "atomic-retry";
      await act(() => {
        recovered.onSubmit(recovered.text, []);
      });
      expect(connection.createTask).toHaveBeenCalledTimes(1);
      expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
        61,
        [{ type: "text", text: pending.text }],
        "atomic-retry",
      );
      await act(() => {
        acceptSubmission(61, "atomic-retry", pending.text);
      });
      expect(manager!.draftView).toBeNull();
    },
  );

  it.each(["normal", "atomic"] as const)(
    "clearing a recovered failed %s editor leaves the durable task reachable",
    async (delivery) => {
      const tid = delivery === "normal" ? 71 : 61;
      if (delivery === "normal") {
        const view = await prepareEditableDraft();
        testState.uuid = "normal-failure";
        await act(() => {
          view.onSubmit(view.text, []);
        });
      } else {
        await prepareSubmittingDraft();
        await act(() => {
          acknowledgeSubmission(tid);
        });
        testState.route.tid = String(tid);
        await renderManager();
      }

      const connection = testState.connection!;
      if (delivery === "normal") {
        await act(() => {
          replyWithEmptyHistory(connection, tid);
        });
        expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
          tid,
          expect.any(Array),
          "normal-failure",
        );
      }
      const submitting = manager!.draftView as DraftViewSnapshot;
      const image = seedEditorImage(submitting.editorId);
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      await act(() => {
        connection.onControlMessage?.({
          type: "task_updated",
          task: {
            ...persistedSnapshot(
              tid,
              delivery === "normal" ? submitting.text : "",
            ),
            status: "failed",
            error: "Agent executable missing",
          },
        });
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            type: "cydo/task_diagnostic",
            severity: "error",
            subject: "Failed to resume session",
            body: "Agent executable missing",
          },
          0,
          undefined,
          { rowBase: null },
        );
        rejectSubmission(
          delivery === "normal" ? "normal-failure" : "submission-uuid",
          tid,
        );
      });

      const recovered = (await renderManager()).draftView as DraftViewSnapshot;
      expect(recovered).toMatchObject({
        editorId: submitting.editorId,
        text: submitting.text,
        disabled: false,
      });
      expect(imageStore.entries.get(recovered.editorId)).toBe(image);
      await act(() => {
        connection.onControlMessage?.(tasksList([]));
      });
      await publishDraftImages(tid);
      showDraftComposer = true;
      await renderManager();
      expect(
        root.querySelector(".image-preview img")?.getAttribute("src"),
      ).toBe(`/_/api/draft-image?tid=${tid}&id=${storedDraftImage.id}`);
      expect(connection.removeDraftImages).not.toHaveBeenCalled();
      connection.saveDraft.mockClear();
      testState.navigate.mockClear();
      await act(() => {
        manager!.dismissServerError();
        manager!.dispatchDraftIntentForTest!({
          type: "clear",
          editorId: recovered.editorId,
        });
      });

      await act(() => {
        vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
      });
      if (delivery === "atomic")
        expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
          tid,
          "",
          "controlled_clear",
          expect.any(String),
        );
      else
        expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
          tid,
          "",
          "controlled_clear",
        );
      expect(connection.removeDraftImages).toHaveBeenCalledExactlyOnceWith(
        tid,
        [storedDraftImage.id],
      );
      expect(testState.navigate).not.toHaveBeenCalled();
      expect(testState.route.tid).toBe(String(tid));
      await act(() => {
        connection.onControlMessage?.(
          draftUpdatedMessage(tid, 1, "", "clear-save"),
          true,
        );
      });
      const closed = await renderManager();
      expect({
        taskStatus: closed.getByTid(tid)?.status,
        serverDraft: closed.getByTid(tid)?.serverDraft,
        sidebarContainsTask: projectSidebarTasks(
          closed.store.index("sidebar"),
          closed.activeWorkspace,
          "/source-project",
        ).some((task) => task.tid === tid),
        deleteCalls: connection.deleteTask.mock.calls,
        controlledEditorOpen: closed.draftView !== null,
        imagesRetained: imageStore.entries.has(recovered.editorId),
      }).toEqual({
        taskStatus: "failed",
        serverDraft: undefined,
        sidebarContainsTask: true,
        deleteCalls: [],
        controlledEditorOpen: false,
        imagesRetained: false,
      });
    },
  );

  it.each(["atomic", "normal"] as const)(
    "forgets a submitting editor and its %s correlation on reset",
    async (delivery) => {
      if (delivery === "atomic") {
        await prepareSubmittingDraft();
      } else {
        const view = await prepareEditableDraft();
        testState.uuid = "prior-message-nonce";
        await act(() => {
          view.onSubmit(view.text, []);
        });
      }
      const previous = manager!.draftView as DraftViewSnapshot;
      expect(previous.lifecycle).toBe("submitting");
      seedEditorImage(previous.editorId);
      const connection = testState.connection!;
      testState.route.tid = null;
      await act(() => {
        connection.onStatusChange?.("disconnected");
        connection.onStatusChange?.("connected");
        emitGlobalDefaultProjectBootstrap("entry", "blank", "agent");
      });
      const fresh = (await renderManager()).draftView as DraftViewSnapshot;
      expect(fresh.editorId).not.toBe(previous.editorId);
      expect(imageStore.entries.get(previous.editorId)?.images ?? []).toEqual(
        [],
      );
      await act(() => {
        if (delivery === "atomic") rejectSubmission("submission-uuid");
        else rejectSubmission("prior-message-nonce", 71);
      });
      expect(manager!.draftView).toMatchObject({
        editorId: fresh.editorId,
        text: "",
        disabled: false,
      });
      expect(manager!.serverError).toBeNull();
    },
  );

  it("delivers a present draft after detachment without stealing navigation", async () => {
    const attached = await prepareEditableDraft();
    testState.route.workspace = "other";
    testState.route.project = "other-project";
    testState.route.tid = null;
    await renderManager();
    testState.connection!.requestHistory.mockClear();
    testState.connection!.sendMessage.mockClear();
    testState.navigate.mockClear();

    await act(() => {
      testState.uuid = "detached-send-nonce";
      attached.onSubmit("draft to delete", []);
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
    expect(testState.connection!.sendMessage).toHaveBeenCalledWith(
      71,
      [{ type: "text", text: "draft to delete" }],
      "detached-send-nonce",
    );
    expect(
      testState.connection!.requestHistory.mock.invocationCallOrder[0],
    ).toBeLessThan(
      testState.connection!.sendMessage.mock.invocationCallOrder[0]!,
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
        undefined,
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
      testState.connection!.onControlMessage?.({
        type: "tasks_list",
        complete: true,
        tasks: [persistedSnapshot(82)],
      } satisfies ControlMessage);
    });

    testState.route.tid = "82";
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:82",
      text: "persisted draft B",
    });

    await act(() => {
      acknowledgeSubmission(81);
    });
    expect(testState.connection!.deleteTask).toHaveBeenCalledWith(81);
    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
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

  it.each([
    "delivery_failed",
    "session_ended",
    "history_cancelled",
    "native_undo_refused",
    "task_archiving",
    "task_unavailable",
  ] as const)("handles ordinary %s with no composer mounted", async (kind) => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...activeSnapshot(901), draft: "stored draft" },
      } satisfies ControlMessage);
      const task = manager!.getByTid(901)!;
      manager!.send(task.uuid, "retry this message");
      manager!.send(task.uuid, "outcome still unknown");
    });
    const [rejected, pending] = testState.outboxEntries;
    const rejection = {
      type: "cydo/submission_rejected",
      correlation_id: rejected!.nonce,
      tid: 901,
      kind,
      reason: "submission rejected",
    } satisfies ControlMessage;

    await act(() => {
      connection.onControlMessage?.(rejection);
      connection.onControlMessage?.(rejection);
    });

    expect(testState.outboxEntries).toContainEqual(pending);
    const task = manager!.getByTid(901)!;
    expect(task.messages.map((message) => message.nonce)).toEqual([
      pending!.nonce,
    ]);
    expect(manager!.serverError).toEqual(
      kind === "session_ended" ? null : { message: rejection.reason, tid: 901 },
    );
    if (kind === "session_ended") {
      expect(testState.addToast).toHaveBeenCalledExactlyOnceWith(
        "error",
        rejection.reason,
      );
    } else {
      expect(testState.addToast).not.toHaveBeenCalled();
    }
    if (kind === "task_unavailable") {
      expect(connection.saveDraft).not.toHaveBeenCalled();
      expect(testState.outboxEntries).toEqual([pending]);
      expect(manager!.ordinaryDraftStore.read(task.uuid)).toBeUndefined();
    } else {
      const draft = "stored draft\n\nretry this message";
      expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
        901,
        draft,
        "recovery",
        expect.any(String),
      );
      const writeId = connection.saveDraft.mock.lastCall![3] as string;
      expect(writeId).not.toBe(rejected!.nonce);
      expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(draft);
      expect(testState.outboxEntries).toEqual([
        pending,
        { ...rejected, content: [], recoveredDraft: draft },
      ]);
      await act(() => {
        connection.onControlMessage?.({
          type: "task_write_result",
          tid: 901,
          correlation_id: writeId,
        });
      });
      expect(testState.outboxEntries).toEqual([pending]);
    }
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
        connection.onControlMessage?.(tasksList([task]));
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
        connection.onControlMessage?.({
          type: "task_updated",
          task: unrelated,
        });
      });
      expect(store.getByTid(unrelatedTid)).toBeDefined();
      await act(() => {
        draftImageUploads.remove(tid, image.id, empty);
      });
      expect(connection.removeDraftImages).not.toHaveBeenCalled();
      const reconcile = vi.spyOn(draftImageUploads, "reconcile");

      await act(() => {
        connection.onControlMessage?.({
          type: "task_updated",
          task: { ...unrelated, title: "Renamed task" },
        });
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

    it("keeps an in-flight upload pending through reconnect", async () => {
      const { connection, signal } = await startUpload();
      await act(() => connection.onStatusChange?.("disconnected"));
      expect(manager!.getByTid(tid)).toBeUndefined();
      expect(signal.aborted).toBe(false);

      await act(() => {
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(workspaceCatalog());
        connection.onControlMessage?.(tasksList([task]));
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
            connection.onControlMessage?.({ type: "task_deleted", tid }),
          );
        } else {
          await act(() => connection.onStatusChange?.("disconnected"));
          expect(signal.aborted).toBe(false);
          await act(() => {
            connection.onStatusChange?.("connected");
            connection.onControlMessage?.(workspaceCatalog());
            connection.onControlMessage?.(tasksList([], false));
          });
          expect(signal.aborted).toBe(false);
          await act(() => connection.onControlMessage?.(tasksList([])));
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
        connection.onControlMessage?.(
          tasksList([{ ...task, draft_images: stored }]),
        );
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
        connection.onControlMessage?.(
          tasksList([{ ...task, draft_images: stored }]),
        );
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

    it("keeps the preview pending until the live image list is published", async () => {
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
      testState.hidden = false;
      await act(() => {
        connection.onControlMessage?.({
          type: "draft_images_updated",
          tid,
          draft_images: stored,
        });
      });
      expect(getLiveTaskForTest!(tid)?.serverDraftImages).toEqual(stored);
      expect(manager!.getByTid(tid)?.serverDraftImages).toEqual(empty);

      // HTTP completion triggers reconciliation while the list is staged during history replay.
      await act(() => {
        finishUpload({ image, seq: stored.seq });
      });
      expect(publishedView()).toEqual({ persisted: [], pending: [pending] });

      historyEvent(1);
      historyEvent(2);
      connection.onControlMessage?.({ type: "task_history_end", tid });
      await flushAnimationFrames();
      expect(publishedView()).toEqual({ persisted: [image], pending: [] });
    });
  });

  describe("ordinary sends with shared outbox storage", () => {
    const tid = 901;
    const image = { id: "png", name: "photo.png", media_type: "image/png" };
    const storageKey = "cydo.outbox.v1";
    const ledgerKey = "cydo.outbox.accepted-draft-images.v1";
    const task = { ...activeSnapshot(tid), isProcessing: false };
    const taskWithImage = {
      ...task,
      draft_images: { images: [image], seq: 1 },
    };
    const button = () => root.querySelector<HTMLButtonElement>(".btn-send")!;
    const textarea = () => root.querySelector("textarea")!;
    const previews = () => root.querySelectorAll(".image-preview img");

    async function openComposer(
      snapshot = taskWithImage,
      renderSession?: typeof suggestionSession,
    ) {
      testState.useRealOutbox = true;
      await bootstrapProject();
      const connection = testState.connection!;
      await act(() => connection.onControlMessage?.(tasksList([snapshot])));
      const saveDraft = (
        text: string,
        trigger: Parameters<TaskManager["saveDraft"]>[2],
      ) => manager!.saveDraft(tid, text, trigger);
      renderOrdinaryComposer = (published) => {
        const current = published.getByTid(tid);
        if (!current) return null;
        if (renderSession) return renderSession(published, current.uuid);
        return h(InputBox, {
          tid,
          sessionId: current.uuid,
          serverDraft: current.serverDraft,
          recoveredDrafts: current.recoveredDrafts,
          serverDraftImages: current.serverDraftImages,
          draftImageUploads,
          ordinaryDraftStore: published.ordinaryDraftStore,
          heicConversion: published.heicConversion,
          getHeicConversion: published.getHeicConversion,
          disabled: false,
          isProcessing: current.isProcessing,
          onInterrupt: () => {},
          onSend: (text, attachments) => {
            return published.send(current.uuid, text, attachments);
          },
          onSaveDraft: saveDraft,
        });
      };
      await renderManager();
      return connection;
    }

    function suggestionSession(published: TaskManager, uuid: string) {
      const noop = () => {};
      return h(
        TaskStoreContext.Provider,
        { value: published.store },
        h(DevModeContext.Provider, {
          value: true,
          children: h(OverlayProvider, {
            children: h(SessionView, {
              uuid: uuid,
              connectionStatus: published.connectionStatus,
              tasksLoading: !published.tasksLoaded,
              isActive: true,
              heicConversion: published.heicConversion,
              getHeicConversion: published.getHeicConversion,
              draftImageUploads,
              ordinaryDraftStore: published.ordinaryDraftStore,
              onSend: published.send,
              onSuggestionOutcome: published.sendSuggestionOutcome,
              canActivateSuggestion: published.canActivateSuggestion,
              onSaveDraft: published.saveDraft,
              onInterrupt: noop,
              onKill: noop,
              onCloseStdin: noop,
              onResume: noop,
              onFork: noop,
              onUndo: noop,
              onUndoConfirm: noop,
              onUndoDismiss: noop,
              onAcknowledgeRecoveredDrafts: noop,
              onAskUserDraftEdit: noop,
              onAskUserDraftSave: noop,
              onAskUserResponse: noop,
              onPermissionDraftEdit: noop,
              onPermissionDraftSave: noop,
              onPermissionPromptResponse: noop,
              onPermissionPromptCancelTimeout: noop,
              theme: "dark",
              onToggleTheme: noop,
              onToggleSidebar: noop,
            }),
          }),
        }),
      );
    }

    async function typePrompt(prompt: string) {
      await act(() => {
        textarea().value = prompt;
        textarea().dispatchEvent(new Event("input", { bubbles: true }));
      });
    }

    it.each(["drain", "sent"] as const)(
      "keeps a pending composer clear through an outbox %s update",
      async (op) => {
        const draft = "Previously saved composer";
        const item = { id: "sealed-item", text: "Sealed prompt", images: [] };
        const before = [
          { ...item, state: op === "drain" ? "queued" : "sending" } as const,
        ];
        const after =
          op === "drain" ? [{ ...item, state: "sending" } as const] : [];
        const connection = await openComposer({
          ...taskWithImage,
          draft,
          draft_rev: 1,
          outbox: before,
        });
        expect(textarea().value).toBe(draft);
        expect(manager!.getByTid(tid)?.outbox).toEqual(before);
        vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
        await typePrompt("");
        expect(connection.saveDraft).not.toHaveBeenCalled();

        await act(() => {
          connection.onControlMessage?.({
            type: "draft_updated",
            tid,
            rev: 1,
            op,
            text: draft,
            outbox: after,
          });
        });
        expect(manager!.getByTid(tid)?.outbox).toEqual(after);

        await act(() => {
          vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
        });
        expect(textarea().value).toBe("");
        expect(connection.saveDraft).toHaveBeenCalledTimes(1);
        expect(connection.saveDraft.mock.calls[0]?.slice(0, 3)).toEqual([
          tid,
          "",
          "edit",
        ]);
      },
    );

    function failWritesTo(...keys: string[]) {
      const setItem = localStorage.setItem.bind(localStorage);
      return vi
        .spyOn(Storage.prototype, "setItem")
        .mockImplementation((key, value) => {
          if (keys.includes(key))
            throw new DOMException("outbox quota", "QuotaExceededError");
          setItem(key, value);
        });
    }

    it.each(["", "keep the peer's recovery"])(
      "shows the rejection in the origin without repeating a peer's recovery (%j)",
      async (prompt) => {
        const connection = await openComposer();
        await typePrompt(prompt);
        await act(() => {
          button().click();
        });
        const [submitted] = outbox.byTid(tid);
        expect(connection.sendMessage).toHaveBeenCalledTimes(1);
        expect(submitted?.nonce).toBe(connection.sendMessage.mock.calls[0]![2]);
        const peerClaim: OutboxEntry = {
          ...submitted!,
          cancelledWithAttachments: true,
        };
        outbox.add(peerClaim);
        await act(() => {
          rejectAdmission(connection, tid, peerClaim.nonce);
        });
        expect(manager!.serverError).toEqual({
          tid,
          message: "Request task history before sending a message",
        });
        expect(outbox.byTid(tid)).toEqual([peerClaim]);
        expect(manager!.getByTid(tid)!.optimisticNonces?.size).toBe(0);
        expect(manager!.getByTid(tid)!.recoveredDraftSeq).toBe(0);
        expect(textarea().value).toBe("");
        expect(previews()).toHaveLength(1);
      },
    );

    it("does not replay a peer-cancelled send and restores the image preview", async () => {
      const connection = await openComposer();
      expect(previews()).toHaveLength(1);
      await act(() => {
        button().click();
      });
      const [submitted] = outbox.byTid(tid);
      expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
        tid,
        [{ type: "draft_image", id: image.id }],
        submitted!.nonce,
      );
      expect(previews()).toHaveLength(0);

      await act(() => connection.onStatusChange?.("disconnected"));
      await act(() => {
        const oldValue = localStorage.getItem(storageKey);
        const newValue = JSON.stringify([
          { ...submitted, cancelledWithAttachments: true },
        ]);
        localStorage.setItem(storageKey, newValue);
        window.dispatchEvent(
          new StorageEvent("storage", {
            key: storageKey,
            oldValue,
            newValue,
            storageArea: localStorage,
          }),
        );
      });

      await act(() => {
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(serverStatus());
        connection.onControlMessage?.(workspaceCatalog());
        connection.onControlMessage?.(tasksList([taskWithImage]));
      });
      expect.soft(connection.sendMessage).toHaveBeenCalledTimes(1);
      expect(previews()).toHaveLength(1);
    });

    it("drops a deleted task's send and ledger after storage recovers at reconnect", async () => {
      const connection = await openComposer();
      await act(() => {
        button().click();
      });
      const [submitted] = outbox.byTid(tid);
      expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
        tid,
        [{ type: "draft_image", id: image.id }],
        submitted!.nonce,
      );
      const pending = localStorage.getItem(storageKey);
      expect(JSON.parse(pending!)).toEqual([submitted]);
      const ledger = JSON.stringify({ [tid]: ["previously-accepted"] });
      localStorage.setItem(ledgerKey, ledger);

      const quota = failWritesTo(storageKey, ledgerKey);
      try {
        await act(() =>
          connection.onControlMessage?.({ type: "task_deleted", tid }),
        );
        expect(manager!.getByTid(tid)).toBeUndefined();
        expect(localStorage.getItem(storageKey)).toBe(pending);
        expect(localStorage.getItem(ledgerKey)).toBe(ledger);
      } finally {
        quota.mockRestore();
      }

      await act(() => connection.onStatusChange?.("disconnected"));
      await act(() => {
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(serverStatus());
        connection.onControlMessage?.(workspaceCatalog());
        connection.onControlMessage?.(tasksList([]));
      });
      expect(connection.sendMessage).toHaveBeenCalledTimes(1);
      expect(JSON.parse(localStorage.getItem(storageKey)!)).toEqual([]);
      expect(JSON.parse(localStorage.getItem(ledgerKey)!)).not.toHaveProperty(
        String(tid),
      );
    });

    it("records only the successful suggestion retry after an image outbox write fails", async () => {
      testState.route.tid = String(tid);
      const connection = await openComposer(taskWithImage, suggestionSession);
      await subscribeToOrdinaryHistory(connection, tid);
      const prompt = "retry this photo";
      const traceId = "2026-11-28T12:00:00-7-1234abcd";
      const stream = fixtureEventStream();
      await act(() => {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          ...stream({
            type: "item/started",
            item_id: "suggested-reply",
            item_type: "text",
            text: `Try <suggestion>${prompt}</suggestion>.`,
          }),
        );
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          ...stream({
            type: "item/completed",
            item_id: "suggested-reply",
          }),
        );
        connection.onControlMessage?.({
          type: "suggestion_trace",
          tid,
          trace_id: traceId,
        });
      });
      await act(() => {
        root
          .querySelector(".suggestion-chip")!
          .dispatchEvent(
            new MouseEvent("click", { bubbles: true, shiftKey: true }),
          );
      });
      expect(textarea().value).toBe(prompt);
      const messages = manager!.getByTid(tid)!.messages;
      const quota = failWritesTo(storageKey);
      try {
        await act(() => {
          button().click();
        });

        expect.soft(connection.sendMessage).not.toHaveBeenCalled();
        expect.soft(connection.sendSuggestionOutcome).not.toHaveBeenCalled();
        expect.soft(previews()).toHaveLength(1);
        expect.soft(button().disabled).toBe(false);
        expect.soft(textarea().value).toBe(prompt);
        expect
          .soft(manager!.serverError?.message)
          .toBe(
            "Could not send: browser storage is full or unavailable. Free storage and send again.",
          );
        expect.soft(manager!.getByTid(tid)!.messages).toEqual(messages);
        expect.soft(manager!.getByTid(tid)!.isProcessing).toBe(false);
        expect(localStorage.getItem(storageKey)).toBeNull();
      } finally {
        quota.mockRestore();
      }

      const retryPrompt = "retry this photo with a caption";
      await typePrompt(retryPrompt);
      await act(() => {
        button().click();
      });
      const content = [
        { type: "text", text: retryPrompt },
        { type: "draft_image", id: image.id },
      ];
      expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
        tid,
        content,
        expect.any(String),
      );
      expect(connection.sendSuggestionOutcome).toHaveBeenCalledExactlyOnceWith(
        tid,
        { traceId, action: "fill", chipText: prompt },
        retryPrompt,
      );
      const nonce: unknown = connection.sendMessage.mock.calls[0]![2];
      expect(JSON.parse(localStorage.getItem(storageKey)!)).toEqual([
        expect.objectContaining({ tid, nonce, content }),
      ]);
    });

    it.each(["", "retry this photo"])(
      "keeps the composer available when storage blocks an image send (%j)",
      async (prompt) => {
        const connection = await openComposer();
        await typePrompt(prompt);
        const messages = manager!.getByTid(tid)!.messages;
        const quota = failWritesTo(storageKey);
        try {
          const attemptedNonce = "storage-blocked-image";
          testState.uuid = attemptedNonce;
          await act(() => {
            button().click();
          });

          expect.soft(connection.sendMessage).not.toHaveBeenCalled();
          expect.soft(previews()).toHaveLength(1);
          expect.soft(button().disabled).toBe(false);
          expect.soft(textarea().value).toBe(prompt);
          expect
            .soft(manager!.serverError?.message)
            .toBe(
              "Could not send: browser storage is full or unavailable. Free storage and send again.",
            );
          expect.soft(manager!.getByTid(tid)!.messages).toEqual(messages);
          expect.soft(manager!.getByTid(tid)!.isProcessing).toBe(false);
          expect(localStorage.getItem(storageKey)).toBeNull();
          if (!prompt) {
            await act(() => {
              rejectAdmission(connection, tid, attemptedNonce);
            });
            expect(manager!.getByTid(tid)!.recoveredDraftSeq).toBe(0);
            expect(previews()).toHaveLength(1);
          }
        } finally {
          quota.mockRestore();
        }

        await act(() => {
          button().click();
        });
        const content = [
          ...(prompt ? [{ type: "text", text: prompt }] : []),
          { type: "draft_image", id: image.id },
        ];
        expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
          tid,
          content,
          expect.any(String),
        );
        const nonce: unknown = connection.sendMessage.mock.calls[0]![2];
        expect(JSON.parse(localStorage.getItem(storageKey)!)).toEqual([
          expect.objectContaining({ tid, nonce, content }),
        ]);
      },
    );

    it("still sends text when its outbox entry cannot be stored", async () => {
      const connection = await openComposer({
        ...task,
        draft_images: { images: [], seq: 0 },
      });
      const prompt = "text only";
      await typePrompt(prompt);
      const quota = failWritesTo(storageKey);
      try {
        await act(() => {
          button().click();
        });
        expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
          tid,
          [{ type: "text", text: prompt }],
          expect.any(String),
        );
        expect(localStorage.getItem(storageKey)).toBeNull();
      } finally {
        quota.mockRestore();
      }
    });
  });

  it.each(["acceptance", "rejection", "unindexed rejection"] as const)(
    "stores ordinary attachment references in display order and reconciles previews after %s",
    async (outcome) => {
      testState.useRealOutbox = true;
      const prompt = "retry this photo";
      const tid = 901;
      if (outcome === "acceptance") testState.route.tid = String(tid);
      await bootstrapProject();
      const connection = testState.connection!;
      const images = [
        { id: "png", name: "first.png", media_type: "image/png" },
        { id: "heic", name: "IMG.HEIC", media_type: "image/jpeg" },
      ];
      const stored = { images, seq: images.length };
      const consumed = { images: [], seq: stored.seq };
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
      await act(() => {
        connection.onControlMessage?.(serverStatus(1));
        connection.onControlMessage?.(
          tasksList([{ ...activeSnapshot(tid), draft_images: stored }]),
        );
      });
      if (outcome === "acceptance") {
        expect(connection.requestHistory).toHaveBeenCalledWith(tid, "", 1, 0);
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
      }
      const task = manager!.getByTid(tid)!;
      const previews = () =>
        Array.from(root.querySelectorAll(".image-preview img"), (image) =>
          image.getAttribute("src"),
        );
      const urls = images.map(
        ({ id }) => `/_/api/draft-image?tid=${tid}&id=${id}`,
      );
      renderOrdinaryComposer = (published) =>
        h(InputBox, {
          tid,
          sessionId: task.uuid,
          recoveredDrafts: published.getByTid(tid)!.recoveredDrafts,
          serverDraftImages: published.getByTid(tid)!.serverDraftImages,
          draftImageUploads,
          ordinaryDraftStore: published.ordinaryDraftStore,
          heicConversion: published.heicConversion,
          getHeicConversion: published.getHeicConversion,
          disabled: false,
          isProcessing: false,
          onInterrupt: () => {},
          onSend: (text, attachments) => {
            return published.send(task.uuid, text, attachments);
          },
        });
      await renderManager();
      expect(previews()).toEqual(urls);
      await act(() => {
        const input = root.querySelector("textarea")!;
        input.value = prompt;
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });
      await act(() => {
        root.querySelector<HTMLButtonElement>(".btn-send")!.click();
      });

      const [submitted] = outbox.byTid(tid);
      expect(submitted?.attachmentNames).toEqual(["first.png", "IMG.HEIC"]);
      expect(submitted?.content).toEqual([
        { type: "text", text: prompt },
        { type: "draft_image", id: "png" },
        { type: "draft_image", id: "heic" },
      ]);
      expect(previews()).toEqual([]);

      if (outcome === "acceptance") {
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
        testState.hidden = false;
        await act(() => {
          connection.onControlMessage?.({
            type: "draft_images_updated",
            tid,
            draft_images: consumed,
          });
        });
        expect(getLiveTaskForTest!(tid)?.serverDraftImages).toEqual(consumed);
        expect(manager!.getByTid(tid)?.serverDraftImages).toEqual(stored);

        await act(() => {
          acceptSubmission(tid, submitted!.nonce, prompt);
        });
        await flushAnimationFrames();
        expect(outbox.byTid(tid)).toEqual([]);
        expect(manager!.getByTid(tid)?.serverDraftImages).toEqual(stored);
        expect(previews()).toEqual([]);

        historyEvent(1);
        historyEvent(2);
        connection.onControlMessage?.({ type: "task_history_end", tid });
        await flushAnimationFrames();
        expect(manager!.getByTid(tid)?.serverDraftImages).toEqual(consumed);
        expect(previews()).toEqual([]);
        return;
      }

      await act(() => {
        connection.onControlMessage?.({
          type: "cydo/submission_rejected",
          correlation_id: submitted!.nonce,
          tid,
          kind: "attachment_rejected",
          ...(outcome === "rejection" && { attachment: 1 }),
          reason: "image is no longer in the draft",
        });
      });

      expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(prompt);
      expect(outbox.byTid(tid).some(isPendingSend)).toBe(false);
      expect(manager!.serverError?.message).toBe(
        outcome === "rejection"
          ? "Could not send IMG.HEIC: image is no longer in the draft"
          : "Could not send images: image is no longer in the draft",
      );
      expect(previews()).toEqual(urls);
    },
  );

  it.each([false, true])(
    "restores a session-ended draft once with reload first = %s",
    async (reloadFirst) => {
      await renderManager();
      const connection = testState.connection!;
      const tid = 901;
      const text = "keep this draft";
      await act(() => {
        connection.onControlMessage?.({
          type: "task_updated",
          task: activeSnapshot(tid),
        });
        manager!.send(manager!.getByTid(tid)!.uuid, text);
        replyWithEmptyHistory(connection, tid);
      });
      const entry = testState.outboxEntries[0]!;
      const receipt = {
        type: "cydo/submission_rejected",
        correlation_id: entry.nonce,
        tid,
        kind: "session_ended",
        reason: "Session ended before the message was delivered",
      } as const;
      const reload = { type: "task_reload", tid, reason: "exit" } as const;
      await act(() => {
        connection.onControlMessage?.(reloadFirst ? reload : receipt);
        connection.onControlMessage?.(reloadFirst ? receipt : reload);
        connection.onControlMessage?.(receipt);
        if (reloadFirst) replyWithEmptyHistory(connection, tid);
      });
      expect(manager!.serverError).toBeNull();
      expect(testState.addToast).toHaveBeenCalledExactlyOnceWith(
        "error",
        receipt.reason,
      );
      const task = manager!.getByTid(tid)!;
      expect(task.recoveredDrafts).toEqual([]);
      expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(text);
      const writeId = requireWriteId(connection.saveDraft.mock.lastCall![3]);
      expect(writeId).not.toBe(entry.nonce);
      expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
        tid,
        text,
        "recovery",
        writeId,
      );
      expect(testState.outboxEntries).toEqual([
        { ...entry, content: [], recoveredDraft: text },
      ]);
      expect(connection.sendMessage).toHaveBeenCalledTimes(1);
    },
  );

  it.each([
    {
      kind: "history_cancelled",
      newerDraft: undefined,
      expected: "old draft\n\nnew text",
    },
    {
      kind: "history_cancelled",
      newerDraft: "typed while send was pending",
      expected: "typed while send was pending\n\nnew text",
    },
    {
      kind: "session_ended",
      newerDraft: "typed while send was pending",
      expected: "typed while send was pending\n\nnew text",
    },
  ] as const)(
    "claims a replayed $kind receipt after reload",
    async ({ kind, newerDraft, expected }) => {
      await renderManager();
      const connection = testState.connection!;
      const tid = 901;
      const nonce = "replayed-after-close";
      const reason = "Message was cancelled";
      testState.outbox.add({
        tid,
        nonce,
        content: [{ type: "text", text: "new text" }],
        createdAt: 0,
        ...(newerDraft ? { replacesDraft: true } : {}),
      });
      await act(() => {
        connection.onControlMessage?.(workspaceCatalog());
        connection.onControlMessage?.(
          tasksList([{ ...activeSnapshot(tid), draft: "old draft" }]),
        );
      });
      const current = manager!.getByTid(tid)!;
      manager!.ordinaryDraftStore.ensure(
        current.uuid,
        current.serverDraft ?? "",
      );
      expect(connection.requestHistory).toHaveBeenCalledWith(tid, "", 500, 0);
      expect(connection.sendMessage).toHaveBeenCalledTimes(1);
      await act(() => {
        replyWithEmptyHistory(connection, tid);
      });
      expect(
        connection.requestHistory.mock.invocationCallOrder[0]!,
      ).toBeLessThan(connection.sendMessage.mock.invocationCallOrder[0]!);
      if (newerDraft)
        manager!.ordinaryDraftStore.write(current.uuid, newerDraft);
      const receipt = {
        type: "cydo/submission_rejected",
        tid,
        kind,
        reason,
        correlation_id: nonce,
      } as const;
      await act(() => {
        connection.onControlMessage?.({
          type: "task_reload",
          tid,
          reason: "exit",
        });
        connection.onControlMessage?.(receipt);
        connection.onControlMessage?.(receipt);
        replyWithEmptyHistory(connection, tid);
      });
      const task = manager!.getByTid(tid)!;
      expect(task.recoveredDrafts).toEqual([]);
      expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(expected);
      const writeId = requireWriteId(connection.saveDraft.mock.lastCall![3]);
      expect(writeId).not.toBe(nonce);
      expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
        tid,
        expected,
        "recovery",
        writeId,
      );
      expect(testState.outboxEntries).toMatchObject([
        { nonce, recoveredDraft: expected },
      ]);
      if (kind === "session_ended") {
        expect(manager!.serverError).toBeNull();
        expect(testState.addToast).toHaveBeenCalledExactlyOnceWith(
          "error",
          reason,
        );
      } else {
        expect(manager!.serverError).toEqual({ message: reason, tid });
        expect(testState.addToast).not.toHaveBeenCalled();
      }
      await act(() =>
        connection.onControlMessage?.({
          type: "task_write_result",
          tid,
          correlation_id: writeId,
        }),
      );
      expect(testState.outboxEntries).toEqual([]);
    },
  );

  it.each([false, true])(
    "requests background history on reload with pending sends = %s",
    async (pending) => {
      await renderManager();
      const connection = testState.connection!;
      const tid = 901;
      await act(() => {
        connection.onControlMessage?.({
          type: "task_updated",
          task: activeSnapshot(tid),
        });
        if (pending)
          manager!.send(manager!.getByTid(tid)!.uuid, "waiting for acceptance");
      });
      connection.requestHistory.mockClear();
      await act(() =>
        connection.onControlMessage?.({
          type: "task_reload",
          tid,
          reason: "exit",
        }),
      );
      expect(connection.requestHistory.mock.calls).toEqual(
        pending ? [[tid, "", 500, 0]] : [],
      );
      if (pending) {
        const nonce = testState.outboxEntries[0]!.nonce;
        await act(() =>
          connection.onUnconfirmedUserMessage?.(
            tid,
            {
              type: "item/started",
              item_id: "accepted-after-reload",
              item_type: "user_message",
              content: [{ type: "text", text: "waiting for acceptance" }],
            },
            nonce,
            undefined,
            undefined,
            undefined,
            undefined,
            null,
          ),
        );
        expect(testState.outboxEntries).toEqual([]);
      }
    },
  );

  it("retains an image-only cancellation locally without replay", async () => {
    await renderManager();
    const connection = testState.connection!;
    const tid = 901;
    const nonce = "cancelled-image";
    const image = {
      type: "image",
      data: "aW1hZ2U=",
      media_type: "image/png",
    };
    const entry = {
      tid,
      nonce,
      content: [image],
      createdAt: 0,
    };
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(tasksList([activeSnapshot(tid)]));
    });
    testState.outbox.add(entry);
    const receipt = {
      type: "cydo/submission_rejected",
      tid,
      correlation_id: nonce,
      kind: "session_ended",
      reason: "Session ended before submission",
    } as const;
    await act(() => connection.onControlMessage?.(receipt));
    expect(testState.outboxEntries).toEqual([
      { ...entry, cancelledWithAttachments: true },
    ]);
    expect(connection.saveDraft).not.toHaveBeenCalled();
    expect(testState.addToast).toHaveBeenCalledWith("error", receipt.reason);

    await act(() => {
      connection.onStatusChange?.("disconnected");
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(serverStatus());
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(tasksList([activeSnapshot(tid)]));
      connection.onControlMessage?.(receipt);
    });
    expect(connection.sendMessage).not.toHaveBeenCalled();
    expect(testState.outboxEntries).toEqual([
      { ...entry, cancelledWithAttachments: true },
    ]);
    expect(testState.addToast).toHaveBeenCalledTimes(1);
  });

  it("keeps the app mounted when replay history reaches a closing socket", async () => {
    await renderManager();
    const connection = testState.connection!;
    const tid = 901;
    const entry = {
      tid,
      nonce: "closing-during-replay",
      content: [{ type: "text", text: "keep this queued" }],
      createdAt: 0,
    };
    testState.outbox.add(entry);
    // CLOSING can be visible through readyState before the close event
    // clears the manager's current connection epoch.
    connection.requestHistory.mockReturnValueOnce(false);
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(tasksList([activeSnapshot(tid)]));
    });
    expect(connection.requestHistory).toHaveBeenCalledWith(tid, "", 500, 0);
    expect(testState.outboxEntries).toEqual([entry]);
    expect(connection.sendMessage).not.toHaveBeenCalled();

    await act(() => connection.onStatusChange?.("disconnected"));
    await act(() => connection.onStatusChange?.("connected"));
    connection.onControlMessage?.(serverStatus());
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(tasksList([activeSnapshot(tid)]));
    });
    await act(() => {
      replyWithEmptyHistory(connection, tid);
    });
    expect(connection.sendMessage).toHaveBeenCalledWith(
      tid,
      entry.content,
      entry.nonce,
    );
  });

  it("leaves an unsent entry available for replay when the socket closes", async () => {
    await renderManager();
    const connection = testState.connection!;
    const tid = 901;
    connection.sendMessage.mockReturnValueOnce(false);
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: activeSnapshot(tid),
      });
      manager!.send(manager!.getByTid(tid)!.uuid, "still queued");
      replyWithEmptyHistory(connection, tid);
    });
    const entries = [...testState.outboxEntries];
    expect(entries).toHaveLength(1);
    await act(() =>
      connection.onControlMessage?.({
        type: "task_reload",
        tid,
        reason: "exit",
      }),
    );
    expect(testState.outboxEntries).toEqual(entries);
  });

  it.each([
    { observerFirst: true, duplicateInObserver: false },
    { observerFirst: false, duplicateInObserver: false },
    { observerFirst: true, duplicateInObserver: true },
  ])(
    "restores a replayed cancellation (observer reload first: $observerFirst, duplicate receipt in observer: $duplicateInObserver)",
    async ({ observerFirst, duplicateInObserver }) => {
      // Each browser tab has its own module state and manager, and both
      // access the same mocked localStorage outbox.
      vi.resetModules();
      const { useTaskManager: useObserverManager } =
        await import("./useSessionManager");
      const observerRoot = document.createElement("div");
      const observerToast = vi.fn();
      const observerImages = createControlledImageStore();
      function Observer() {
        useObserverManager(observerToast, observerImages);
        return null;
      }
      await act(() => {
        render(h(Observer, {}), observerRoot);
      });
      const observer = testState.connection!;
      try {
        const tid = 901;
        const text = "message replayed after reconnect";
        const nonce = "reconnected-sender";
        const taskList = {
          type: "tasks_list",
          complete: true,
          tasks: [activeSnapshot(tid)],
        } satisfies ControlMessage;
        await act(() => {
          observer.onControlMessage?.(workspaceCatalog());
          observer.onControlMessage?.(taskList);
        });
        testState.outbox.add({
          tid,
          nonce,
          content: [{ type: "text", text }],
          createdAt: Date.now(),
        });

        await renderManager();
        const sender = testState.connection!;
        expect(sender).not.toBe(observer);
        await act(() => {
          sender.onControlMessage?.(workspaceCatalog());
          sender.onControlMessage?.(taskList);
        });
        await act(() => {
          replyWithEmptyHistory(sender, tid);
        });
        expect(sender.sendMessage).toHaveBeenCalledExactlyOnceWith(
          tid,
          [{ type: "text", text }],
          nonce,
        );
        expect(manager!.getByTid(tid)!.messages).toEqual([]);
        expect(observer.sendMessage).not.toHaveBeenCalled();

        const reload = { type: "task_reload", tid, reason: "exit" } as const;
        const reason = "Session ended before the message was delivered";
        const receipt = {
          type: "cydo/submission_rejected",
          correlation_id: nonce,
          tid,
          kind: "session_ended",
          reason,
        } as const;
        await act(() => {
          if (observerFirst) {
            observer.onControlMessage?.(reload);
            expect(testState.outboxEntries.map((entry) => entry.nonce)).toEqual(
              [nonce],
            );
          }
          sender.onControlMessage?.(reload);
          if (!observerFirst) observer.onControlMessage?.(reload);
          sender.onControlMessage?.(receipt);
          sender.onControlMessage?.(receipt);
          replyWithEmptyHistory(sender, tid);
        });
        if (duplicateInObserver) {
          await act(() => observer.onControlMessage?.(receipt));
          expect(testState.outboxEntries).toMatchObject([
            { nonce, content: [], recoveredDraft: text },
          ]);
        }
        const task = manager!.getByTid(tid)!;
        expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(text);
        const writeId = requireWriteId(sender.saveDraft.mock.lastCall![3]);
        expect(writeId).not.toBe(nonce);
        expect(sender.saveDraft).toHaveBeenCalledExactlyOnceWith(
          tid,
          text,
          "recovery",
          writeId,
        );
        expect(testState.addToast).toHaveBeenCalledExactlyOnceWith(
          "error",
          reason,
        );
        expect(observer.saveDraft).not.toHaveBeenCalled();
        expect(observerToast).not.toHaveBeenCalled();
      } finally {
        await act(() => {
          render(null, observerRoot);
        });
      }
    },
  );

  it.each([false, true])(
    "keeps an unaccepted send recoverable after sender closes (early peer replay: %s)",
    async (earlyReplay) => {
      vi.resetModules();
      const { useTaskManager: usePeerManager } =
        await import("./useSessionManager");
      const peerRoot = document.createElement("div");
      const thirdRoot = document.createElement("div");
      const peerImages = createControlledImageStore();
      const peerToast = vi.fn();
      function Peer() {
        usePeerManager(peerToast, peerImages);
        return null;
      }
      await renderManager();
      const sender = testState.connection!;
      const tid = 901;
      const draft = "unaccepted message from closing tab";
      const list = {
        type: "tasks_list",
        complete: true,
        tasks: [activeSnapshot(tid)],
      } satisfies ControlMessage;
      await act(() => {
        sender.onControlMessage?.(workspaceCatalog());
        sender.onControlMessage?.(list);
      });
      await subscribeToOrdinaryHistory(sender, tid);
      await act(() => {
        manager!.send(manager!.getByTid(tid)!.uuid, draft);
      });
      const entry = testState.outboxEntries[0]!;
      expect(sender.sendMessage).toHaveBeenCalledExactlyOnceWith(
        tid,
        entry.content,
        entry.nonce,
      );

      // The original server-side attempt still owns the nonce after disconnect.
      await act(() => sender.onStatusChange?.("disconnected"));
      try {
        await act(() => {
          render(h(Peer, {}), peerRoot);
        });
        const peer = testState.connection!;
        if (earlyReplay) {
          await act(() => {
            peer.onControlMessage?.(workspaceCatalog());
            peer.onControlMessage?.(list);
          });
          await act(() => {
            replyWithEmptyHistory(peer, tid);
          });
          expect(peer.sendMessage).toHaveBeenCalledExactlyOnceWith(
            tid,
            entry.content,
            entry.nonce,
          );
          // handleUserMessage silently discards the replay while the original nonce is leased.
        }

        // The original attempt exits without acceptance. task_reload is broadcast,
        // but session_ended only targets the original, now disconnected, socket.
        await act(() => {
          peer.onControlMessage?.({ type: "task_reload", tid, reason: "exit" });
          if (earlyReplay) replyWithEmptyHistory(peer, tid);
        });
        vi.resetModules();
        const { useTaskManager: useReopenedManager } =
          await import("./useSessionManager");
        function Reopened() {
          useReopenedManager(peerToast, peerImages);
          return null;
        }
        await act(() => {
          render(h(Reopened, {}), thirdRoot);
        });
        const reopened = testState.connection!;
        await act(() => {
          reopened.onControlMessage?.(workspaceCatalog());
          reopened.onControlMessage?.(list);
        });
        await act(() => {
          replyWithEmptyHistory(reopened, tid);
        });
        expect(peerToast).not.toHaveBeenCalled();
        expect(reopened.sendMessage).toHaveBeenCalledExactlyOnceWith(
          tid,
          entry.content,
          entry.nonce,
        );
      } finally {
        await act(() => {
          render(null, thirdRoot);
          render(null, peerRoot);
        });
      }
    },
  );

  it.each([
    "delivery failure",
    "acceptance",
    "session ended with older input",
  ] as const)("settles %s across a task reload", async (outcome) => {
    await renderManager();
    const connection = testState.connection!;
    const tid = 901;
    const text = "new submission";
    const olderText = "older accepted input";
    const olderNonce = "older-accepted";
    const accept = (nonce: string, content: string) =>
      connection.onUnconfirmedUserMessage?.(
        tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: nonce,
          content: [{ type: "text", text: content }],
        },
        nonce,
        undefined,
        undefined,
        undefined,
        undefined,
        null,
      );
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: {
          ...activeSnapshot(tid),
          driver: "claude",
          runtime_driver: "claude",
        },
      });
    });
    await subscribeToOrdinaryHistory(connection, tid);
    await act(() => {
      if (outcome === "session ended with older input")
        accept(olderNonce, olderText);
      manager!.send(manager!.getByTid(tid)!.uuid, text);
    });
    const entry = testState.outboxEntries[0]!;
    const { nonce } = entry;
    const reason = "Submission did not reach the agent";
    testState.hidden = false;
    await act(() => {
      connection.onControlMessage?.({
        type: "task_reload",
        tid,
        reason: "exit",
      });
      expect(testState.outboxEntries).toEqual([entry]);
    });
    await flushAnimationFrames();
    await act(() => {
      if (outcome === "acceptance") {
        accept(nonce, text);
      } else {
        if (outcome === "delivery failure")
          replyWithEmptyHistory(connection, tid);
        connection.onControlMessage?.({
          type: "cydo/submission_rejected",
          tid,
          correlation_id: nonce,
          kind:
            outcome === "delivery failure"
              ? "delivery_failed"
              : "session_ended",
          reason,
        });
      }
      if (outcome !== "delivery failure")
        replyWithEmptyHistory(connection, tid);
      testState.hidden = true;
      for (const [id, frame] of testState.animationFrames) {
        testState.animationFrames.delete(id);
        frame(0);
      }
    });
    const task = manager!.getByTid(tid)!;
    expect(task.recoveredDrafts.map(({ text }) => text)).toEqual(
      outcome === "session ended with older input" ? [olderText] : [],
    );
    if (outcome === "acceptance") {
      expect(testState.outboxEntries).toEqual([]);
      expect(connection.saveDraft).not.toHaveBeenCalled();
    } else {
      expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(text);
      const writeId = requireWriteId(connection.saveDraft.mock.lastCall![3]);
      expect(writeId).not.toBe(nonce);
      expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
        tid,
        text,
        "recovery",
        writeId,
      );
      expect(testState.outboxEntries).toEqual([
        { ...entry, content: [], recoveredDraft: text },
      ]);
    }
    expect(manager!.serverError).toEqual(
      outcome === "delivery failure" ? { message: reason, tid } : null,
    );
    if (outcome === "session ended with older input") {
      expect(testState.addToast).toHaveBeenCalledExactlyOnceWith(
        "error",
        reason,
      );
    } else {
      expect(testState.addToast).not.toHaveBeenCalled();
    }
  });

  it("replays a claimed session-ended draft after disconnect before draft acknowledgement", async () => {
    await renderManager();
    const connection = testState.connection!;
    const tid = 901;
    const text = "recover after reconnect";
    const snapshot = () => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.({
        type: "tasks_list",
        complete: true,
        tasks: [activeSnapshot(tid)],
      });
    };
    await act(snapshot);
    const uuid = manager!.getByTid(tid)!.uuid;
    await act(() => {
      manager!.send(uuid, text);
    });
    const entry = testState.outboxEntries[0]!;
    const { nonce } = entry;
    await act(() => {
      connection.onControlMessage?.({
        type: "task_reload",
        tid,
        reason: "exit",
      });
      connection.onControlMessage?.({
        type: "cydo/submission_rejected",
        correlation_id: nonce,
        tid,
        kind: "session_ended",
        reason: "Session ended",
      });
      replyWithEmptyHistory(connection, tid);
      connection.onStatusChange?.("disconnected");
    });
    const writeId = requireWriteId(connection.saveDraft.mock.lastCall![3]);
    expect(writeId).not.toBe(nonce);
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      tid,
      text,
      "recovery",
      writeId,
    );
    expect(testState.outboxEntries).toEqual([
      { ...entry, content: [], recoveredDraft: text },
    ]);
    connection.sendMessage.mockClear();
    connection.saveDraft.mockClear();
    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(serverStatus());
      snapshot();
    });
    expect(manager!.ordinaryDraftStore.read(manager!.getByTid(tid)!.uuid)).toBe(
      text,
    );
    const replayId = requireWriteId(connection.saveDraft.mock.lastCall![3]);
    expect(replayId).not.toBe(nonce);
    expect(replayId).not.toBe(writeId);
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      tid,
      text,
      "recovery_replay",
      replayId,
    );
    expect(connection.sendMessage).not.toHaveBeenCalled();
    await act(() =>
      connection.onControlMessage?.({
        type: "task_write_result",
        tid,
        correlation_id: replayId,
      }),
    );
    expect(testState.outboxEntries).toEqual([]);
  });

  it("replays recovered text from a cancelled mixed submission after a lost draft write", async () => {
    await renderManager();
    const connection = testState.connection!;
    const tid = 901;
    const text = "recover after reconnect";
    const snapshot = () => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.({
        type: "tasks_list",
        complete: true,
        tasks: [activeSnapshot(tid)],
      });
    };
    await act(snapshot);
    const uuid = manager!.getByTid(tid)!.uuid;
    await act(() => {
      manager!.send(uuid, text, [
        {
          id: "image",
          name: "image.png",
          media_type: "image/png",
        },
      ]);
    });
    const entry = testState.outboxEntries[0]!;
    expect(entry.content).toEqual([
      { type: "text", text },
      { type: "draft_image", id: "image" },
    ]);
    const { nonce } = entry;
    await act(() => {
      connection.onControlMessage?.({
        type: "task_reload",
        tid,
        reason: "exit",
      });
      connection.onControlMessage?.({
        type: "cydo/submission_rejected",
        correlation_id: nonce,
        tid,
        kind: "session_ended",
        reason: "Session ended",
      });
      replyWithEmptyHistory(connection, tid);
      connection.onStatusChange?.("disconnected");
    });
    const [retained, recovery] = testState.outboxEntries;
    expect(retained).toEqual({ ...entry, cancelledWithAttachments: true });
    expect(recovery).toMatchObject({ tid, content: [], recoveredDraft: text });
    const recoveryNonce = recovery!.nonce;
    expect(recoveryNonce).not.toBe(nonce);
    const writeId = requireWriteId(connection.saveDraft.mock.lastCall![3]);
    expect(writeId).not.toBe(recoveryNonce);
    expect(writeId).not.toBe(nonce);
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      tid,
      text,
      "recovery",
      writeId,
    );
    connection.sendMessage.mockClear();
    connection.saveDraft.mockClear();
    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(serverStatus());
      snapshot();
    });
    expect(connection.sendMessage).not.toHaveBeenCalled();
    expect(manager!.ordinaryDraftStore.read(manager!.getByTid(tid)!.uuid)).toBe(
      text,
    );
    const replayId = requireWriteId(connection.saveDraft.mock.lastCall![3]);
    expect(replayId).not.toBe(recoveryNonce);
    expect(replayId).not.toBe(nonce);
    expect(replayId).not.toBe(writeId);
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      tid,
      text,
      "recovery_replay",
      replayId,
    );
    await act(() =>
      connection.onControlMessage?.({
        type: "task_write_result",
        tid,
        correlation_id: replayId,
      }),
    );
    expect(testState.outboxEntries).toEqual([retained]);
  });

  it("persists the latest edit after a peer changes a cancelled draft", async () => {
    const view = await prepareEditableDraft();
    const connection = testState.connection!;
    const nonce = "cancelled-peer-draft";
    testState.uuid = nonce;
    await act(() => {
      view.onSubmit(view.text, []);
    });
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      connection.onControlMessage?.({
        type: "draft_updated",
        tid: 71,
        rev: 1,
        op: "set",
        text: "peer draft",
      });
      connection.onControlMessage?.({
        type: "cydo/submission_rejected",
        correlation_id: nonce,
        tid: 71,
        kind: "session_ended",
        reason: "Session ended",
      });
    });
    const recovery = testState.outboxEntries[0]!;
    expect(recovery).toMatchObject({ tid: 71, recoveredDraft: view.text });
    const current = (await renderManager()).draftView as DraftViewSnapshot;
    const edited = view.text + " edited";
    connection.saveDraft.mockClear();
    await act(() => {
      current.onTextChange(edited);
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    const writeId = requireWriteId(connection.saveDraft.mock.lastCall![3]);
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      71,
      edited,
      "controlled_edit",
      writeId,
    );
    const replacement = testState.outboxEntries[0]!;
    expect(replacement.recoveredDraft).toBe(edited);
    expect(replacement.nonce).not.toBe(recovery.nonce);
    await act(() => {
      connection.onControlMessage?.({
        type: "task_write_result",
        tid: 71,
        correlation_id: writeId,
      });
      connection.onStatusChange?.("disconnected");
    });
    expect(testState.outboxEntries).toEqual([]);
    connection.saveDraft.mockClear();
    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(tasksList([activeSnapshot(71)]));
    });
    expect(connection.saveDraft).not.toHaveBeenCalled();
  });

  it("retains a cancelled existing draft submission's images in the outbox", async () => {
    const view = await prepareEditableDraft();
    await publishDraftImages(71);
    const nonce = "cancelled-first-send";
    testState.uuid = nonce;
    await act(() => {
      view.onSubmit(view.text, [storedDraftImage]);
    });
    const entry = testState.outboxEntries.find((item) => item.nonce === nonce);
    expect(entry?.content).toEqual(
      expect.arrayContaining([
        { type: "draft_image", id: storedDraftImage.id },
      ]),
    );
    const reason = "Session ended";
    await act(() =>
      testState.connection!.onControlMessage?.({
        type: "cydo/submission_rejected",
        kind: "session_ended",
        tid: 71,
        correlation_id: nonce,
        reason,
      }),
    );
    expect(manager!.draftView?.text).toBe(view.text);
    expect(testState.addToast).toHaveBeenCalledWith("error", reason);
    expect(testState.outboxEntries).toEqual([
      { ...entry, cancelledWithAttachments: true },
    ]);
    const connection = testState.connection!;
    connection.saveDraft.mockClear();
    await act(() => {
      connection.onStatusChange?.("disconnected");
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(tasksList([activeSnapshot(71)]));
    });
    expect(connection.saveDraft).not.toHaveBeenCalled();
  });

  it("merges with the current ordinary draft and keeps an existing rejection diagnostic", async () => {
    await renderManager();
    const connection = testState.connection!;
    const draftListener = vi.fn();
    const reason = "no active turn to steer";
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...activeSnapshot(901), draft: "old server draft" },
      } satisfies ControlMessage);
      const task = manager!.getByTid(901)!;
      manager!.ordinaryDraftStore.ensure(task.uuid, "current ordinary draft");
      manager!.ordinaryDraftStore.register(task.uuid, draftListener);
      manager!.send(task.uuid, "retry this message");
      deliverFixtureEvent(
        connection.onTaskMessage,
        901,
        {
          type: "cydo/task_diagnostic",
          severity: "error",
          subject: "Failed to submit message",
          body: reason,
        },
        undefined,
        undefined,
        { rowBase: null },
      );
      connection.onControlMessage?.({
        type: "cydo/submission_rejected",
        correlation_id: testState.outboxEntries[0]!.nonce,
        tid: 901,
        kind: "delivery_failed",
        reason,
      } satisfies ControlMessage);
    });

    const draft = "current ordinary draft\n\nretry this message";
    expect(draftListener.mock.calls).toEqual([
      ["current ordinary draft"],
      [draft],
    ]);
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      901,
      draft,
      "recovery",
      expect.any(String),
    );
    expect(manager!.getByTid(901)!.messages).toMatchObject([
      {
        type: "diagnostic",
        diagnostic: { subject: "Failed to submit message" },
      },
    ]);
    expect(manager!.serverError).toBeNull();
  });

  it.each(["accepted", "rejected"] as const)(
    "settles a message %s just before disconnect without replaying it",
    async (outcome) => {
      await renderManager();
      const connection = testState.connection!;
      const snapshot = () => {
        connection.onControlMessage?.(workspaceCatalog());
        connection.onControlMessage?.({
          type: "tasks_list",
          complete: true,
          tasks: [activeSnapshot(901)],
        });
      };
      await act(snapshot);
      const text = "follow-up at disconnect";
      await act(() => {
        manager!.send(manager!.getByTid(901)!.uuid, text);
      });
      const nonce = testState.outboxEntries[0]!.nonce;
      connection.sendMessage.mockClear();

      // The first save is lost. No draft receipt or server draft arrives.
      connection.saveDraft.mockImplementationOnce(() => false);
      testState.hidden = false;
      await act(() => {
        if (outcome === "rejected") {
          rejectSubmission(nonce, 901);
        } else {
          connection.onUnconfirmedUserMessage?.(
            901,
            {
              type: "item/started",
              item_type: "user_message",
              item_id: "accepted-message",
            },
            nonce,
            undefined,
            undefined,
            undefined,
            undefined,
            null,
          );
          expect(testState.outboxEntries).toEqual([]);
          expect(testState.animationFrames.size).toBe(1);
        }
        connection.onStatusChange?.("disconnected");
      });

      expect(testState.outboxEntries).toMatchObject(
        outcome === "rejected" ? [{ nonce, recoveredDraft: text }] : [],
      );
      testState.hidden = true;
      await act(() => {
        connection.onStatusChange?.("connected");
        snapshot();
      });

      expect(connection.sendMessage).not.toHaveBeenCalled();
      if (outcome === "accepted") return;

      const task = manager!.getByTid(901)!;
      expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(text);
      const [lostId, replayId] = connection.saveDraft.mock.calls.map(
        ([tid, draft, trigger, id], index) => {
          expect([tid, draft, trigger]).toEqual([
            901,
            text,
            index === 0 ? "recovery" : "recovery_replay",
          ]);
          return id as string;
        },
      );
      expect(connection.saveDraft).toHaveBeenCalledTimes(2);
      expect(new Set([lostId, replayId, nonce]).size).toBe(3);

      const edited = text + " edited";
      await act(() => {
        manager!.saveDraft(901, edited, "edit");
      });
      const replacement = testState.outboxEntries[0]!;
      expect(replacement.nonce).not.toBe(nonce);
      expect(replacement.recoveredDraft).toBe(edited);

      await act(() => {
        connection.onControlMessage?.({
          type: "task_write_result",
          tid: 901,
          correlation_id: replayId!,
        });
      });
      expect(testState.outboxEntries).toEqual([replacement]);

      await act(() => {
        connection.onControlMessage?.({
          type: "task_write_result",
          tid: 901,
          correlation_id: connection.saveDraft.mock.lastCall![3] as string,
        });
        connection.onStatusChange?.("disconnected");
      });
      expect(testState.outboxEntries).toEqual([]);
    },
  );

  it("settles two identical recovery saves using their own write IDs", async () => {
    const manager = await renderManager();
    const connection = testState.connection!;
    const tid = 901;
    const text = "restore this draft";
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: activeSnapshot(tid),
      });
      manager.send(manager.getByTid(tid)!.uuid, text);
      rejectSubmission(testState.outboxEntries[0]!.nonce, tid);
      manager.saveDraft(tid, text, "blur");
    });
    expect(connection.saveDraft).toHaveBeenCalledTimes(2);
    const first = connection.saveDraft.mock.calls[0]![3] as string;
    const second = connection.saveDraft.mock.calls[1]![3] as string;
    const recoveryNonce = testState.outboxEntries[0]!.nonce;
    expect(new Set([first, second, recoveryNonce]).size).toBe(3);
    await act(() => {
      for (const correlation_id of [first, second]) {
        connection.onControlMessage?.({
          type: "task_write_result",
          tid,
          correlation_id,
        });
      }
    });
    expect(testState.outboxEntries).toEqual([]);
  });

  it("requests panel settings only after an import preview is promoted", async () => {
    const manager = await renderManager();
    const connection = testState.connection!;
    const tid = 901;
    const task = { ...activeSnapshot(tid), alive: false, isProcessing: false };
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...task, status: "importable", import_workspaces: ["source"] },
      });
      manager.requestTaskSettings(tid);
    });
    expect(connection.requestTaskSettings).not.toHaveBeenCalled();
    expect(connection.requestTaskPrompts).not.toHaveBeenCalled();

    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...task, status: "completed" },
      });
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
        connection.onControlMessage?.({ type: "task_updated", task: snapshot });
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
        draft.onSubmit(draft.text, []);
        connection.onControlMessage?.({ type: "task_updated", task: launched });
      });
      const before = await renderManager();
      expect(before.getByTid(tid)?.status).toBe("active");
      expect(before.taskSettings.has(tid)).toBe(false);
      expect(before.taskPrompts[tid]).toEqual(prompts);

      await act(() => {
        connection.onControlMessage?.(
          input === "task type"
            ? {
                type: "task_updated",
                task: { ...launched, task_type: "other" },
              }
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
        connection.onControlMessage?.({ type: "task_updated", task: snapshot });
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
            : { type: "task_updated", task: { ...snapshot, ...change } },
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
      connection.onControlMessage?.({ type: "task_updated", task });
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
      expect.any(String),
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
          draft.onSubmit(draft.text, []);
        });
      }
      const reason = "The entry point was removed";
      const connection = testState.connection!;
      await act(() => {
        connection.onControlMessage?.({
          type: "cydo/submission_rejected",
          correlation_id: correlationId,
          kind: "validation",
          reason,
        });
      });
      const result = await renderManager();
      expect(result.draftView).toMatchObject({
        text: "editing create before acknowledgement",
        errors: [{ message: reason }],
        disabled: false,
      });
      expect(result.serverError).toBeNull();
      expect(connection.sendMessage).not.toHaveBeenCalled();
    },
  );

  it("preserves global handling of validation after sending the first message", async () => {
    const view = await prepareEditableDraft();
    testState.uuid = "first-message-validation";
    await act(() => {
      view.onSubmit(view.text, []);
    });
    expect(testState.outboxEntries.map(({ nonce }) => nonce)).toEqual([
      "first-message-validation",
    ]);
    const reason = "Task types for this project failed to load";
    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "cydo/submission_rejected",
        correlation_id: "first-message-validation",
        tid: 71,
        kind: "validation",
        reason,
      });
    });
    expect(manager!.serverError).toEqual({ message: reason, tid: 71 });
  });

  it("restores a queued Send to the ordinary composer when a peer starts the draft", async () => {
    const view = await prepareEditableDraft();
    const connection = testState.connection!;
    expect(connection.requestHistory).not.toHaveBeenCalled();
    await act(() => {
      view.onTitleChange("Waiting title");
      view.onSubmit(view.text, []);
    });
    expect((await renderManager()).draftView?.waiting).toBe(true);
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...activeSnapshot(71), draft: "" },
      });
    });
    const active = await renderManager();
    const task = active.getByTid(71)!;
    expect(active.ordinaryDraftStore.read(task.uuid)).toBe(view.text);
    expect(active.serverError).toEqual({
      tid: 71,
      message:
        "The task was started from another tab. This message was not sent.",
    });
    expect(connection.sendMessage).not.toHaveBeenCalled();
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      71,
      "",
      500,
      0,
    );
  });

  it.each([
    {
      scenario: "rolls back a draft entry re-default refusal beside the picker",
      picker: "entry",
      stopped: false,
      error: "No allowed default agent",
      wire: { error_field: "agent" },
    },
    {
      scenario: "rolls back a draft agent refusal beside the picker",
      picker: "agent",
      stopped: false,
      error: "This task cannot use agent 'alternate'",
      wire: {},
    },
    {
      scenario: "keeps the entry point fixed in a recovered started editor",
      picker: "entry",
      stopped: true,
      error: "This task cannot change entry point",
      wire: { error_field: "agent" },
    },
  ] as const)("$scenario", async ({ picker, stopped, error, wire }) => {
    const draft = await prepareEditableDraft();
    const connection = testState.connection!;
    if (stopped) {
      const nonce = "failed-start";
      testState.uuid = nonce;
      await act(() => {
        draft.onSubmit(draft.text, []);
      });
      expect(connection.sendMessage).toHaveBeenCalledWith(
        71,
        [{ type: "text", text: draft.text }],
        nonce,
      );
      await act(() => {
        connection.onControlMessage?.({
          type: "task_updated",
          task: { ...persistedSnapshot(71, draft.text), status: "failed" },
        });
        rejectSubmission(nonce, 71);
      });
      expect(manager!.draftView).toMatchObject({
        editorId: draft.editorId,
        text: draft.text,
        usesStoppedSelection: true,
      });
      await act(() => {
        manager!.dismissServerError();
      });
    }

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
        expect(other.disabled).toBe(stopped);
        other.click();
      } else {
        const select = agentPicker();
        expect(select.disabled).toBe(false);
        select.value = "alternate";
        select.dispatchEvent(new Event("change", { bubbles: true }));
      }
    });
    if (stopped) {
      expect(selectedEntry()).toBe("entry");
      expect(connection.setEntryPoint).not.toHaveBeenCalled();
      expect(connection.setDraftSelection).not.toHaveBeenCalled();
      return;
    }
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
        connection.onControlMessage?.(tasksList([draft]));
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
          connection.onControlMessage?.(tasksList([draft]));
        });
        expect((await renderManager()).draftView?.text).toBe(draft.draft);
        expect(connection.requestHistory).not.toHaveBeenCalled();
      }

      await act(() => {
        connection.onControlMessage?.({
          type: "task_updated",
          task: { ...activeSnapshot(71), draft: "" },
        });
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
        error: "This task does not support set_draft_selection",
      });
    });
    expect((await renderManager()).draftView).toMatchObject({
      errors: [{ message: "This task does not support set_draft_selection" }],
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

  it("removes outbox entries when deleting an ordinary task", async () => {
    await renderManager();
    await act(() => {
      testState.connection!.onControlMessage?.(
        taskCreatedMessage({
          tid: 901,
          workspace: "source",
          project_path: "/source-project",
        }) satisfies ControlMessage,
      );
      manager!.send(manager!.getByTid(901)!.uuid, "must not survive deletion");
    });
    expect(testState.outbox.byTid(901)).toHaveLength(1);

    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
        tid: 901,
      } satisfies ControlMessage);
    });

    expect(testState.outbox.removeForTask).toHaveBeenCalledWith(901);
    expect(testState.outbox.byTid(901)).toEqual([]);
    const connection = testState.connection!;
    connection.sendMessage.mockClear();
    await act(() => {
      connection.onStatusChange?.("disconnected");
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(tasksList([]));
    });
    expect(connection.sendMessage).not.toHaveBeenCalled();
  });

  it("removes outbox entries when deleting an unmaterialized task", async () => {
    await renderManager();
    testState.outboxEntries = [
      {
        tid: 902,
        nonce: "orphaned-message",
        content: [],
        createdAt: 0,
      },
    ];

    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "task_deleted",
        tid: 902,
      } satisfies ControlMessage);
    });

    expect(testState.outbox.removeForTask).toHaveBeenCalledWith(902);
    expect(testState.outbox.byTid(902)).toEqual([]);
  });

  it("does not replay an ordinary in-epoch send during its first passive outbox flush", async () => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(
        taskCreatedMessage({
          tid: 903,
          workspace: "source",
          project_path: "/source-project",
        }) satisfies ControlMessage,
      );
    });

    const task = manager!.getByTid(903);
    if (!task) throw new Error("Ordinary task did not materialize");
    testState.outbox.all.mockClear();
    await act(() => {
      connection.onControlMessage?.({
        type: "tasks_list",
        complete: true,
        tasks: [activeSnapshot(903)],
      } satisfies ControlMessage);
      render(h(ManagerProbe, {}), root);
      expect(manager!.getByTid(903)).toBeDefined();

      testState.uuid = "ordinary-open-epoch-nonce";
      manager!.send(task.uuid, "send before the first replay");
      replyWithEmptyHistory(connection, 903);
      expect(connection.sendMessage).toHaveBeenCalledTimes(1);
      expect(connection.sendMessage).toHaveBeenCalledWith(
        903,
        [{ type: "text", text: "send before the first replay" }],
        "ordinary-open-epoch-nonce",
      );
      expect(testState.outboxEntries).toEqual([
        expect.objectContaining({
          tid: 903,
          nonce: "ordinary-open-epoch-nonce",
          content: [{ type: "text", text: "send before the first replay" }],
        }),
      ]);
      render(h(ManagerProbe, {}), root);
    });

    expect(testState.outbox.all).toHaveBeenCalledTimes(1);
    expect(connection.sendMessage).toHaveBeenCalledTimes(1);
    expect(testState.outbox.remove).not.toHaveBeenCalled();
    expect(testState.outboxEntries).toEqual([
      expect.objectContaining({
        tid: 903,
        nonce: "ordinary-open-epoch-nonce",
        content: [{ type: "text", text: "send before the first replay" }],
      }),
    ]);
  });

  it("replays an unacknowledged Codex send once after requesting history on reconnect", async () => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(
        taskCreatedMessage({
          tid: 904,
          workspace: "source",
          project_path: "/source-project",
        }) satisfies ControlMessage,
      );
    });

    const task = manager!.getByTid(904);
    if (!task) throw new Error("Ordinary task did not materialize");
    await subscribeToOrdinaryHistory(connection, 904);
    testState.uuid = "retry-after-reset-nonce";
    await act(() => {
      manager!.send(task.uuid, "retry in the next epoch");
    });
    expect(connection.sendMessage).toHaveBeenCalledTimes(1);
    connection.sendMessage.mockClear();
    connection.requestHistory.mockClear();
    testState.outbox.all.mockClear();

    await act(() => {
      connection.onStatusChange?.("disconnected");
    });
    expect(testState.outboxEntries).toEqual([
      expect.objectContaining({
        tid: 904,
        nonce: "retry-after-reset-nonce",
        content: [{ type: "text", text: "retry in the next epoch" }],
      }),
    ]);

    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(serverStatus());
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.({
        type: "tasks_list",
        complete: true,
        tasks: [{ ...activeSnapshot(904), driver: "codex" }],
      } satisfies ControlMessage);
      render(h(ManagerProbe, {}), root);
      expect(manager!.getByTid(904)).toBeDefined();
      render(h(ManagerProbe, {}), root);
    });

    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      904,
      "",
      500,
      0,
      { epoch: "test-epoch", generation: 1, length: 0, window_start: 0 },
    );
    expect(testState.outbox.all).toHaveBeenCalledTimes(1);
    expect(connection.sendMessage).toHaveBeenCalledTimes(1);
    await act(() => {
      connection.onControlMessage?.({
        type: "task_history_start",
        outline: [],
        tid: 904,
        total: 0,
        window_start: 0,
        history_length: 0,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
    });
    expect(connection.sendMessage).toHaveBeenCalledTimes(1);
    await act(() => {
      connection.onControlMessage?.({ type: "task_history_end", tid: 904 });
    });
    expect(connection.sendMessage).toHaveBeenCalledTimes(1);
    expect(connection.sendMessage).toHaveBeenCalledWith(
      904,
      [{ type: "text", text: "retry in the next epoch" }],
      "retry-after-reset-nonce",
    );
    expect(testState.outboxEntries).toEqual([
      expect.objectContaining({
        tid: 904,
        nonce: "retry-after-reset-nonce",
        content: [{ type: "text", text: "retry in the next epoch" }],
      }),
    ]);

    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: activeSnapshot(904),
      } satisfies ControlMessage);
      render(h(ManagerProbe, {}), root);
      expect(manager!.getByTid(904)).toBeDefined();
      render(h(ManagerProbe, {}), root);
    });

    expect(testState.outbox.all).toHaveBeenCalledTimes(1);
    expect(connection.sendMessage).toHaveBeenCalledTimes(1);
    expect(connection.requestHistory).toHaveBeenCalledTimes(1);
    await act(() => {
      connection.onUnconfirmedUserMessage?.(
        904,
        {
          type: "item/started",
          item_id: "accepted-after-reconnect",
          item_type: "user_message",
          content: [{ type: "text", text: "retry in the next epoch" }],
        },
        "retry-after-reset-nonce",
        undefined,
        undefined,
        undefined,
        undefined,
        null,
      );
    });
    expect(testState.outboxEntries).toEqual([]);
  });

  it("publishes only progress and reuses the batch after the first recovered-editor replay row", async () => {
    const projection = await recoverEditableDraft();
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
              draftIndicatorPresent: false,
              suggestionSendAllowed: true,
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

  it("settles an accepted current-epoch send after revocation", async () => {
    const tid = 903;
    testState.route.tid = String(tid);
    const { connection } = await seedOrdinaryTask(tid, "");
    await act(() => {
      connection.onStatusChange?.("disconnected");
    });
    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(serverStatus());
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(tasksList([activeSnapshot(tid)]));
    });

    await renderManager();
    await act(() => {
      replyWithEmptyHistory(connection, tid);
    });
    const task = manager!.getByTid(tid)!;
    expect(task.capabilities?.send).toBe(true);
    const text = "accepted before revocation";
    const content = [{ type: "text", text }];
    testState.uuid = "accepted-before-revocation";
    await act(() => {
      manager!.send(task.uuid, text);
    });
    expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
      tid,
      content,
      testState.uuid,
    );

    // Revoke Send while this epoch's accepted send is still in flight.
    const snapshot = activeSnapshot(tid);
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: {
          ...snapshot,
          capabilities: { ...snapshot.capabilities, send: false, draft: false },
        },
      });
    });
    expect((await renderManager()).getByTid(tid)?.capabilities).toMatchObject({
      send: false,
      draft: false,
    });
    expect(testState.outboxEntries).toMatchObject([
      { nonce: testState.uuid, content },
    ]);

    await act(() => {
      connection.onUnconfirmedUserMessage?.(
        tid,
        {
          type: "item/started",
          item_id: "native-user",
          item_type: "user_message",
          content,
        },
        testState.uuid,
        undefined,
        false,
        0,
        undefined,
        null,
      );
    });
    expect(connection.sendMessage).toHaveBeenCalledTimes(1);
    expect(testState.outboxEntries).toEqual([]);
    expect(manager!.ordinaryDraftStore.read(task.uuid) ?? "").toBe("");
  });

  it("settles an accepted previous-epoch send after reconnect with Send revoked", async () => {
    const tid = 903;
    testState.route.tid = String(tid);
    const { connection, task } = await seedOrdinaryTask(tid, "");
    const text = "accepted before disconnect";
    const content = [{ type: "text", text }];
    const nonce = "accepted-before-disconnect";
    testState.uuid = nonce;
    await act(() => {
      manager!.send(task.uuid, text);
    });
    expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
      tid,
      content,
      nonce,
    );

    await act(() => {
      connection.onStatusChange?.("disconnected");
    });
    connection.requestHistory.mockClear();
    const snapshot = activeSnapshot(tid);
    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(serverStatus());
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(
        tasksList([
          {
            ...snapshot,
            alive: false,
            isProcessing: false,
            capabilities: {
              ...snapshot.capabilities,
              send: false,
              draft: false,
            },
          },
        ]),
      );
    });
    await renderManager();
    const reopened = manager!.getByTid(tid)!;
    expect(reopened.capabilities).toMatchObject({ send: false, draft: false });
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      500,
      0,
    );
    expect(connection.sendMessage.mock.calls).toEqual([
      [tid, content, nonce],
      [tid, content, nonce],
    ]);
    expect(testState.outboxEntries).toMatchObject([{ nonce, content }]);
    await act(() => {
      connection.onControlMessage?.({
        type: "task_history_start",
        epoch: "test-epoch",
        generation: 1,
        outline: [],
        tid,
        total: 1,
        window_start: 0,
        history_length: 1,
        user_before_window: false,
      });
      connection.onUnconfirmedUserMessage?.(
        tid,
        {
          type: "item/started",
          item_id: "accepted-native-user",
          item_type: "user_message",
          content,
        },
        nonce,
        undefined,
        false,
        0,
        undefined,
        null,
      );
      connection.onControlMessage?.({ type: "task_history_end", tid });
    });
    expect(testState.outboxEntries).toEqual([]);
    expect(manager!.ordinaryDraftStore.read(reopened.uuid) ?? "").toBe("");
  });

  describe("recovery of rejected queued sends", () => {
    const tid = 903;
    const text = "preserve this text";
    const nonce = "send-revoked";
    const content = [{ type: "text", text }];
    const snapshot = activeSnapshot(tid);

    async function replayRejectedSend(canSaveDraft: boolean) {
      testState.route.tid = String(tid);
      const { connection, task } = await seedOrdinaryTask(tid, "");
      testState.uuid = nonce;
      await act(() => {
        manager!.send(task.uuid, text);
        connection.onStatusChange?.("disconnected");
      });
      const revoked = {
        ...snapshot,
        capabilities: {
          ...snapshot.capabilities,
          send: false,
          draft: canSaveDraft,
        },
      };
      await act(() => {
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(serverStatus());
        connection.onControlMessage?.(workspaceCatalog());
        connection.onControlMessage?.(tasksList([revoked]));
      });
      expect(connection.sendMessage.mock.calls).toEqual([
        [tid, content, nonce],
        [tid, content, nonce],
      ]);
      expect(testState.outboxEntries).toMatchObject([{ tid, nonce, content }]);
      await act(() => {
        connection.onControlMessage?.({
          type: "cydo/submission_rejected",
          tid,
          correlation_id: nonce,
          kind: "delivery_failed",
          reason: "This task does not support message",
        });
      });
      return { connection, revoked };
    }

    it("recovers a queued send rejected by the server after reconnect", async () => {
      const { connection } = await replayRejectedSend(true);

      expect(manager!.serverError).toEqual({
        tid,
        message: "This task does not support message",
      });
      expect(
        manager!.ordinaryDraftStore.read(manager!.getByTid(tid)!.uuid),
      ).toBe(text);
      expect(testState.outboxEntries).toMatchObject([
        { tid, nonce, content: [], recoveredDraft: text },
      ]);
      expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
        tid,
        text,
        "recovery",
        expect.any(String),
      );
    });

    it("restores the rejected queued text after reload with Send and Draft revoked", async () => {
      const { connection, revoked } = await replayRejectedSend(false);
      const recovery = [{ tid, nonce, content: [], recoveredDraft: text }];
      expect(connection.saveDraft).not.toHaveBeenCalled();
      expect(testState.outboxEntries).toMatchObject(recovery);

      // Reload the manager while preserving the browser's durable outbox.
      await act(() => {
        render(null, root);
      });
      await renderManager();
      const reloadedConnection = testState.connection!;
      expect(reloadedConnection).not.toBe(connection);
      await act(() => {
        reloadedConnection.onControlMessage?.(serverStatus());
        reloadedConnection.onControlMessage?.(workspaceCatalog());
        reloadedConnection.onControlMessage?.(tasksList([revoked]));
      });

      expect(reloadedConnection.sendMessage).not.toHaveBeenCalled();
      expect(reloadedConnection.saveDraft).not.toHaveBeenCalled();
      expect(testState.outboxEntries).toMatchObject(recovery);
      expect(
        manager!.ordinaryDraftStore.read(manager!.getByTid(tid)!.uuid),
      ).toBe(text);
    });

    it("restores unsaved first-send text into a revoked pending editor after reload", async () => {
      const view = await prepareEditableDraft();
      const connection = testState.connection!;
      const pendingTid = 71;
      const revoked = {
        ...persistedSnapshot(pendingTid, view.text),
        capabilities: { ...testTaskCapabilities, send: false, draft: false },
      };
      connection.saveDraft.mockClear();
      testState.uuid = nonce;
      await act(() => {
        view.onTextChange(text);
      });
      const edited = manager!.draftView as DraftViewSnapshot;
      await act(() => {
        edited.onSubmit(text, []);
      });
      const refusedWrite = requireWriteId(
        connection.saveDraft.mock.lastCall![3],
      );
      await act(() => {
        connection.onControlMessage?.({ type: "task_updated", task: revoked });
        connection.onControlMessage?.({
          type: "task_write_result",
          tid: pendingTid,
          correlation_id: refusedWrite,
          error: "This task does not support set_draft",
        });
        connection.onControlMessage?.({
          type: "cydo/submission_rejected",
          tid: pendingTid,
          correlation_id: nonce,
          kind: "delivery_failed",
          reason: "This task does not support message",
        });
      });
      const recovery = [
        { tid: pendingTid, nonce, content: [], recoveredDraft: text },
      ];
      expect(testState.outboxEntries).toMatchObject(recovery);
      expect(connection.saveDraft).toHaveBeenCalledTimes(1);

      await act(() => {
        render(null, root);
      });
      await renderManager();
      const reloaded = testState.connection!;
      await act(() => {
        reloaded.onControlMessage?.(workspaceCatalog());
        reloaded.onControlMessage?.(tasksList([revoked]));
      });
      expect(manager!.draftView).toMatchObject({ text, remoteTid: pendingTid });
      expect(reloaded.saveDraft).not.toHaveBeenCalled();
      expect(testState.outboxEntries).toMatchObject(recovery);
    });

    it("keeps a rejected recovery draft durable until a correlated write succeeds", async () => {
      const { connection, revoked } = await replayRejectedSend(true);
      const recovery = [{ tid, nonce, content: [], recoveredDraft: text }];
      const firstWrite = requireWriteId(connection.saveDraft.mock.lastCall![3]);
      expect(testState.outboxEntries).toMatchObject(recovery);
      await act(() => {
        connection.onControlMessage?.({
          type: "task_write_result",
          tid,
          correlation_id: firstWrite,
          error: "This task does not support set_draft",
        });
      });
      expect(testState.outboxEntries).toMatchObject(recovery);

      connection.saveDraft.mockClear();
      connection.sendMessage.mockClear();
      await act(() => connection.onStatusChange?.("disconnected"));
      await act(() => {
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(serverStatus());
        connection.onControlMessage?.(workspaceCatalog());
        connection.onControlMessage?.(tasksList([revoked]));
      });
      const retryWrite = requireWriteId(connection.saveDraft.mock.lastCall![3]);
      expect(retryWrite).not.toBe(firstWrite);
      expect(connection.sendMessage).not.toHaveBeenCalled();
      expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
        tid,
        text,
        "recovery_replay",
        retryWrite,
      );
      expect(testState.outboxEntries).toMatchObject(recovery);
      await act(() => {
        connection.onControlMessage?.({
          type: "task_write_result",
          tid,
          correlation_id: retryWrite,
        });
      });
      expect(testState.outboxEntries).toEqual([]);
    });
  });

  describe("protocol mismatch and outbox replay", () => {
    const reloadKey = "cydo.protocolReload.v1";
    const localBuild = "page-build";
    const serverBuild = "disk-build";
    const pendingSend: OutboxEntry = {
      tid: 903,
      nonce: "survive-protocol-mismatch",
      content: [{ type: "text", text: "send after reconnect" }],
      createdAt: 0,
    };
    const snapshot = {
      type: "tasks_list",
      complete: true,
      tasks: [activeSnapshot(pendingSend.tid)],
    } satisfies ControlMessage;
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
      testState.outboxEntries = [{ ...pendingSend }];
    });

    afterEach(() => {
      reload.mockReset();
      script.remove();
      sessionStorage.removeItem(reloadKey);
    });

    it("records the stale page reload and preserves the queued send", async () => {
      await renderManager();
      const connection = testState.connection!;
      reload.mockImplementation(() => {
        expect(JSON.parse(sessionStorage.getItem(reloadKey)!)).toEqual({
          from: localBuild,
          to: serverBuild,
        });
      });

      await act(() => connection.onProtocolMismatch?.(serverBuild));

      expect(reload).toHaveBeenCalledOnce();
      expect(connection.sendMessage).not.toHaveBeenCalled();
      expect(testState.outboxEntries).toEqual([pendingSend]);
    });

    it("pauses replay until a matching connection clears the server mismatch notice", async () => {
      sessionStorage.setItem(
        reloadKey,
        JSON.stringify({ from: localBuild, to: serverBuild }),
      );
      await renderManager();
      const connection = testState.connection!;

      await act(() => connection.onProtocolMismatch?.(localBuild));

      expect(reload).not.toHaveBeenCalled();
      expect(manager!.localNotices.protocol_mismatch).toMatchObject({
        level: "alert",
      });
      expect(manager!.localNotices.protocol_mismatch?.impact).toMatch(
        /restart/i,
      );
      expect(
        manager!.localNotices.protocol_mismatch?.action_kind,
      ).toBeUndefined();
      expect(connection.sendMessage).not.toHaveBeenCalled();
      expect(testState.outboxEntries).toEqual([pendingSend]);

      await act(() => connection.onStatusChange?.("connected"));

      expect(manager!.localNotices.protocol_mismatch).toBeUndefined();
      expect(sessionStorage.getItem(reloadKey)).toBeNull();
      expect(connection.sendMessage).not.toHaveBeenCalled();

      await act(() => {
        connection.onControlMessage?.(workspaceCatalog());
        connection.onControlMessage?.(snapshot);
      });
      await renderManager();

      await act(() => {
        replyWithEmptyHistory(connection, pendingSend.tid);
      });
      expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
        pendingSend.tid,
        pendingSend.content,
        pendingSend.nonce,
      );
      expect(reload).not.toHaveBeenCalled();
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

  it.each(submissionIdentityCases("matrix-send"))(
    "settles the matching outbox entry only by browser nonce on $name",
    async ({ settles, frames }) => {
      const { connection, task } = await seedOrdinaryTask(42);
      const nonce = "matrix-send";
      testState.uuid = nonce;
      await act(() => {
        manager!.send(task.uuid, "local prompt");
      });
      const other = {
        tid: 42,
        nonce: "different-send",
        content: [],
        createdAt: 1,
      };
      testState.outboxEntries.push(other);
      const pending = (key: string) =>
        testState.outboxEntries.some(
          (entry) => entry.nonce === key && isPendingSend(entry),
        );
      expect(pending(nonce)).toBe(true);
      for (const frame of frames) {
        await act(() => {
          dispatchServerFrame(
            { tid: 42, ...frame },
            {
              onTaskMessage: connection.onTaskMessage,
              onUnconfirmedUserMessage: connection.onUnconfirmedUserMessage,
              onControlMessage: connection.onControlMessage,
              reportClientError: (message) => {
                throw new Error(message);
              },
            },
          );
        });
        await flushAnimationFrames();
      }
      expect(pending(nonce)).toBe(!settles);
      expect(pending(other.nonce)).toBe(true);
    },
  );

  describe("duplicate submission receipts", () => {
    const pendingSend: OutboxEntry = {
      tid: 903,
      nonce: "already-accepted",
      content: [{ type: "text", text: "persisted prompt" }],
      createdAt: 0,
    };
    const snapshot = {
      type: "tasks_list",
      complete: true,
      tasks: [activeSnapshot(pendingSend.tid)],
    } satisfies ControlMessage;
    const receipt = {
      type: "cydo/submission_duplicate",
      tid: pendingSend.tid,
      browser_nonce: pendingSend.nonce,
      correlation_id: pendingSend.nonce,
    } satisfies ControlMessage;

    beforeEach(async () => {
      await renderManager();
      await act(() => {
        testState.connection!.onControlMessage?.(workspaceCatalog());
        testState.connection!.onControlMessage?.(snapshot);
      });
      testState.outboxEntries = [pendingSend];
    });

    it("retires the pending send without adding a message or replaying it on reconnect", async () => {
      const connection = testState.connection!;
      expect(manager!.getByTid(pendingSend.tid)!.messages).toEqual([]);

      await act(() => connection.onControlMessage?.(receipt));

      expect(testState.outboxEntries).toEqual([]);
      expect(manager!.getByTid(pendingSend.tid)!.messages).toEqual([]);

      await act(() => connection.onStatusChange?.("disconnected"));
      await act(() => {
        connection.onStatusChange?.("connected");
        connection.onControlMessage?.(workspaceCatalog());
        connection.onControlMessage?.(snapshot);
      });
      await renderManager();

      expect(connection.sendMessage).not.toHaveBeenCalled();
    });

    it.each(["browser_nonce", "correlation_id"] as const)(
      "settles a duplicate control only when %s is the browser nonce",
      async (field) => {
        testState.outboxEntries = [];
        const task = manager!.getByTid(pendingSend.tid)!;
        await act(() => {
          manager!.send(task.uuid, "persisted prompt");
        });
        const [entry] = testState.outboxEntries;
        expect(entry).toBeDefined();
        expect(manager!.getByTid(task.tid!)!.messages).toMatchObject([
          { nonce: entry!.nonce, ackState: 4 },
        ]);

        await act(() =>
          testState.connection!.onControlMessage?.({
            ...receipt,
            browser_nonce: "other-browser-nonce",
            correlation_id: "other-correlation-id",
            [field]: entry!.nonce,
          }),
        );

        const settles = field === "browser_nonce";
        expect(testState.outboxEntries.some(isPendingSend)).toBe(!settles);
        expect(manager!.getByTid(task.tid!)!.messages).toMatchObject(
          settles ? [] : [{ nonce: entry!.nonce, ackState: 4 }],
        );
      },
    );

    it.each([
      { field: "tid", override: { tid: 904 } },
      {
        field: "identity",
        override: {
          browser_nonce: "different-browser-nonce",
          correlation_id: "different-correlation-id",
        },
      },
    ])(
      "preserves the pending send when the $field differs",
      async ({ override }) => {
        await act(() =>
          testState.connection!.onControlMessage?.({ ...receipt, ...override }),
        );

        expect(testState.outboxEntries).toEqual([pendingSend]);
      },
    );
  });

  it("replays an outbox entry only after a fresh epoch tasks list", async () => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
    });

    testState.outboxEntries = [
      {
        tid: 903,
        nonce: "survive-reconnect",
        content: [{ type: "text", text: "replay after reset" }],
        createdAt: 0,
      },
    ];
    await act(() => {
      connection.onControlMessage?.({
        type: "tasks_list",
        complete: true,
        tasks: [activeSnapshot(903)],
      } satisfies ControlMessage);
      render(h(ManagerProbe, {}), root);
      expect(manager!.getByTid(903)).toBeDefined();

      connection.onStatusChange?.("disconnected");
    });

    expect(testState.outbox.remove).not.toHaveBeenCalled();
    expect(testState.outboxEntries).toEqual([
      {
        tid: 903,
        nonce: "survive-reconnect",
        content: [{ type: "text", text: "replay after reset" }],
        createdAt: 0,
      },
    ]);
    expect(connection.sendMessage).not.toHaveBeenCalled();

    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(serverStatus());
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.({
        type: "tasks_list",
        complete: true,
        tasks: [activeSnapshot(903)],
      } satisfies ControlMessage);
    });
    await renderManager();

    await act(() => {
      replyWithEmptyHistory(connection, 903);
    });
    expect(connection.sendMessage).toHaveBeenCalledTimes(1);
    expect(connection.sendMessage).toHaveBeenCalledWith(
      903,
      [{ type: "text", text: "replay after reset" }],
      "survive-reconnect",
    );

    const beforeRejection = manager!.store.getByTid(903)!;
    const versionBeforeRejection = manager!.store.version;
    await act(() => {
      connection.onControlMessage?.({
        type: "cydo/submission_rejected",
        tid: 903,
        correlation_id: "survive-reconnect",
        kind: "delivery_failed",
        reason: "rejected on new connection",
      } satisfies ControlMessage);
    });
    expect(manager!.store.version).toBe(versionBeforeRejection + 1);
    expect(manager!.store.getByTid(903)).toEqual({
      ...beforeRejection,
      ordinaryDraftPresent: true,
    });
    expect(testState.outboxEntries).toMatchObject([
      { nonce: "survive-reconnect", recoveredDraft: "replay after reset" },
    ]);
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      903,
      "replay after reset",
      "recovery",
      expect.any(String),
    );
    const task = manager!.getByTid(903)!;
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe(
      "replay after reset",
    );
  });

  it("reconciles an orphaned outbox entry from an empty fresh snapshot once", async () => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
    });
    testState.outboxEntries = [
      {
        tid: 904,
        nonce: "empty-snapshot-orphan",
        content: [{ type: "text", text: "must be removed" }],
        createdAt: 0,
      },
    ];

    await act(() => {
      connection.onStatusChange?.("disconnected");
    });
    testState.outbox.all.mockClear();
    testState.outbox.remove.mockClear();

    await act(() => {
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
    });
    expect(testState.outbox.all).not.toHaveBeenCalled();

    await act(() => {
      connection.onControlMessage?.({
        type: "tasks_list",
        complete: true,
        tasks: [],
      } satisfies ControlMessage);
    });
    expect(testState.outbox.remove).toHaveBeenCalledTimes(1);
    expect(testState.outbox.remove).toHaveBeenCalledWith(
      "empty-snapshot-orphan",
    );
    expect(testState.outboxEntries).toEqual([]);
    expect(testState.outbox.all).toHaveBeenCalledTimes(1);

    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        task: activeSnapshot(905),
      } satisfies ControlMessage);
    });
    expect(testState.outbox.remove).toHaveBeenCalledTimes(1);
    expect(testState.outbox.all).toHaveBeenCalledTimes(1);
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
      undefined,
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
    connection.saveDraft.mockClear();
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
    expect(connection.saveDraft).toHaveBeenCalledTimes(1);
    expect(connection.saveDraft).toHaveBeenCalledWith(
      tid,
      "latest detached text",
      "controlled_task_created",
      fieldWriteId(),
    );
    const acknowledged = await renderManager();
    expect(acknowledged.getByTid(tid)).toMatchObject({
      tid,
      status: "pending",
      title: "latest detached text",
      entryPoint: "entry",
      agentName: "agent",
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
      connection.onControlMessage?.({
        type: "task_updated",
        task: activeSnapshot(tid),
      } satisfies ControlMessage);
    });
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
      connection.onControlMessage?.({
        type: "tasks_list",
        complete: true,
        tasks: [activeSnapshot(tid)],
      } satisfies ControlMessage);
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

  it("applies the first peer draft update after a timeline reload without a snapshot", async () => {
    const tid = 42;
    const { connection, task } = await seedOrdinaryTask(tid, "Before");
    const { ordinaryDraftStore } = manager!;
    ordinaryDraftStore.ensure(task.uuid, "Before");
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
    ordinaryDraftStore.ensure(task.uuid, "original");
    ordinaryDraftStore.write(task.uuid, "saved");
    ordinaryDraftStore.write(task.uuid, "original");

    await act(() => {
      connection.onControlMessage?.(
        draftUpdatedMessage(tid, 1, "saved", "own-save"),
        true,
      );
    });
    expect(manager!.getByTid(tid)).toMatchObject({
      serverDraft: "saved",
      draftRev: 1,
    });
    expect(ordinaryDraftStore.read(task.uuid)).toBe("original");

    ordinaryDraftStore.write(task.uuid, "saved");
    await act(() => {
      connection.onControlMessage?.(draftUpdatedMessage(tid, 2, "peer"));
    });
    expect(ordinaryDraftStore.read(task.uuid)).toBe("peer");
  });

  it("CAS-reduces same-rAF ordinary A to B to C updates", async () => {
    const { connection, task } = await seedOrdinaryTask(42, "A");
    manager!.ordinaryDraftStore.ensure(task.uuid, "A");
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
    manager!.ordinaryDraftStore.ensure(task.uuid, "A");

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

  it("keeps absent ordinary blank, equal, and divergent local scalars distinct", async () => {
    const { connection, task } = await seedOrdinaryTask();
    manager!.ordinaryDraftStore.ensure(task.uuid, "");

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

    manager!.ordinaryDraftStore.retire(task.uuid);
    manager!.ordinaryDraftStore.ensure(task.uuid, "B");
    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 42,
      rev: 1,
      op: "set",
      text: "C",
    } satisfies ControlMessage);
    await flushAnimationFrames();
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe("C");

    manager!.ordinaryDraftStore.retire(task.uuid);
    manager!.ordinaryDraftStore.ensure(task.uuid, "local");
    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 42,
      rev: 1,
      op: "set",
      text: "D",
    } satisfies ControlMessage);
    await flushAnimationFrames();
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe("local");
  });

  it("retires ordinary scalars on UUID replacement, definitive deletion, and disconnect", async () => {
    const { connection, task } = await seedOrdinaryTask();
    manager!.ordinaryDraftStore.ensure(task.uuid, "local A");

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
      manager!.ordinaryDraftStore.ensure(replaced.uuid, "local B");
      connection.onControlMessage?.({
        type: "task_deleted",
        tid: 42,
      } satisfies ControlMessage);
      expect(manager!.ordinaryDraftStore.read(replaced.uuid)).toBeUndefined();

      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...activeSnapshot(43), isProcessing: false },
      } satisfies ControlMessage);
      const fresh = manager!.getByTid(43);
      if (!fresh) throw new Error("Expected fresh ordinary task");
      manager!.ordinaryDraftStore.ensure(fresh.uuid, "local C");
      connection.onStatusChange?.("disconnected");
      expect(manager!.ordinaryDraftStore.read(fresh.uuid)).toBeUndefined();
    });
  });

  it("retires an ordinary scalar when controlled ownership takes its task", async () => {
    const { task } = await seedOrdinaryTask(71, "ordinary A");
    manager!.ordinaryDraftStore.ensure(task.uuid, "ordinary local");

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

  it("retires the ordinary draft override in a same-UUID controlled snapshot", async () => {
    await prepareEditableDraft();
    const { store, ordinaryDraftStore } = manager!;
    const task = store.getByTid(71)!;
    ordinaryDraftStore.ensure(task.uuid, "ordinary local");
    expect(store.getByTid(71)?.ordinaryDraftPresent).toBe(true);
    const versionBeforeSnapshot = store.version;

    await act(() => {
      testState.connection!.onControlMessage?.({
        type: "task_updated",
        task: persistedSnapshot(71, "draft to delete"),
      });
    });

    expect(ordinaryDraftStore.read(task.uuid)).toBeUndefined();
    expect(store.getByTid(71)).toMatchObject({
      uuid: task.uuid,
      ordinaryDraftPresent: undefined,
    });
    expect(store.version).toBe(versionBeforeSnapshot + 1);
  });

  it("does not resurrect an accepted controlled peer draft after submit and remount", async () => {
    await prepareEditableDraft();
    const connection = testState.connection!;

    testState.hidden = false;
    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 71,
      rev: 1,
      op: "set",
      text: "peer B",
    } satisfies ControlMessage);
    await flushAnimationFrames();

    const accepted = (await renderManager()).draftView;
    if (!accepted || accepted.kind !== "resolved")
      throw new Error("Expected controlled draft after accepted update");
    expect(accepted.text).toBe("peer B");

    await act(() => {
      testState.uuid = "peer-draft-send";
      accepted.onSubmit("peer B", []);
    });
    await act(() => {
      acceptSubmission(71, "peer-draft-send", "peer B");
      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...activeSnapshot(71), draft: "" },
      });
    });
    await flushAnimationFrames();
    expect(manager!.draftView).toBeNull();
    const released = (await renderManager()).getByTid(71);
    if (!released) throw new Error("Expected released ordinary task");
    expect(manager!.ordinaryDraftStore.read(released.uuid)).toBeUndefined();
    await act(() => {
      expect(
        manager!.ordinaryDraftStore.ensure(
          released.uuid,
          released.serverDraft ?? "",
        ),
      ).toBe("");
    });
    expect(manager!.ordinaryDraftStore.read(released.uuid)).toBe("");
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

    manager!.ordinaryDraftStore.ensure(task.uuid, "draft to delete");
    connection.onControlMessage?.(peerUpdate);
    await flushAnimationFrames();
    expect(manager!.ordinaryDraftStore.read(task.uuid)).toBe("draft to delete");
    expect(manager!.getByTid(71)).toBeUndefined();

    connection.onControlMessage?.({ type: "task_deleted", tid: 71 });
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
            attached.onSubmit(attached.text, []);
            acceptSubmission(71, "attachment-send", attached.text);
            break;
          case "external delete":
            connection.onControlMessage?.({ type: "task_deleted", tid: 71 });
            break;
          case "activity":
            connection.onControlMessage?.({
              type: "task_updated",
              task: activeSnapshot(71),
            });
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

  it("commits a controlled receipt without routing it to a released editor", async () => {
    const attached = await prepareEditableDraft();
    const connection = testState.connection!;

    await act(() => {
      testState.uuid = "receipt-send";
      attached.onSubmit("draft to delete", []);
    });
    testState.hidden = false;
    acceptSubmission(71, "receipt-send", "draft to delete");
    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 71,
      rev: 1,
      op: "set",
      text: "peer B",
    } satisfies ControlMessage);
    await flushAnimationFrames();

    const released = manager!.getByTid(71);
    if (!released) throw new Error("Expected submitted task");
    expect(manager!.draftView).toBeNull();
    expect(manager!.ordinaryDraftStore.read(released.uuid)).toBeUndefined();
    expect(released.serverDraft).toBe("peer B");
    expect(released.draftRev).toBe(1);
    await act(() => {
      expect(
        manager!.ordinaryDraftStore.ensure(
          released.uuid,
          released.serverDraft ?? "",
        ),
      ).toBe("peer B");
    });
  });

  it("routes an ordinary receipt to controlled ownership created earlier in the same rAF", async () => {
    await prepareCreatingDraft();
    const connection = testState.connection!;

    testState.uuid = "ordinary-71-uuid";
    connection.onControlMessage?.(
      tasksList([persistedSnapshot(71, "ordinary A")]),
    );
    testState.uuid = "submission-uuid";
    const ordinary = manager!.getByTid(71);
    if (!ordinary) throw new Error("Expected ordinary task");
    manager!.ordinaryDraftStore.ensure(ordinary.uuid, "ordinary A");
    const received: string[] = [];
    manager!.ordinaryDraftStore.register(ordinary.uuid, (text) => {
      received.push(text);
    });
    received.length = 0;

    testState.hidden = false;
    connection.onControlMessage?.(
      taskCreatedMessage({
        agent_name: "agent",
        tid: 71,
        workspace: "source",
        project_path: "/source-project",
        correlation_id: "submission-uuid",
      }) satisfies ControlMessage,
    );
    connection.onControlMessage?.({
      type: "draft_updated",
      tid: 71,
      rev: 1,
      op: "set",
      text: "controlled B",
    } satisfies ControlMessage);
    await flushAnimationFrames();

    testState.route.tid = "71";
    const controlled = (await renderManager()).draftView;
    if (!controlled || controlled.kind !== "resolved")
      throw new Error("Expected task_created to own the draft");
    expect(received).toEqual([]);
    expect(controlled.text).toBe("editing create before acknowledgement");
    expect(manager!.getByTid(71)?.serverDraft).toBe("controlled B");
  });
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
      connection.saveDraft.mockClear();
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      await act(() => {
        view.onTextChange("detached pagehide edit");
      });
      testState.route.tid = null;
      await renderManager();
      expect(connection.saveDraft).not.toHaveBeenCalled();
      await act(() => {
        pageEvents.dispatchEvent(new Event("pagehide"));
        pageEvents.dispatchEvent(new Event("pagehide"));
        vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
      });
      expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
        71,
        "detached pagehide edit",
        "controlled_pagehide",
        fieldWriteId(),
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
    connection.saveDraft.mockClear();
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("pending teardown edit");
    });
    expect(connection.saveDraft).not.toHaveBeenCalled();

    await act(() => {
      render(null, root);
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      71,
      "pending teardown edit",
      "controlled_teardown",
      fieldWriteId(),
    );
  });

  it.each([
    [false, false],
    [true, false],
    [false, true],
    [true, true],
  ])(
    "preserves editor observations for full replay with status=%s and working=%s",
    async (status, working) => {
      await prepareSubmittingDraft();
      const connection = testState.connection!;
      const reduceDraft = vi.spyOn(draftReconciler, "reduceDraft");
      const tid = 71;
      const event = {
        type: "item/started",
        item_type: "user_message",
        item_id: "history-user",
        content: [{ type: "text", text: "Stored user prompt" }],
      } satisfies AgnosticEvent;
      const activity = {
        type: "task-observed",
        observation: { tid, hasMessages: true },
      };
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
      try {
        await act(() => {
          connection.onControlMessage?.(
            taskCreatedMessage({
              agent_name: "agent",
              tid,
              workspace: "source",
              project_path: "/source-project",
              correlation_id: "submission-uuid",
            }),
          );
          connection.onControlMessage?.(historyStart);
        });
        reduceDraft.mockClear();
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
        expect(reduceDraft.mock.calls.map(([, event]) => event)).toMatchObject([
          activity,
        ]);

        reduceDraft.mockClear();
        await act(() => {
          connection.onControlMessage?.({
            type: "task_state",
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
            permission_mode: null,
            suggestion_trace_id: null,
          });
          connection.onControlMessage?.({ type: "task_history_end", tid });
        });
        expect(reduceDraft.mock.calls.map(([, event]) => event)).toMatchObject(
          Array.from(
            { length: Number(status) + Number(working) },
            () => activity,
          ),
        );

        const boundary = { kind: "user", anchor: "history-anchor" } as const;
        for (const target of [0, 1]) {
          reduceDraft.mockClear();
          await act(() => {
            deliverFixtureEvent(
              connection.onTaskMessage,
              tid,
              {
                type: "cydo/boundary_patch",
                boundary,
                native_uuid_ambiguous: false,
              },
              target + 2,
              undefined,
              { base: target },
            );
          });
          expect(reduceDraft).not.toHaveBeenCalled();
        }
        expect(
          getLiveTaskForTest!(tid)?.replacementEvents.get(1),
        ).toMatchObject({
          history_boundary: boundary,
        });

        await act(() => {
          connection.onUnconfirmedUserMessage?.(
            tid,
            { ...event, pending: true },
            undefined,
            "peer-native-id",
            false,
            4,
            undefined,
            null,
          );
        });
        expect(reduceDraft.mock.calls.map(([, event]) => event)).toMatchObject([
          activity,
        ]);
      } finally {
        reduceDraft.mockRestore();
      }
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
          tasksList([persistedSnapshot(tid, "Draft from the catalog")]),
        );
      });
      expect(connection.requestHistory).toHaveBeenLastCalledWith(
        tid,
        "",
        500,
        0,
        { epoch: "test-epoch", generation: 1, length: 0, window_start: 0 },
      );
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
            permission_mode: null,
            suggestion_trace_id: null,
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

  it("drops a detached pending save when the transport epoch closes", async () => {
    const view = await prepareEditableDraft();
    const connection = testState.connection!;
    connection.saveDraft.mockClear();
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("unsaved offline edit");
    });
    testState.route.tid = null;
    await renderManager();
    expect(connection.saveDraft).not.toHaveBeenCalled();
    await act(() => {
      connection.onStatusChange?.("disconnected");
      connection.onStatusChange?.("connected");
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(globalTaskTypes("entry", "blank"));
      connection.onControlMessage?.(agents("agent"));
      connection.onControlMessage?.(projectTaskTypes("entry", "blank"));
      connection.onControlMessage?.(
        tasksList([persistedSnapshot(71, "server text in new epoch")]),
      );
    });
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.saveDraft).not.toHaveBeenCalled();
    testState.route.tid = "71";
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:71",
      text: "server text in new epoch",
    });
  });

  it("typing before metadata still files the draft if the user navigates away first", async () => {
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(globalTaskTypes("entry", "global-type"));
      connection.onControlMessage?.(agents("agent"));
      connection.onControlMessage?.(tasksList([activeSnapshot(72)]));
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
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      95,
      "one local edit",
      "controlled_edit",
      fieldWriteId(),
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
    ).toBeUndefined();
  });

  it.each(["snapshot-first", "catalog-first"] as const)(
    "%s keeps an empty saved agent unresolved",
    async (order) => {
      testState.route.tid = "95";
      await renderManager();
      const connection = testState.connection!;
      const snapshot = tasksList([
        { ...persistedSnapshot(95, "start"), agent_name: "" },
      ]);
      await act(() => {
        connection.onControlMessage?.(workspaceCatalog());
        if (order === "snapshot-first") connection.onControlMessage?.(snapshot);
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
        if (order === "catalog-first") connection.onControlMessage?.(snapshot);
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
      connection.onControlMessage?.({
        type: "task_updated",
        task: activeSnapshot(72),
      }),
    );
    connection.saveDraft.mockClear();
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
    expect(connection.saveDraft).not.toHaveBeenCalled();
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      71,
      "two route changes",
      "controlled_edit",
      fieldWriteId(),
    );
  });

  it("immediate submit uses the still-debounced text and clear cancels its sibling write", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() =>
      connection.onControlMessage?.(
        tasksList([
          persistedSnapshot(95, "clear this"),
          persistedSnapshot(96, "submit this"),
        ]),
      ),
    );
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
      second.onSubmit("latest submitted text", []);
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    await act(() => {
      replyWithEmptyHistory(connection, 96);
    });
    expect(connection.deleteTask).toHaveBeenCalledExactlyOnceWith(95);
    expect(connection.sendMessage).toHaveBeenCalledExactlyOnceWith(
      96,
      [{ type: "text", text: "latest submitted text" }],
      expect.any(String),
    );
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      96,
      "latest submitted text",
      "submission_flush",
      fieldWriteId(),
    );
    expect(connection.saveDraft.mock.invocationCallOrder[0]).toBeLessThan(
      connection.sendMessage.mock.invocationCallOrder[0]!,
    );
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
    connection.onControlMessage?.({ type: "task_updated", task: snapshot });
    await flushAnimationFrames();
    expect((await renderManager()).draftView).toMatchObject({
      editorId: view.editorId,
      text: "latest local edit",
      submitReady: false,
    });
    expect(connection.saveDraft).not.toHaveBeenCalled();
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      95,
      "latest local edit",
      "controlled_edit",
      fieldWriteId(),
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
    connection.onControlMessage?.({ type: "task_updated", task: snapshot });
    await flushAnimationFrames();
    expect(connection.saveDraft).not.toHaveBeenCalled();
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
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      95,
      "settled local text",
      "controlled_edit",
      fieldWriteId(),
    );
  });

  it("never creates an ordinary scalar for a controlled pending task across catalog changes", async () => {
    const snapshot = persistedSnapshot(95, "old server text");
    testState.route.tid = "95";
    await renderManager();
    const connection = testState.connection!;
    await act(() => {
      connection.onControlMessage?.(workspaceCatalog());
      connection.onControlMessage?.(globalTaskTypes("entry", "blank"));
      connection.onControlMessage?.(agents("agent"));
      connection.onControlMessage?.({ type: "task_updated", task: snapshot });
    });
    const first = (await renderManager()).draftView as DraftViewSnapshot;
    const task = manager!.getByTid(95)!;
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    const frames = [
      catalogWithoutEntry,
      { type: "task_updated", task: snapshot },
      projectTaskTypes("entry", "blank"),
      tasksList([snapshot]),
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
      if (frame.type === "project_task_types_list")
        submitReady = frame.entry_points.some(({ name }) => name === "entry");
      const controlled = await renderManager();
      expect(controlled.draftView).toMatchObject({
        editorId: first.editorId,
        text,
        submitReady,
      });
      expect(controlled.ordinaryDraftStore.read(task.uuid)).toBeUndefined();
      expect(connection.saveDraft).not.toHaveBeenCalled();
    }
    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      95,
      "edit 4",
      "controlled_edit",
      fieldWriteId(),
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
          connection.onControlMessage?.({
            type: "task_updated",
            task: snapshot,
          });
        });
        if (batched) await flushAnimationFrames();
        expect((await renderManager()).draftView).toMatchObject({
          editorId: opened.editorId,
          text,
          submitReady: true,
        });
      }
      expect(connection.saveDraft.mock.calls).toEqual([
        [95, "first settled edit", "controlled_edit", fieldWriteId()],
        [95, "second settled edit", "controlled_edit", fieldWriteId()],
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
      connection.onControlMessage?.({
        type: "task_updated",
        task: persistedSnapshot(95, "server text"),
      });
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

  it("reopens from the last server observation when a same-epoch snapshot omits its draft", async () => {
    const view = await seedPreCatalogPersistedDraft(
      persistedSnapshot(95, "server baseline"),
    );
    const connection = testState.connection!;
    const { draft: _pendingDraft, ...pending } = persistedSnapshot(95);
    const { draft: _activeDraft, ...active } = activeSnapshot(95);
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await act(() => {
      view.onTextChange("unsaved sidebar projection");
    });
    expect(manager!.getByTid(95)?.title).toBe("unsaved sidebar projection");
    expect(manager!.getByTid(95)?.serverDraft).toBe("server baseline");
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        // Legacy snapshots can omit their draft.
        task: active satisfies Partial<TaskListEntry> as TaskListEntry,
      });
    });
    expect((await renderManager()).draftView).toBeNull();
    await act(() => {
      connection.onControlMessage?.({
        type: "task_updated",
        // Legacy snapshots can omit their draft.
        task: pending satisfies Partial<TaskListEntry> as TaskListEntry,
      });
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:95",
      text: "server baseline",
    });
    expect(connection.saveDraft).not.toHaveBeenCalled();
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
        emit({ type: "task_updated", task: snapshot });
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
        { type: "task_updated", task: snapshot } as const,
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
      expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
        95,
        "settled local text",
        "controlled_edit",
        fieldWriteId(),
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
      expect(controlled.ordinaryDraftStore.read(task.uuid)).toBeUndefined();
      if (rejecting) {
        emit(projectTaskTypes("entry", "blank"));
        await flushAnimationFrames();
        expect((await renderManager()).draftView).toMatchObject({
          editorId: "task:95",
          text: "settled local text",
          agent: "agent",
          submitReady: true,
        });
        expect(controlled.ordinaryDraftStore.read(task.uuid)).toBeUndefined();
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
      connection.onControlMessage?.({
        type: "task_updated",
        task: persistedSnapshot(71, "stale snapshot"),
      });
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
          type: "cydo/boundary_patch",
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
    "verification $retirement retires pending edits detached=$detached batched=$batched",
    async ({ retirement, detached, batched }) => {
      const tid = 95;
      testState.route.tid = String(tid);
      await renderManager();
      const conn = testState.connection!;
      const pending = persistedSnapshot(tid);
      const active = { ...activeSnapshot(tid), draft: "" };
      await act(() => {
        emitGlobalDefaultProjectBootstrap("entry", "blank", "agent");
        conn.onControlMessage?.({ type: "task_updated", task: pending });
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
      conn.onControlMessage?.({ type: "task_updated", task: pending });
      if (!batched) await flushAnimationFrames();
      switch (retirement) {
        case "task_updated":
          conn.onControlMessage?.({ type: retirement, task: active });
          break;
        case "tasks_list":
          conn.onControlMessage?.(tasksList([active]));
          break;
        case "task_deleted":
          conn.onControlMessage?.({ type: retirement, tid });
          break;
      }
      await flushAnimationFrames();
      await act(() => {
        vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
      });
      expect(conn.saveDraft).not.toHaveBeenCalled();
      expect(conn.deleteTask).not.toHaveBeenCalled();
      testState.route.tid = String(tid);
      const settled = await renderManager();
      expect(settled.draftView).toBeNull();
      if (retirement === "task_deleted") {
        expect(settled.getByTid(tid)).toBeUndefined();
      } else {
        expect(settled.getByTid(tid)?.serverDraft).toBeUndefined();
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

    connection.saveDraft.mockClear();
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
    expect(connection.saveDraft).not.toHaveBeenCalled();
    expect(testState.navigate).not.toHaveBeenCalled();
    expect(manager!.getByTid(71)).toBeUndefined();
    expect(manager!.draftView).toMatchObject({
      editorId: b.editorId,
      remoteTid: null,
      text: "B survives",
    });

    await act(() => {
      connection.onControlMessage?.({ type: "task_deleted", tid: 71 });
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
        connection.onControlMessage?.({ type: "task_updated", task });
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
      a.onTextChange(" \t");
      connection.onControlMessage?.({ type: "task_deleted", tid: 91 });
    });
    expect(connection.deleteTask.mock.calls).toEqual([[91]]);
    expect(connection.saveDraft).not.toHaveBeenCalled();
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
    await act(() =>
      connection.onControlMessage?.({ type: "task_updated", task }),
    );
    testState.route.tid = "91";
    const open = (await renderManager()).draftView;
    if (open?.kind !== "resolved") throw new Error("Draft did not open");
    expect(open.disabled).toBe(false);
    expect(open.metadataReady).toBe(true);
    expect(open.submitReady).toBe(true);

    await act(() =>
      connection.onControlMessage?.({
        type: "task_updated",
        task: {
          ...task,
          capabilities: {
            ...task.capabilities,
            draft: false,
            configure: false,
            send: false,
          },
        },
      }),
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
    await act(() =>
      connection.onControlMessage?.({ type: "task_updated", task }),
    );
    testState.route.tid = "91";
    const open = (await renderManager()).draftView;
    if (open?.kind !== "resolved") throw new Error("Draft did not open");
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });

    await act(() => {
      open.onTextChange("edit A");
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.saveDraft).toHaveBeenCalledExactlyOnceWith(
      task.tid,
      "edit A",
      "controlled_edit",
      fieldWriteId(),
    );
    const firstWrite = requireWriteId(connection.saveDraft.mock.lastCall![3]);

    const editing = (await renderManager()).draftView as DraftViewSnapshot;
    await act(() => {
      editing.onTextChange("edit B");
    });
    expect(connection.saveDraft).toHaveBeenCalledTimes(1);
    await act(() =>
      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...task, capabilities: { ...task.capabilities, draft: false } },
      }),
    );

    await act(() => {
      vi.advanceTimersByTime(DRAFT_SAVE_DELAY_MS);
    });
    expect(connection.saveDraft).toHaveBeenCalledTimes(2);
    expect(manager!.serverError).toBeNull();

    await act(() =>
      connection.onControlMessage?.({
        type: "task_write_result",
        tid: task.tid,
        correlation_id: firstWrite,
      }),
    );
    expect(connection.saveDraft).toHaveBeenCalledTimes(2);
    await act(() =>
      connection.onControlMessage?.({
        type: "task_write_result",
        tid: task.tid,
        correlation_id: requireWriteId(connection.saveDraft.mock.lastCall![3]),
        error: "This task does not support set_draft",
      }),
    );
    expect((await renderManager()).draftView).toMatchObject({
      editorId: open.editorId,
      remoteTid: task.tid,
      text: "edit B",
      textLocked: true,
    });
    expect(manager!.serverError).toEqual({
      tid: task.tid,
      message: "This task does not support set_draft",
    });
  });

  it("commits a queued peer update after editor release and adopts later peer updates", async () => {
    await bootstrapProject();
    const connection = testState.connection!;
    await act(() =>
      connection.onControlMessage?.({
        type: "task_updated",
        task: persistedSnapshot(91, "same"),
      }),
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
      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...activeSnapshot(91), draft: "same" },
      });
      connection.onControlMessage?.(receipt);
    });
    await flushAnimationFrames();
    expect(manager!.getByTid(91)).toMatchObject({
      serverDraft: "peer during release",
      draftRev: 1,
    });
    await act(() =>
      connection.onControlMessage?.({
        type: "task_updated",
        task: { ...persistedSnapshot(91, "peer during release"), draft_rev: 1 },
      }),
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
      await act(() =>
        connection.onControlMessage?.({ type: "task_updated", task }),
      );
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
    expect(connection.saveDraft).not.toHaveBeenCalled();

    testState.hidden = true;
    testState.route.tid = null;
    await act(() => connection.onStatusChange?.("connected"));
    await bootstrapProject();
    expect((await renderManager()).draftView).toMatchObject({
      text: "",
      remoteTid: null,
    });
    await act(() =>
      connection.onControlMessage?.({
        type: "task_updated",
        task: persistedSnapshot(91, "new epoch"),
      }),
    );
    testState.route.tid = "91";
    expect((await renderManager()).draftView).toMatchObject({
      editorId: "task:91",
      text: "new epoch",
    });
    expect(connection.deleteTask.mock.calls).toEqual([[91]]);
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
          connection.onControlMessage?.({ type: "task_updated", task });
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
      expect(connection.saveDraft).not.toHaveBeenCalled();
      await act(() => {
        window.dispatchEvent(new Event("pagehide"));
      });
      expect(connection.saveDraft.mock.calls).toEqual([
        [91, "edit 91", "controlled_pagehide", fieldWriteId()],
        [92, "edit 92", "controlled_pagehide", fieldWriteId()],
      ]);
      await act(() => {
        vi.runOnlyPendingTimers();
      });
      expect(connection.saveDraft).toHaveBeenCalledTimes(2);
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

  async function recoverEditableDraft() {
    const view = await prepareEditableDraft();
    const nonce = "recovered-nonce";
    testState.uuid = nonce;
    await act(() => {
      view.onSubmit(view.text, []);
    });
    await act(() => {
      rejectSubmission(nonce, 71);
    });
    expect(manager!.draftView).toMatchObject({
      editorId: view.editorId,
      text: view.text,
      disabled: false,
    });
    const projection = {
      title: view.text,
      entryPoint: "entry",
      agentName: "agent",
      taskType: "blank",
    };
    expect(manager!.getByTid(71)).toMatchObject(projection);
    return projection;
  }

  describe("recovered draft editor", () => {
    it("seals and publishes once per loaded-task flush", async () => {
      const projection = await recoverEditableDraft();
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
