import {
  discardCatalog,
  importCatalogKey,
  openCatalogDatabase,
  purgeCatalog,
  readCatalog,
  decodeCatalog,
  decodeRoots,
  setLogoutPurgeTarget,
  type CachedRoots,
  type CatalogRead,
} from "./catalogCache";
import type { LiveManifest } from "./catalogCacheRules";
import { CatalogSync, WarmLoad, type WarmResult } from "./catalogSync";
import { CatalogWriter } from "./catalogWriter";
import { DecodeGate } from "./decodeGate";
import { configureEntryPoint } from "./settingsTarget";
import {
  composerAcceptsPress,
  composerIsClean,
  pendingSeal,
  trimD,
  makeComposer,
  normalizeTextareaValue,
  reduceComposer,
  type ComposerEvent,
  type ComposerModel,
  type PendingSeal,
  type ServerComposer,
} from "./composerModel";
import type {
  AgentDialogResponseRequest,
  QuestionEventLocationMessage,
  QuestionEventRef,
} from "./generated/protocol";
import type { KillScope } from "./generated/protocol";
import { serverEndpoints } from "./serverEndpoints";
import {
  interruptPromptEdits,
  recoverPromptEdits,
  settlePromptDraft,
  promptFields,
  livePrompt,
  withPromptDraft,
  type InterruptedPromptEdits,
  type PromptDraftChange,
  type PromptDraftWrite,
} from "./promptControls";
import {
  admits,
  canCompose,
  canTaskActivateSuggestion,
  ordinaryDraftIndicatorPresent,
  sidebarRow,
  taskComposerSendBlock,
} from "./taskProjections";
import type { TaskTypeChangeChoice } from "./protocol";
import type { WorkspaceInfo } from "./generated/protocol";
import { useLayoutExternalStore } from "./useLayoutExternalStore";
import { Channel, TaskStore, type TaskReader } from "./taskStore";
import { workspaceAcceptsTasks } from "./browseOnly";
import type { DraftImageUploads } from "./draftImageUploads";
import type { HistoryReferences } from "./frameDispatch";
import { HistoryChannel } from "./historyChannel";
import { PaneRetention } from "./mountedPanes";
import { assertHistoryReplyPhase } from "./historyReplyPhase";
import type {
  TaskOverrides,
  TaskPromptsMessage,
  TaskSettingsDefaults,
} from "./protocol";
import {
  change,
  changeAgent,
  changeTaskType,
  existingTaskSettings,
  observe,
  observeAgent,
  observeTaskType,
  settle,
  settleAgent,
  settleTaskType,
  type ExistingTaskSettings,
} from "./existingTaskSettings";
// Custom hook: WebSocket connection, rAF message buffering, task state, and user actions.

// Stateful hook with one-time effects and closure-captured callbacks.
// HMR can't safely update a running instance — force full reload.
if (import.meta.hot) import.meta.hot.invalidate();

import {
  useState,
  useEffect,
  useLayoutEffect,
  useRef,
  useCallback,
  useMemo,
} from "preact/hooks";
import { useLocation } from "preact-iso";
import {
  Connection,
  type ConnectionStatus,
  type ConnectionWait,
  type DraftSaveTrigger,
} from "./connection";
import {
  classifyProtocolMismatch,
  clearReloadAttempt,
  readReloadAttempt,
  recordReloadAttempt,
} from "./protocolGate";
import type {
  AgentUsageMessage,
  AgnosticEvent,
  ControlMessage,
  AskUserQuestionDraft,
  DraftImage,
  DraftUpdatedMessage,
  PermissionPromptDraft,
  Notice,
  TaskCreatedMessage,
  TaskCatalogRow,
  TasksResumeMessage,
  TaskDetails,
  UiConfig,
  HistoryUiConfig,
  HeicConversionStatus,
} from "./protocol";
import {
  controlledIntakeCount,
  publishControlledImageEntry,
  resetControlledImageStore,
  retireControlledImage,
  type ControlledImageStore,
} from "./controlledImageStore";
import {
  createOrdinaryDraftStore,
  type OrdinaryDraftStore,
} from "./ordinaryDraftStore";
import type {
  AgentDialogDraft,
  ComposerSendBlock,
  HistoryRequestKind,
  TaskState,
  UndoPending,
} from "./types";
import { makeTaskState } from "./types";
import {
  applyAgentUsage,
  applyTaskControl,
  hasHistoryBoundary,
  assertHistorySync,
  frameOrigin,
  isFullHistoryReplay,
  historyBusy,
  stagesHistoryReplay,
  reduceTaskEventIn,
  reduceUnconfirmedUserMessageIn,
  acknowledgeRecoveredDrafts as acknowledgeTaskRecoveredDrafts,
  enqueueHistoryRequest,
  settleHistoryRequestError,
  taskStateFromCreated,
  taskStateFromCatalogRow,
  catalogOnlyState,
  applyTaskDetails,
  isHeldDuringWarmLoad,
  isHistoryReload,
  type HistoryBoundaryEvent,
} from "./taskFrames";
import {
  loadingView,
  seedRetainedTask,
  stashInvalidatedBy,
  stashOf,
  detachTaskHistory,
  type StashedHistory,
} from "./historyReplayReset";
import { deepFreeze } from "./testing/deepFreeze";
import { sharedEmptyArray, WriteBatch } from "./writeBatch";
import {
  canonicalUserTextFromDisplayMessage,
  submissionIdentities,
} from "./userText";
import {
  agentPickerReady,
  createDraftState,
  createProjectKey,
  editorMetadataReady,
  editorSubmittable,
  editorSettingsView,
  selectionView,
  usesDraftSelection,
  hasDraftTitle,
  type AgentInfoEntry,
  getEditor,
  isActiveObservation,
  reduceDraft,
  type DraftEffect,
  DRAFT_SAVE_DELAY_MS,
  type DraftEvent,
  type TaskSettingsError,
  type EditorState,
  type DraftState,
  type CompositionId,
  type EditorId,
  type EntryPointInfo,
  type ProjectedDraftForm,
  type TaskObservation,
  type PersistedSnapshot,
} from "./draftReconciler";
import {
  buildProjectHref,
  canonicalTaskRedirect,
  parseRoute,
  parseQuestionEventQuery,
  readBrowserRoute,
  parseTaskId,
  type TaskHref,
  type TaskRouteFields,
  routeHref,
  taskPath,
} from "./routing";

function assertNeverDraftEffect(effect: never): never {
  throw new Error(`Unexpected draft effect: ${JSON.stringify(effect)}`);
}

export type { ProjectInfo, WorkspaceInfo } from "./generated/protocol";

export type { AgentInfoEntry, EntryPointInfo } from "./draftReconciler";

export type TypeInfo = import("./generated/protocol").TypeInfoEntry;

export type DraftLifecycle = "idle" | "creating" | "present" | "deleting";

interface DraftViewBase {
  viewKey: string;
  workspace: string;
  projectName: string;
  projectPath: string;
  remoteTid: number | null;
  text: string;
  entryPoint: string;
  agent: string;
  agentResolving?: boolean;
  usesStoppedSelection?: boolean;
  lifecycle: DraftLifecycle;
  disabled: boolean;
  metadataReady: boolean;
  submitReady: boolean;
  composerResetToken: number;
  textLocked?: boolean;
}

export interface UnresolvedDraftView extends DraftViewBase {
  kind: "unresolved";
  remoteTid: null;
}

export interface DraftViewSnapshot extends DraftViewBase {
  kind: "resolved";
  imageInputUnavailable?: string;
  submitBlock?: ComposerSendBlock | null;
  title: string;
  overrides: TaskOverrides;
  settingsLocked: boolean;
  selectionLocked?: boolean;
  titleLocked?: boolean;
  errors: readonly TaskSettingsError[];
  notice?: string;
  settingsErrorVersion?: number;
  prompts?: TaskPromptsMessage;
  serverSettings: Pick<
    EditorState["observed"],
    "title" | "overrides" | "agent" | "entryPoint"
  >;
  onTitleChange: (title: string) => void;
  onOverridesChange: (
    overrides: TaskOverrides,
    field: keyof TaskOverrides,
  ) => void;
  requestPrompts: () => void;
  editorId: EditorId;
  onTextChange: (text: string) => void;
  onBlur?: () => void;
  onRemoveAttachment: (id: string) => void;
  onEntryPointChange: (entryPoint: string) => void;
  onAgentChange: (agent: string) => void;
  onSubmit: (images: readonly DraftImage[]) => void;
}

export type DraftView = UnresolvedDraftView | DraftViewSnapshot;

type DraftRouteBase = Pick<
  DraftViewBase,
  "viewKey" | "workspace" | "projectName" | "projectPath" | "remoteTid"
>;

export type DraftRoute =
  | (DraftRouteBase & { kind: "unresolved"; remoteTid: null })
  | (DraftRouteBase & { kind: "resolved"; editorId: EditorId });

export interface DraftComposer {
  subscribe: (listener: () => void) => () => void;
  getSnapshot: () => DraftView | null;
}

export function useDraftComposer(composer: DraftComposer | null) {
  return useLayoutExternalStore(
    composer?.subscribe ?? subscribeNothing,
    composer?.getSnapshot ?? noDraftView,
  );
}

const noDraftView = () => null;

function createDraftStore() {
  const channel = new Channel();
  return {
    state: createDraftState(),
    subscribe: channel.subscribe,
    publish() {
      for (const listener of channel.listeners) listener();
    },
  };
}

function draftRemoteTid(editor: EditorState) {
  return editor.remote.kind === "present" || editor.remote.kind === "deleting"
    ? editor.remote.tid
    : null;
}

export interface TaskPanelSettings {
  defaults?: {
    agentName: string;
    taskType: string;
    values: TaskSettingsDefaults;
  };
  typeChoice?: TaskTypeChangeChoice & { taskType: string };
  loadingIdentity?: "agent" | "taskType";
  catalogRevision?: number;
  edit: ExistingTaskSettings;
}

export interface TaskManager {
  dispatchDraftIntentForTest?: (event: DraftEvent) => void;
  isCatalogTaskConfirmed: (tid: number) => boolean;
  readComposerForTest?: (tid: number) => ComposerModel | undefined;
  taskSettings: ReadonlyMap<number, TaskPanelSettings>;
  taskPrompts: Readonly<Record<number, TaskPromptsMessage>>;
  requestTaskSettings: (tid: number) => void;
  requestDiskUsage: (tid: number) => void;
  requestDiskCleanup: (tid: number) => void;
  requestMcpStatus: (tid: number) => Promise<string | undefined>;
  mcpReconnect: (tid: number, server: string) => Promise<string | undefined>;
  mcpToggle: (
    tid: number,
    server: string,
    enabled: boolean,
  ) => Promise<string | undefined>;
  onExistingTaskTypeChange: (tid: number, taskType: string) => void;
  onExistingAgentChange: (tid: number, agentName: string) => void;
  onExistingOverridesChange: (tid: number, overrides: TaskOverrides) => void;
  store: TaskReader;
  ordinaryDraftStore: OrdinaryDraftStore;
  readInputDraft: (tid: number) => string;
  activeTaskId: string | null;
  /** True only for the render that applies a focus_hint selection. */
  automaticSelection: boolean;
  getActiveTaskId: () => string | null;
  setActiveTaskId: (id: string) => void;
  retainHistory: (tids: ReadonlySet<number>) => void;
  connected: boolean;
  connectionStatus: ConnectionStatus;
  connectionWait: ConnectionWait | null;
  signedOut: boolean;
  tasksLoaded: boolean;
  /** Only the first rows of a warm load are in the sidebar. */
  loadingOtherTasks: boolean;
  canActivateSuggestion: (uuid: string, fill: boolean) => boolean;
  send: (uuid: string, text: string, images?: readonly DraftImage[]) => boolean;
  recallOutboxItem: (tid: number, id: string) => void;
  interrupt: (uuid: string) => void;
  kill: (uuid: string, scope: KillScope) => void;
  checkConditionWait: (tid: number) => void;
  setPaused: (tid: number, paused: boolean) => void;
  closeStdin: (uuid: string) => void;
  resume: (uuid: string) => void;
  promote: (tid: number) => void;
  fork: (tid: number, anchor: string) => void;
  undo: (
    tid: number,
    anchor: string,
    dryRun: boolean,
    revertConversation: boolean,
    revertFiles: boolean,
  ) => void;
  undoPreview: (tid: number, anchor: string) => void;
  expandHistory: (tid: number, maxEvents: number, startBefore: number) => void;
  loadMoreHistory: (tid: number) => void;
  loadAllHistory: (tid: number) => void;
  unsendMessage: (tid: number, nonce: string) => void;
  sendNow: (tid: number, nonce: string) => void;
  pendingSendNow: ReadonlySet<string>;
  backgroundToolCall: (tid: number, toolUseId: string) => void;
  compactTask: (tid: number, instructions?: string) => void;
  /** Overrule the auto mode classifier's denial of a tool call and let the
   *  agent retry it. */
  approveRetry: (tid: number, toolName: string, input: unknown) => void;
  undoConfirm: (
    tid: number,
    revertConversation: boolean,
    revertFiles: boolean,
  ) => void;
  undoDismiss: (tid: number) => void;
  dismissAttention: (tid: number) => void;
  pendingTitleSaves: ReadonlySet<number>;
  setTaskTitle: (
    tid: number,
    title: string,
    onResult: (success: boolean) => void,
  ) => void;
  setArchived: (tid: number, archived: boolean) => void;
  saveDraft: (tid: number, trigger: DraftSaveTrigger) => boolean;
  editAskUserDraft: (
    tid: number,
    toolUseId: string,
    draft: AskUserQuestionDraft,
  ) => void;
  saveAskUserDraft: (
    tid: number,
    toolUseId: string,
    draft: AskUserQuestionDraft,
  ) => void;
  sendAgentDialogResponse: (response: AgentDialogResponseRequest) => void;
  sendAgentDialogCancelTimeout: (tid: number, dialogId: string) => void;
  sendAskUserResponse: (
    tid: number,
    toolUseId: string,
    content: string,
    onSettled: () => void,
  ) => void;
  editPermissionDraft: (
    tid: number,
    toolUseId: string,
    draft: PermissionPromptDraft,
  ) => void;
  savePermissionDraft: (
    tid: number,
    toolUseId: string,
    draft: PermissionPromptDraft,
  ) => void;
  editAgentDialogDraft: (
    tid: number,
    dialogId: string,
    draft: AgentDialogDraft,
  ) => void;
  saveAgentDialogDraft: (
    tid: number,
    dialogId: string,
    draft: AgentDialogDraft,
  ) => void;
  sendPermissionPromptCancelTimeout: (tid: number, toolUseId: string) => void;
  sendPermissionPromptResponse: (
    tid: number,
    toolUseId: string,
    content: string,
    onSettled: () => void,
  ) => void;
  editMessage: (tid: number, uuid: string, content: string) => void;
  editRawEvent: (tid: number, seq: number, content: string) => void;
  draftRoute: DraftRoute | null;
  draftComposer: DraftComposer | null;
  showNewTask: boolean;
  hasNewTaskRow: () => boolean;
  projectBrowseOnly: boolean;
  importWorkspaceLinks?: readonly { workspace: string; href: string }[];
  routeProjectNotFound: { workspace: string; projectName: string } | null;
  workspaces: WorkspaceInfo[];
  entryPoints: EntryPointInfo[];
  typeInfo: TypeInfo[];
  taskTypesFor: (project: {
    workspace?: string;
    projectPath?: string;
  }) => TypeInfo[];
  taskTypeInfo: (
    task: Pick<TaskState, "workspace" | "projectPath" | "taskType">,
  ) => TypeInfo | undefined;
  agents: readonly AgentInfoEntry[];
  defaultTaskType: string;
  activeWorkspace: string | null;
  activeProject: string | null;
  notices: Record<string, Notice>;
  localNotices: Record<string, Notice>;
  agentUsage: Record<string, AgentUsageMessage>;
  serverError: { message: string; tid?: number } | null;
  dismissServerError: () => void;
  devMode: boolean;
  authEnabled?: boolean;
  ui: UiConfig;
  customCss: string | undefined;
  heicConversion: HeicConversionStatus;
  getHeicConversion: () => HeicConversionStatus;
  exportLoadError?: string | null;
  navigateHome: () => void;
  navigateToProject: (workspace: string, projectName: string) => void;
  navigateToNewTask: () => void;
  getProjectHref: (workspace: string, projectName: string) => string;
  getTaskHref: TaskHref;
  getByTid: (tid: number) => TaskState | undefined;
  refreshWorkspaces: () => void;
  scanState: "idle" | "requested" | "scanning";
}

interface ControlledDraftOwner {
  readonly editorId: EditorId;
  readonly lifetime: number;
}

function mintCompositionId(): CompositionId {
  return `composition:${crypto.randomUUID()}`;
}

type DraftCatalogFields = Pick<TaskState, "title" | "entryPoint" | "agentName">;

type ComposerStoreEntry = { model: ComposerModel };

const noDraftEffects: readonly DraftEffect[] = [];
const noPendingSeals: readonly PendingSeal[] = sharedEmptyArray;
function pendingSeals(model: ComposerModel, previous: readonly PendingSeal[]) {
  const item = pendingSeal(model);
  if (!item) return noPendingSeals;
  return previous[0] === item ? previous : [item];
}

function serverComposer(task: TaskState): ServerComposer {
  return {
    rev: task.draftRev,
    text: normalizeTextareaValue(task.serverDraft ?? ""),
    outboxIds: task.outbox.map(({ id }) => id),
    imageIds: task.serverDraftImages.images.map(({ id }) => id),
  };
}

function composerMatchesTask(
  base: ServerComposer | undefined,
  task: TaskState | undefined,
): boolean {
  if (
    !base ||
    !task ||
    base.rev !== task.draftRev ||
    base.outboxIds.length !== task.outbox.length ||
    base.imageIds.length !== task.serverDraftImages.images.length
  )
    return false;

  const text = task.serverDraft ?? "";
  return (
    (base.text === text || base.text === normalizeTextareaValue(text)) &&
    (!base.outboxIds.length ||
      base.outboxIds.every((id, i) => id === task.outbox[i]!.id)) &&
    (!base.imageIds.length ||
      base.imageIds.every(
        (id, i) => id === task.serverDraftImages.images[i]!.id,
      ))
  );
}

function makeDraftViewSnapshot(
  state: DraftState,
  editor: EditorState,
  editorId: EditorId,
  projectName: string,
  composerDisabled: boolean,
  textAllowed: boolean,
  manageAllowed: boolean,
  metadataReady: boolean,
  submitReady: boolean,
  composer: ComposerModel | undefined,
  composerResetToken: number,
  editText: (editorId: EditorId, text: string) => void,
  flushText: (editorId: EditorId) => void,
  removeAttachment: (editorId: EditorId, id: string) => void,
  dispatch: (event: DraftEvent) => void,
  submit: (editorId: EditorId, images: readonly DraftImage[]) => void,
  preview: Pick<
    DraftViewSnapshot,
    "prompts" | "requestPrompts" | "imageInputUnavailable" | "submitBlock"
  >,
): DraftViewSnapshot {
  const form =
    editor.desired.kind === "none"
      ? { title: "", ...editor.defaults }
      : editor.desired;
  const lifecycle: DraftLifecycle =
    editor.remote.kind === "creating"
      ? "creating"
      : editor.remote.kind === "present"
        ? "present"
        : editor.remote.kind === "deleting"
          ? "deleting"
          : "idle";
  const disabled = composerDisabled || editor.desired.kind !== "editing";
  const { entryPoint, agent, agentResolving, overrides } = selectionView(
    state,
    editor,
  );
  return {
    ...preview,
    ...editorSettingsView(editor),
    kind: "resolved",
    title: form.title,
    titleLocked: !manageAllowed,
    overrides,
    serverSettings: editor.observed,
    onTitleChange: (title) => {
      if (disabled || !manageAllowed) return;
      dispatch({
        type: "change-title",
        editorId,
        title,
      });
    },
    onOverridesChange: (overrides, field) => {
      if (disabled || !metadataReady) return;
      dispatch({
        type: "change-overrides",
        editorId,
        changes: { [field]: overrides[field] },
      });
    },
    editorId,
    viewKey: editorId,
    workspace: editor.project.workspace,
    projectName,
    projectPath: editor.project.projectPath,
    remoteTid: draftRemoteTid(editor),
    text: composer?.local ?? "",
    entryPoint: entryPoint ?? "",
    agent: agent ?? "",
    agentResolving,
    usesStoppedSelection: !usesDraftSelection(editor.remote),
    lifecycle,
    disabled,
    textLocked: disabled || !textAllowed,
    metadataReady,
    submitReady,
    composerResetToken,
    onBlur: () => {
      flushText(editorId);
    },
    onTextChange: (text) => {
      if (!disabled && textAllowed) editText(editorId, text);
    },
    onRemoveAttachment: (id) => {
      if (!disabled) removeAttachment(editorId, id);
    },
    onEntryPointChange: (entryPoint) => {
      if (disabled || !metadataReady) return;
      dispatch({ type: "change-entry-point", editorId, entryPoint });
    },
    onAgentChange: (agent) => {
      if (disabled || !metadataReady) return;
      dispatch({ type: "change-agent", editorId, agent });
    },
    onSubmit: (images) => {
      if (disabled || !submitReady) return;
      submit(editorId, images);
    },
  };
}

/** Snapshot entry shape shared by tasks_list and task_updated messages. */
export function taskObservationFromEntry(
  tid: number,
  row: TaskCatalogRow | undefined,
  hasKnownMessages: boolean,
): TaskObservation {
  const observation: TaskObservation = { tid, hasMessages: hasKnownMessages };
  if (row) {
    observation.status = row.status;
    observation.alive = row.alive ?? false;
    observation.isProcessing = row.isProcessing ?? false;
    observation.entryPoint = row.entry_point ?? "";
    observation.agent = row.agent_name ?? "";
    observation.overrides = row.overrides ?? {};
    observation.agentBound = row.agent_bound ?? false;
  }
  return observation;
}

export function projectDraftTask(
  task: TaskState | undefined,
  tid: number,
  form: ProjectedDraftForm,
  composerText: string,
): TaskState {
  if (!task) throw new Error(`Draft projection requires task ${tid}`);
  const title = hasDraftTitle(form.title)
    ? form.title
    : projectedTitle(composerText);
  const agentName = form.agent ?? task.agentName;
  if (
    title === task.title &&
    form.entryPoint === task.entryPoint &&
    agentName === task.agentName
  )
    return task;
  return { ...task, title, entryPoint: form.entryPoint, agentName };
}

function projectedTitle(text: string): string | undefined {
  return trimD(text).split("\n")[0]?.slice(0, 100) || undefined;
}

const emptyAgents: readonly AgentInfoEntry[] = Object.freeze([]);

// Mutable mirror of task states, keyed by uuid. Updated synchronously outside
// Preact's render cycle so reducers and notification checks run immediately
// when WebSocket messages arrive, even when Preact defers state updates in
// background tabs.
const liveStates = new Map<string, TaskState>();

const taskBatches = new Map<string, WriteBatch>();

function batchFor(uuid: string): WriteBatch {
  let batch = taskBatches.get(uuid);
  if (!batch) {
    batch = new WriteBatch();
    taskBatches.set(uuid, batch);
  }
  return batch;
}

function sealTask(uuid: string): void {
  taskBatches.get(uuid)?.close();
  taskBatches.delete(uuid);
}

function markDirty(dirty: Set<string>, uuid: string, next: TaskState): void {
  assertHistorySync(next);
  liveStates.set(uuid, next);
  dirty.add(uuid);
}

// Index: backend tid → frontend uuid. Maintained in lockstep with liveStates.
const tidToUuid = new Map<number, string>();

function findByTid(tid: number): TaskState | undefined {
  const uuid = tidToUuid.get(tid);
  return uuid ? liveStates.get(uuid) : undefined;
}

export const getLiveTaskForTest =
  import.meta.env.MODE === "test" ? findByTid : undefined;

function historyRequestBudget(task: TaskState): number | undefined {
  const requested = task.historyWindowRequest;
  return requested === undefined || requested === 0
    ? requested
    : Math.max(requested, task.historyLength - task.historyWindowStart);
}

function replayComposerFields(live: TaskState) {
  return {
    ordinaryDraftPresent: live.ordinaryDraftPresent,
    serverDraft: live.serverDraft,
    serverDraftImages: live.serverDraftImages,
    imageInputUnavailable: live.imageInputUnavailable,
    composerSendBlock: live.composerSendBlock,
    ending: live.ending,
    actionRefusals: live.actionRefusals,
    inputState: live.inputState,
    draftRev: live.draftRev,
    draftReturn: live.draftReturn,
    outbox: live.outbox,
    pendingSeals: live.pendingSeals,
    publishedReplay: {
      canCompose: canCompose(live),
      composerSendBlock: taskComposerSendBlock(live),
      draftIndicatorPresent: ordinaryDraftIndicatorPresent(live),
      suggestionSendAllowed: canTaskActivateSuggestion(live),
    },
  };
}

const emptyDraftOverrides: PersistedSnapshot["overrides"] = {};

function persistedDraft(task: TaskState):
  | (Omit<PersistedSnapshot, "attachmentCount"> & {
      workspace: string;
      projectPath: string;
      serverDraftImages: TaskState["serverDraftImages"];
    })
  | null {
  if (
    task.tid === null ||
    task.workspace === undefined ||
    task.browseOnly ||
    !task.projectPath ||
    task.status !== "pending" ||
    task.firstSubmissionAccepted ||
    task.outbox.length !== 0 ||
    task.pendingSeals.length !== 0 ||
    task.messages.some(({ type }) => type === "user" || type === "assistant") ||
    task.isProcessing ||
    task.alive ||
    !task.entryPoint
  )
    return null;
  return {
    workspace: task.workspace,
    projectPath: task.projectPath,
    tid: task.tid,
    serverDraftImages: task.serverDraftImages,
    title: task.title ?? "",
    overrides: task.overrides ?? emptyDraftOverrides,
    entryPoint: task.entryPoint,
    agent: task.agentName ?? null,
    active: task.alive,
    processing: task.isProcessing,
    hasMessages: false,
  };
}

const subscribeNothing = () => () => {};

function liveCatalogTid(message: ControlMessage): number | undefined {
  switch (message.type) {
    case "task_updated":
    case "task_catalog_updated":
      return message.task.tid;
    case "task_created":
    case "task_deleted":
    case "title_update":
    case "draft_updated":
    case "draft_images_updated":
      return message.tid;
    case "task_reload":
      return isHistoryReload(message) ? undefined : message.tid;
    default:
      return undefined;
  }
}

function useTaskPublication() {
  const [store] = useState(() => new TaskStore());
  const operations = useMemo(() => {
    const publishState = (state: TaskState) =>
      import.meta.env.DEV || import.meta.env.MODE === "test"
        ? deepFreeze(state)
        : state;

    const stageReplay = (uuid: string, next: TaskState) => {
      if (!isFullHistoryReplay(next) || !store.getTask(uuid))
        throw new Error(`Cannot stage replay for task ${uuid}`);
      assertHistorySync(next);
      liveStates.set(uuid, next);
      sealTask(uuid);
    };

    const commitTask = (
      uuid: string,
      next: TaskState,
      publication: "always" | "if-present" = "always",
    ) => {
      if (next === liveStates.get(uuid))
        throw new Error(`Commit of unchanged task ${uuid}`);
      // Control frames such as history_operations can arrive in a
      // separate flush before task_history_end closes an expansion.
      if (stagesHistoryReplay(next)) {
        stageReplay(uuid, next);
        const published = store.getTask(uuid)!;
        const draft = replayComposerFields(next);
        if (
          published.ordinaryDraftPresent !== draft.ordinaryDraftPresent ||
          published.serverDraft !== draft.serverDraft ||
          published.serverDraftImages !== draft.serverDraftImages ||
          published.imageInputUnavailable !== draft.imageInputUnavailable ||
          published.composerSendBlock !== draft.composerSendBlock ||
          published.ending !== draft.ending ||
          published.actionRefusals !== draft.actionRefusals ||
          published.inputState !== draft.inputState ||
          published.draftRev !== draft.draftRev ||
          published.draftReturn !== draft.draftReturn ||
          published.outbox !== draft.outbox ||
          published.pendingSeals !== draft.pendingSeals ||
          (published.publishedReplay?.canCompose ?? canCompose(published)) !==
            draft.publishedReplay.canCompose ||
          (published.publishedReplay
            ? published.publishedReplay.composerSendBlock
            : taskComposerSendBlock(published)) !==
            draft.publishedReplay.composerSendBlock ||
          (published.publishedReplay
            ? published.publishedReplay.draftIndicatorPresent
            : ordinaryDraftIndicatorPresent(published)) !==
            draft.publishedReplay.draftIndicatorPresent ||
          (published.publishedReplay?.suggestionSendAllowed ??
            canTaskActivateSuggestion(published)) !==
            draft.publishedReplay.suggestionSendAllowed
        ) {
          store.publish(
            [[uuid, publishState({ ...published, ...draft })]],
            "if-present",
          );
        }
        return;
      }
      assertHistorySync(next);
      liveStates.set(uuid, next);
      sealTask(uuid);
      if (publication === "if-present" && !store.getTask(uuid)) return;
      store.publish([[uuid, publishState(next)]], publication);
    };

    const commitTasks = (
      entries: Map<string, TaskState>,
      firstInsert: boolean,
      holdIndexes: boolean,
      publication: "always" | "if-present" = "always",
    ) => {
      for (const [uuid, state] of entries) {
        assertHistorySync(state);
        liveStates.set(uuid, state);
        sealTask(uuid);
      }
      const published = Array.from(
        entries,
        ([uuid, state]): [string, TaskState] => [uuid, publishState(state)],
      );
      if (firstInsert) store.insertCatalog(published, holdIndexes);
      else store.publish(published, publication, holdIndexes);
    };

    const publishDirtyTasks = (dirty: Set<string>) => {
      if (dirty.size === 0) return;
      const entries: [string, TaskState][] = [];
      for (const uuid of dirty) {
        const live = liveStates.get(uuid);
        if (!live || (!taskBatches.has(uuid) && !stagesHistoryReplay(live)))
          continue;

        let state: TaskState;
        if (isFullHistoryReplay(live)) {
          const published = store.getTask(uuid);
          if (!published)
            throw new Error(`Missing published replay task ${uuid}`);
          if (
            stagesHistoryReplay(live) ||
            JSON.stringify(loadingView(live)) ===
              JSON.stringify(loadingView(published))
          ) {
            state = {
              ...published,
              ...replayComposerFields(live),
              historyTotal: live.historyTotal,
              historyReceived: live.historyReceived,
            };
          } else {
            sealTask(uuid);
            state = live;
          }
        } else {
          sealTask(uuid);
          state = live;
        }
        entries.push([uuid, publishState(state)]);
      }
      store.publish(entries, "always");
    };

    const getPublishedTask = (tid: number) => store.getByTid(tid);

    /** Hide a task pending deletion while retaining its live state. */
    const unpublishTask = (uuid: string) => {
      sealTask(uuid);
      store.unpublish(uuid);
    };

    const removeTask = (uuid: string) => {
      liveStates.delete(uuid);
      unpublishTask(uuid);
    };

    const removeTasks = (uuids: string[]) => {
      for (const uuid of uuids) {
        liveStates.delete(uuid);
        sealTask(uuid);
      }
      store.unpublishAll(uuids);
    };

    const clearTasks = () => {
      for (const uuid of taskBatches.keys()) sealTask(uuid);
      liveStates.clear();
      store.clear();
    };

    return {
      commitTask,
      commitTasks,
      unpublishTask,
      removeTask,
      removeTasks,
      clearTasks,
      publishDirtyTasks,
      getPublishedTask,
    };
  }, [store]);
  return { store, ...operations };
}

function historyRequestWorkspace(
  task: TaskState | undefined,
  workspace: string | null,
): string {
  return task?.status === "importable" ? (workspace ?? "") : "";
}
function getActiveTaskId(): string | null {
  return readBrowserRoute().tid;
}

function readLocalBuildId(): string {
  const script = document.querySelector<HTMLScriptElement>(
    `script[type="module"][src*="${serverEndpoints.assets}/index-"]`,
  );
  const match = script?.src.match(/\/index-([^.]+)\.js/);
  return match?.[1] ?? "";
}

export interface LiveTaskManager extends TaskManager {
  settingsEntryPoint?: import("./generated/protocol").EntryPointEntry | null;
  createSettingsDraft: (agent: string) => void;
  settingsCreatePending: boolean;
  settingsCreateError: { agent: string; message: string } | null;
  onExistingAgentChange: (tid: number, agentName: string) => string | undefined;
  clearSettingsCreateError: () => void;
}

export function useTaskManager(
  addToast: (
    level: "info" | "warning" | "error" | "alert",
    message: string,
  ) => void,
  controlledImageStore?: ControlledImageStore,
  draftImageUploads?: DraftImageUploads,
  settingsOpen = false,
): LiveTaskManager & {
  paneRetention: PaneRetention;
  locateQuestionEvent: (
    tid: number,
    ref: QuestionEventRef,
    correlationId: string,
  ) => boolean;
  questionEventLocation: QuestionEventLocationMessage | null;
  questionEventSearch: string;
  consumeQuestionEvent: (tid: number, ref: QuestionEventRef) => void;
} {
  const [paneRetention] = useState(() => new PaneRetention());
  const [workspacesReceived, setWorkspacesReceived] = useState(false);
  const [connectionStatus, setConnectionStatus] =
    useState<ConnectionStatus>("connecting");
  const connected = connectionStatus === "connected" && workspacesReceived;
  const {
    store,
    commitTask,
    commitTasks,
    unpublishTask,
    removeTask,
    removeTasks,
    clearTasks,
    publishDirtyTasks,
    getPublishedTask,
  } = useTaskPublication();
  const composers = useRef(new Map<EditorId | number, ComposerStoreEntry>());
  const disconnectedWelcome = useRef(new Map<string, ComposerStoreEntry>());
  const composerListeners = useRef(
    new Map<EditorId | number, Set<() => void>>(),
  );
  const ordinaryEdit = useRef<(uuid: string, text: string) => void>(() => {});
  const [ordinaryDraftStore] = useState(() =>
    createOrdinaryDraftStore(
      (uuid) => {
        const tid = liveStates.get(uuid)?.tid;
        return typeof tid === "number"
          ? composers.current.get(tid)?.model.local
          : undefined;
      },
      (uuid, text) => {
        ordinaryEdit.current(uuid, text);
      },
    ),
  );
  const readInputDraft = useCallback(
    (tid: number) => {
      const task = getPublishedTask(tid);
      return task
        ? (ordinaryDraftStore.read(task.uuid) ?? task.serverDraft ?? "")
        : "";
    },
    [getPublishedTask, ordinaryDraftStore],
  );
  const [workspaces, setWorkspaces] = useState<WorkspaceInfo[]>([]);
  const [scanState, setScanState] = useState<"idle" | "requested" | "scanning">(
    "idle",
  );
  const [projectTypeInfo, setProjectTypeInfo] = useState<
    Map<string, TypeInfo[]>
  >(new Map());
  const [tasksListEpoch, setTasksListEpoch] = useState<number | null>(null);
  const [notices, setNotices] = useState<Record<string, Notice>>({});
  const [connectionWait, setConnectionWait] = useState<ConnectionWait | null>(
    null,
  );
  const [signedOut, setSignedOut] = useState(false);
  const [localNotices, setLocalNotices] = useState<Record<string, Notice>>({});
  const [agentUsage, setAgentUsage] = useState<
    Record<string, AgentUsageMessage>
  >({});
  const [serverError, setServerError] = useState<{
    message: string;
    tid?: number;
  } | null>(null);
  const [authEnabled, setAuthEnabled] = useState(false);
  const [devMode, setDevMode] = useState(false);
  const [ui, setUi] = useState<UiConfig>({});
  const settingsCreateRef = useRef<{
    correlation: string;
    agent: string;
  } | null>(null);
  const [settingsCreatePending, setSettingsCreatePending] = useState(false);
  const [settingsCreateError, setSettingsCreateError] =
    useState<LiveTaskManager["settingsCreateError"]>(null);
  const clearSettingsCreateError = useCallback(() => {
    setSettingsCreateError(null);
  }, []);
  const [customCss, setCustomCss] = useState<string>();
  const historyConfigRef = useRef<HistoryUiConfig>();
  const [heicConversion, setHeicConversion] = useState<HeicConversionStatus>({
    available: false,
    reason: "waiting for server status",
  });
  const heicConversionRef = useRef(heicConversion);
  const getHeicConversion = useCallback(() => heicConversionRef.current, []);
  const addToastRef = useRef(addToast);
  addToastRef.current = addToast;
  const prevNoticeIdsRef = useRef<Set<string>>(new Set());
  const initialNoticeLoadRef = useRef(true);
  const { route, path } = useLocation();
  const [questionEventLocation, setQuestionEventLocation] =
    useState<QuestionEventLocationMessage | null>(null);
  const locateQuestionEvent = useCallback(
    (tid: number, ref: QuestionEventRef, correlationId: string) =>
      connRef.current?.locateQuestionEvent(tid, ref, correlationId) ?? false,
    [],
  );
  const consumeQuestionEvent = useCallback(
    (tid: number, ref: QuestionEventRef) => {
      const visit = parseQuestionEventQuery(location.search);
      if (
        parseTaskId(readBrowserRoute().tid) !== tid ||
        visit?.qid !== ref.qid ||
        visit.event !== ref.event
      )
        throw new Error("Cannot consume a question event from another visit");
      const current = new URL(location.href);
      current.searchParams.delete("qid");
      current.searchParams.delete("event");
      routerNavigateRef.current(
        current.pathname + current.search + current.hash,
        true,
      );
    },
    [],
  );
  const routerNavigateRef = useRef(route);
  useLayoutEffect(() => {
    routerNavigateRef.current = route;
  }, [route]);
  const workspacesRef = useRef(workspaces);

  const parsed = useMemo(() => parseRoute(path), [path]);
  const {
    tid: activeTaskId,
    workspace: activeWorkspace,
    project: activeProject,
  } = parsed;
  const activeTaskIdRef = useRef(activeTaskId);
  activeTaskIdRef.current = activeTaskId;
  // Read the latest focus hint target during render, then clear it on commit.
  // The router can coalesce a round trip without rendering. The pending target
  // then only matches an unchanged selection, for which Sidebar ignores it.
  // Undefined cannot match the no-task route.
  const focusHintTargetRef = useRef<string>();
  const automaticSelection = focusHintTargetRef.current === activeTaskId;
  useLayoutEffect(() => {
    focusHintTargetRef.current = undefined;
  });
  const connectionEpochRef = useRef(0);
  const openConnectionEpochRef = useRef<number | null>(0);

  const isCurrentOpenEpoch = useCallback(
    (epoch: number | null): epoch is number => {
      return (
        epoch !== null &&
        connectionEpochRef.current === epoch &&
        openConnectionEpochRef.current === epoch
      );
    },
    [],
  );
  const renderedConnectionEpoch = openConnectionEpochRef.current;

  const routeProjectCacheRef = useRef<{
    epoch: number;
    workspace: string;
    projectName: string;
    projectPath: string;
  } | null>(null);

  const resolveRouteProject = useCallback(
    ({ workspace, project }: ReturnType<typeof parseRoute>) => {
      if (workspace === null || !project) return null;
      const listed = workspacesRef.current
        .find((candidate) => candidate.name === workspace)
        ?.projects.find((candidate) => candidate.name === project);
      const cached = routeProjectCacheRef.current;
      const epoch = openConnectionEpochRef.current;
      const cachedPath =
        cached &&
        cached.epoch === epoch &&
        cached.workspace === workspace &&
        cached.projectName === project
          ? cached.projectPath
          : "";
      return {
        workspace,
        projectName: project,
        projectPath: listed?.path ?? cachedPath,
        browseOnly: !workspaceAcceptsTasks(workspace) && listed !== undefined,
      };
    },
    [],
  );

  const hasNewTaskRow = useCallback(
    ({ workspace } = readBrowserRoute()) =>
      workspace === null || workspaceAcceptsTasks(workspace),
    [],
  );

  const rememberRouteProject = useCallback(() => {
    const epoch = openConnectionEpochRef.current;
    const project = resolveRouteProject(readBrowserRoute());
    routeProjectCacheRef.current =
      epoch !== null && project?.projectPath
        ? {
            epoch,
            workspace: project.workspace,
            projectName: project.projectName,
            projectPath: project.projectPath,
          }
        : null;
  }, [resolveRouteProject]);

  useLayoutEffect(() => {
    rememberRouteProject();
  }, [path, rememberRouteProject]);

  const taskContext = useCallback(
    (t: TaskRouteFields | undefined): [string | null, string | null] => {
      if (!t?.projectPath) return [null, null];
      if (t.status === "importable") {
        const project = resolveRouteProject(readBrowserRoute());
        if (project?.projectPath === t.projectPath)
          return [project.workspace, project.projectName];
      }
      if (t.workspace === undefined) return [null, null];
      const projName = findProjectName(
        workspacesRef.current,
        t.workspace,
        t.projectPath,
      );
      return projName ? [t.workspace, projName] : [null, null];
    },
    [resolveRouteProject],
  );

  const getProjectHref = useCallback(
    (workspace: string, projectName: string) =>
      buildProjectHref(workspace, projectName),
    [],
  );

  const currentDraftRouteProjectName = useCallback(
    (
      project: { workspace: string; projectPath: string },
      tid: number | null,
    ): string | null => {
      const current = readBrowserRoute();
      if (current.tid !== (tid === null ? null : String(tid))) return null;
      const resolved = resolveRouteProject(current);
      return resolved?.workspace === project.workspace &&
        resolved.projectPath === project.projectPath
        ? resolved.projectName
        : null;
    },
    [resolveRouteProject],
  );

  const taskRoute = useCallback(
    (
      id: string,
      lookupTask: (tid: number) => TaskRouteFields | undefined,
    ): ReturnType<typeof parseRoute> => {
      if (id === "archive" || id === "import") {
        return { ...readBrowserRoute(), tid: id };
      }
      const archiveMatch = id.match(/^archive:(\d+)$/);
      const tid = parseInt(archiveMatch?.[1] ?? id, 10);
      if (isNaN(tid)) return { workspace: null, project: null, tid: null };
      const [workspace, project] = taskContext(lookupTask(tid));
      return { workspace, project, tid: id };
    },
    [taskContext],
  );

  // Importable tasks can inherit the browser's project scope. The resolved
  // path also tracks changes to the route cache and its connection epoch.
  const activeRouteProjectPath = resolveRouteProject(parsed)?.projectPath;
  const getTaskHref = useCallback<TaskHref>(
    (id, task) => routeHref(taskRoute(id, () => task)),
    [
      taskRoute,
      workspaces,
      activeWorkspace,
      activeProject,
      activeRouteProjectPath,
    ],
  );

  const navigate = useCallback(
    (
      destination: ReturnType<typeof parseRoute>,
      replace?: boolean,
      search = "",
    ) => {
      const href = routeHref(destination) + search;
      if (replace) routerNavigateRef.current(href, true);
      else routerNavigateRef.current(href);
      rememberRouteProject();
    },
    [rememberRouteProject],
  );

  const returnFromDeletedDraft = useCallback(
    (project: { workspace: string; projectPath: string }, tid: number) => {
      if (readBrowserRoute().tid !== String(tid)) return;
      const { workspace, projectPath } = project;
      const listed = findProjectName(
        workspacesRef.current,
        workspace,
        projectPath,
      );
      const cached = routeProjectCacheRef.current;
      const projectName =
        listed ??
        (cached &&
        cached.epoch === openConnectionEpochRef.current &&
        cached.workspace === workspace &&
        cached.projectPath === projectPath
          ? cached.projectName
          : null);
      if (projectName)
        navigate({ workspace, project: projectName, tid: null }, true);
    },
    [navigate],
  );

  const setActiveTaskId = useCallback(
    (id: string) => {
      navigate(taskRoute(id, getPublishedTask));
    },
    [getPublishedTask, navigate, taskRoute],
  );

  const navigateHome = useCallback(() => {
    navigate({ workspace: null, project: null, tid: null });
  }, [navigate]);

  const navigateToProject = useCallback(
    (workspace: string, project: string) => {
      navigate({ workspace, project, tid: null });
    },
    [navigate],
  );

  const navigateToNewTask = useCallback(() => {
    const { workspace, project } = readBrowserRoute();
    if (workspace !== null && project && workspaceAcceptsTasks(workspace)) {
      navigateToProject(workspace, project);
    } else {
      navigateHome();
    }
  }, [navigateHome, navigateToProject]);

  const connRef = useRef<Connection | null>(null);
  // Texts of the messages this client asked to un-send, by nonce: restored
  // to the composer once the agent confirms the withdrawal.
  const unsendRequestsRef = useRef(
    new Map<number, Map<string, { text: string; pending: boolean }>>(),
  );
  const settleUnsend = useCallback((tid: number, nonce: string) => {
    const requests = unsendRequestsRef.current.get(tid);
    const text = requests?.get(nonce)?.text;
    requests?.delete(nonce);
    if (requests?.size === 0) unsendRequestsRef.current.delete(tid);
    return text;
  }, []);
  const endUnsendDelivery = useCallback((tid: number) => {
    // A replacement replay can still contain the recorded cancellation.
    for (const request of unsendRequestsRef.current.get(tid)?.values() ?? [])
      request.pending = false;
  }, []);
  const historyChannelRef = useRef(new HistoryChannel());
  const retainedHistoryRef = useRef<ReadonlySet<number>>();
  const reconcileHistoryRef = useRef<() => void>();
  const retainHistory = useCallback((tids: ReadonlySet<number>) => {
    retainedHistoryRef.current = tids;
    reconcileHistoryRef.current?.();
  }, []);
  const stashedHistoryRef = useRef(new Map<number, StashedHistory>());
  const interruptedPromptEditsRef = useRef(
    new Map<number, InterruptedPromptEdits>(),
  );
  const deletedHistoryRequestsRef = useRef(
    new Map<number, { outstanding: number; started: boolean }>(),
  );
  const tasksListEpochRef = useRef<number | null>(null);
  const [catalogSync] = useState(() => new CatalogSync());
  // Only the first rows of a warm load are shown.
  const [loadingOtherTasks, setLoadingOtherTasks] = useState(false);
  const [, setCatalogConfirmation] = useState(0);
  const isCatalogTaskConfirmed = useCallback(
    (tid: number) => catalogSync.isConfirmed(tid),
    [catalogSync],
  );
  const [draftStore] = useState(createDraftStore);
  const [reconnectingComposers] = useState(() => new Set<number>());
  const [hiddenDeleteTids] = useState(() => new Set<number>());
  const [projectedCatalog] = useState(
    () => new Map<number, DraftCatalogFields>(),
  );
  const rememberDraftCatalog = useCallback(
    (task: TaskState) => {
      const { tid, title, entryPoint, agentName } = task;
      if (tid !== null && !projectedCatalog.has(tid))
        projectedCatalog.set(tid, { title, entryPoint, agentName });
    },
    [projectedCatalog],
  );
  const requestedProjectTypesRef = useRef(new Map<string, number>());
  const createRuntimeRef = useRef(
    new Map<
      EditorId,
      {
        correlationId: string;
        token: number;
        handle: ReturnType<typeof setTimeout>;
      }
    >(),
  );
  const composerTimers = useRef(
    new Map<EditorId | number, ReturnType<typeof setTimeout>>(),
  );
  const createTokenRef = useRef(0);
  const correlationToEditorRef = useRef(new Map<string, EditorId>());
  const controlledOwnerByTidRef = useRef(
    new Map<number, ControlledDraftOwner>(),
  );
  const nextControlledOwnerLifetimeRef = useRef(0);
  const tombstoneTidToEditorRef = useRef(new Map<number, EditorId>());
  const expectedFocusRef = useRef(new Set<string>());
  const composerResetEpochRef = useRef(0);
  const executeDraftEffectsRef = useRef<
    (effects: readonly DraftEffect[]) => void
  >(() => {
    throw new Error("Draft effect executor is not installed");
  });

  const rebuildDraftIndexes = useCallback((state: DraftState) => {
    const previousOwners = controlledOwnerByTidRef.current;
    const nextOwners = new Map<number, ControlledDraftOwner>();
    correlationToEditorRef.current.clear();
    tombstoneTidToEditorRef.current.clear();
    for (const editorId of Object.keys(state.editors) as EditorId[]) {
      const { remote } = getEditor(state, editorId);
      if (remote.kind === "creating") {
        correlationToEditorRef.current.set(remote.correlationId, editorId);
      }
      if (remote.kind === "present") {
        const previous = previousOwners.get(remote.tid);
        nextOwners.set(
          remote.tid,
          previous?.editorId === editorId
            ? previous
            : {
                editorId,
                lifetime: ++nextControlledOwnerLifetimeRef.current,
              },
        );
      }
      if (remote.kind === "deleting") {
        tombstoneTidToEditorRef.current.set(remote.tid, editorId);
      }
    }
    controlledOwnerByTidRef.current = nextOwners;
  }, []);

  const removeTaskIdentity = useCallback(
    (tid: number) => {
      projectedCatalog.delete(tid);
      hiddenDeleteTids.delete(tid);
      const uuid = tidToUuid.get(tid);
      if (uuid === undefined) return;
      removeTask(uuid);
      ordinaryDraftStore.retire(uuid);
      tidToUuid.delete(tid);
    },
    [hiddenDeleteTids, ordinaryDraftStore, projectedCatalog, removeTask],
  );

  const removeAbsentTasks = useCallback(
    (tids: number[]) => {
      const uuids: string[] = [];
      for (const tid of tids) {
        projectedCatalog.delete(tid);
        hiddenDeleteTids.delete(tid);
        stashedHistoryRef.current.delete(tid);
        const uuid = tidToUuid.get(tid);
        if (uuid === undefined) continue;
        tidToUuid.delete(tid);
        ordinaryDraftStore.retire(uuid);
        uuids.push(uuid);
      }
      removeTasks(uuids);
    },
    [hiddenDeleteTids, ordinaryDraftStore, projectedCatalog, removeTasks],
  );

  const drainControlledEntryRef = useRef<(editorId: EditorId) => void>(() => {
    throw new Error("Controlled image drain is not installed");
  });

  const bindTaskUuid = useCallback(
    (tid: number, uuid: string) => {
      const previousUuid = tidToUuid.get(tid);
      if (previousUuid !== undefined && previousUuid !== uuid)
        removeTaskIdentity(tid);
      tidToUuid.set(tid, uuid);
    },
    [removeTaskIdentity],
  );

  const applyDraftEvent = useCallback(
    (event: DraftEvent) => {
      const previous = draftStore.state;
      const result = reduceDraft(previous, event);
      if (result.state === previous) return result;
      draftStore.state = result.state;
      rebuildDraftIndexes(result.state);
      if (controlledImageStore) {
        for (const key of Object.keys(previous.editors) as EditorId[]) {
          const editor = result.state.editors[key];
          if (!editor || editor.desired.kind === "none") {
            retireControlledImage(controlledImageStore, key);
          } else if (
            editor.remote.kind === "present" &&
            previous.editors[key]!.remote.kind !== "present" &&
            controlledImageStore.entries.has(key)
          ) {
            drainControlledEntryRef.current(key);
          }
        }
      }
      draftStore.publish();
      return result;
    },
    [controlledImageStore, draftStore, rebuildDraftIndexes],
  );

  const taskAttachmentView = useCallback(
    (
      tid: number,
      list = findByTid(tid)?.serverDraftImages ?? { images: [], seq: 0 },
    ) => {
      const item = pendingSeal(composers.current.get(tid)?.model);
      const hidden = new Set(item?.images.map(({ id }) => id));
      return (
        draftImageUploads?.view(tid, list, hidden) ?? {
          persisted: list.images.filter(({ id }) => !hidden.has(id)),
          pending: [],
        }
      );
    },
    [draftImageUploads],
  );

  const editorAttachmentCount = useCallback(
    (editorId: EditorId, excludeId?: string) => {
      const { remote } = getEditor(draftStore.state, editorId);
      const entry = controlledImageStore?.entries.get(editorId);
      if (remote.kind === "present") {
        const { persisted, pending } = taskAttachmentView(remote.tid);
        return (entry?.reading.size ?? 0) + persisted.length + pending.length;
      }
      if (!entry) return 0;
      const count = controlledIntakeCount(entry);
      return entry.images.some(({ id }) => id === excludeId)
        ? count - 1
        : count;
    },
    [controlledImageStore, draftStore, taskAttachmentView],
  );

  const drainControlledEntry = useCallback(
    (editorId: EditorId) => {
      const entry = controlledImageStore!.entries.get(editorId)!;
      const { remote } = getEditor(draftStore.state, editorId);
      if (remote.kind === "present" && entry.images.length) {
        draftImageUploads!.start(remote.tid, entry.images);
        publishControlledImageEntry(entry, [], entry.refusals);
        return;
      }
      executeDraftEffectsRef.current(
        applyDraftEvent({
          type: "set-attachment-count",
          editorId,
          count: editorAttachmentCount(editorId),
        }).effects,
      );
    },
    [
      applyDraftEvent,
      controlledImageStore,
      draftImageUploads,
      draftStore,
      editorAttachmentCount,
    ],
  );
  drainControlledEntryRef.current = drainControlledEntry;

  useLayoutEffect(() => {
    if (!controlledImageStore) return;
    controlledImageStore.onChange = (key) => {
      drainControlledEntry(key as EditorId);
    };
    return () => {
      delete controlledImageStore.onChange;
    };
  }, [controlledImageStore, drainControlledEntry]);

  const projectDraft = useCallback(
    (tid: number, form: ProjectedDraftForm) => {
      const task = findByTid(tid);
      const updated = projectDraftTask(
        task,
        tid,
        form,
        composers.current.get(tid)?.model.local ?? "",
      );
      if (updated !== task) {
        rememberDraftCatalog(task!);
        commitTask(updated.uuid, updated);
      }
    },
    [commitTask, rememberDraftCatalog],
  );

  const registerHistoryRequest = useCallback(
    (task: TaskState, kind: HistoryRequestKind, budget: number): TaskState =>
      enqueueHistoryRequest({ ...task, historyWindowRequest: budget }, kind),
    [],
  );

  const requestHistory = useCallback(
    (
      task: TaskState,
      kind: HistoryRequestKind,
      workspace: string,
      maxEvents?: number,
      startBefore = 0,
    ): TaskState | undefined => {
      const config = historyConfigRef.current;
      if (!config) throw new Error("History request requires server status");
      const candidate =
        task.resume?.phase === "awaiting" && !historyBusy(task)
          ? task.resume.candidate
          : undefined;
      const resume =
        candidate?.history.historyCheckpoint ??
        (!historyBusy(task) && historyChannelRef.current.detached(task.tid!)
          ? task.historyCheckpoint
          : undefined);
      const budget =
        maxEvents ??
        historyRequestBudget(
          candidate ? { ...task, ...candidate.history } : task,
        ) ??
        config.initial_events;
      const requested = registerHistoryRequest(
        task,
        resume ? "resume" : kind,
        budget,
      );
      if (
        !connRef.current?.requestHistory(
          task.tid!,
          workspace,
          budget,
          startBefore,
          ...(resume ? [resume] : []),
        )
      )
        return;
      historyChannelRef.current.sent(task.tid!, workspace);
      return requested;
    },
    [registerHistoryRequest],
  );

  const ensureHistory = useCallback(
    (task: TaskState, workspace: string) =>
      historyChannelRef.current.covers(task.tid!, workspace)
        ? task
        : requestHistory(task, "replace", workspace),
    [requestHistory],
  );

  const requestTaskHistory = useCallback(
    (tid: number) => {
      const task = findByTid(tid);
      if (!task) throw new Error(`History request requires task ${tid}`);
      const requested = ensureHistory(task, "");
      if (!requested) return false;
      if (requested !== task) commitTask(task.uuid, requested, "if-present");
      return true;
    },
    [commitTask, ensureHistory],
  );

  const expandHistory = useCallback(
    (tid: number, maxEvents: number, startBefore: number) => {
      const task = findByTid(tid);
      if (!task || !task.historyLoaded || task.historyWindowStart === 0)
        throw new Error(
          `History expansion requires a loaded window for task ${tid}`,
        );
      if (historyChannelRef.current.inFlight(tid) || historyBusy(task)) return;
      const workspace =
        task.status === "importable"
          ? (readBrowserRoute().workspace ?? "")
          : "";
      const requested = requestHistory(
        task,
        "expand",
        workspace,
        maxEvents,
        startBefore,
      );
      if (!requested)
        throw new Error(`History expansion failed for task ${tid}`);
      commitTask(task.uuid, requested);
    },
    [commitTask, requestHistory],
  );
  const loadMoreHistory = useCallback(
    (tid: number) => {
      const task = findByTid(tid)!;
      expandHistory(
        tid,
        2 * (task.historyLength - task.historyWindowStart),
        task.historyWindowStart,
      );
    },
    [expandHistory],
  );
  const loadAllHistory = useCallback(
    (tid: number) => {
      expandHistory(tid, 0, 0);
    },
    [expandHistory],
  );

  const [pendingSendNow, setPendingSendNow] = useState<ReadonlySet<string>>(
    () => new Set(),
  );
  const [pendingTitleSaves, setPendingTitleSaves] = useState<
    ReadonlySet<number>
  >(() => new Set());
  const [taskSettings, setTaskSettings] = useState<
    ReadonlyMap<number, TaskPanelSettings>
  >(() => new Map());
  const taskSettingsRef = useRef(taskSettings);
  const publishTaskSettings = useCallback(
    (next: ReadonlyMap<number, TaskPanelSettings>) => {
      taskSettingsRef.current = next;
      setTaskSettings(next);
    },
    [],
  );
  const updateTaskSettings = useCallback(
    (tid: number, settings: TaskPanelSettings | undefined) => {
      const next = new Map(taskSettingsRef.current);
      if (settings) next.set(tid, settings);
      else next.delete(tid);
      publishTaskSettings(next);
    },
    [publishTaskSettings],
  );
  const writeOwnersRef = useRef(
    new Map<
      string,
      | { kind: "prompt-draft"; tid: number }
      | { kind: "resume"; tid: number }
      | { kind: "send-now"; tid: number; nonce: string }
      | {
          kind: "mcp" | "disk_cleanup";
          tid: number;
          onResult: (error?: string) => void;
        }
      | { kind: "composer" | "recall"; tid: number }
      | {
          kind: "draft";
          editorId: EditorId;
          tid: number;
        }
      | {
          kind: "panel-settings";
          tid: number;
          field: "overrides" | "agent" | "taskType";
        }
      | { kind: "prompt-answer"; tid: number; onSettled: () => void }
      | {
          kind: "panel-title";
          tid: number;
          onResult: (success: boolean) => void;
        }
    >(),
  );
  const requestDiskUsage = useCallback(
    (tid: number) => {
      const task = findByTid(tid);
      if (!task) return;
      if (task.diskUsage?.pending) {
        if (!task.diskUsage.queued)
          commitTask(
            task.uuid,
            { ...task, diskUsage: { ...task.diskUsage, queued: true } },
            "if-present",
          );
        return;
      }
      const requestId = crypto.randomUUID();
      const sent = connRef.current?.requestDiskUsage(tid, requestId) === true;
      commitTask(
        task.uuid,
        {
          ...task,
          diskUsage: {
            requestId,
            pending: sent,
            queued: false,
            view: task.diskUsage?.view,
            error: sent ? undefined : "Connection closed",
          },
        },
        "if-present",
      );
    },
    [commitTask],
  );
  const requestDiskCleanup = useCallback(
    (tid: number) => {
      const task = findByTid(tid);
      if (!task || task.diskCleanup?.pending) return;
      commitTask(
        task.uuid,
        { ...task, diskCleanup: { pending: true } },
        "if-present",
      );
      const onResult = (error?: string) => {
        const current = findByTid(tid);
        if (current)
          commitTask(
            current.uuid,
            {
              ...current,
              diskCleanup:
                error === undefined ? null : { pending: false, error },
            },
            "if-present",
          );
      };
      const id = crypto.randomUUID();
      writeOwnersRef.current.set(id, { kind: "disk_cleanup", tid, onResult });
      if (!connRef.current?.requestDiskCleanup(tid, id)) {
        writeOwnersRef.current.delete(id);
        onResult("Connection closed");
      }
    },
    [commitTask],
  );
  const sendPromptDraft = useCallback(
    (tid: number, write: PromptDraftWrite) => {
      const { promptId, correlation } = write;
      writeOwnersRef.current.set(correlation, { kind: "prompt-draft", tid });
      const sent =
        write.field === "pendingAskUser"
          ? connRef.current?.setAskUserDraft(
              tid,
              promptId,
              write.draft,
              correlation,
            )
          : write.field === "pendingPermission"
            ? connRef.current?.setPermissionDraft(
                tid,
                promptId,
                write.draft,
                correlation,
              )
            : connRef.current?.setAgentDialogDraft(
                tid,
                promptId,
                write.draft,
                correlation,
              );
      if (!sent) writeOwnersRef.current.delete(correlation);
    },
    [],
  );
  const commitObservedPromptEdits = useCallback(
    (
      tid: number,
      task: TaskState,
      fields: readonly (keyof InterruptedPromptEdits)[],
      publication: "always" | "if-present",
    ) => {
      const interrupted = interruptedPromptEditsRef.current.get(tid);
      if (!interrupted) {
        commitTask(task.uuid, task, publication);
        return;
      }
      const recovered = recoverPromptEdits(task, interrupted, fields, () =>
        crypto.randomUUID(),
      );
      if (recovered.remaining)
        interruptedPromptEditsRef.current.set(tid, recovered.remaining);
      else interruptedPromptEditsRef.current.delete(tid);
      commitTask(task.uuid, recovered.task, publication);
      for (const write of recovered.writes) sendPromptDraft(tid, write);
    },
    [commitTask, sendPromptDraft],
  );
  const composerConnected = useCallback(
    (key: EditorId | number) =>
      isCurrentOpenEpoch(openConnectionEpochRef.current) &&
      (typeof key !== "number" ||
        (!reconnectingComposers.has(key) &&
          (!catalogSync.checkpoint || catalogSync.isConfirmed(key)))),
    [catalogSync, isCurrentOpenEpoch, reconnectingComposers],
  );

  const composerSendBlock = useCallback(
    (
      tid: number,
      model = composers.current.get(tid)?.model,
      connected = composerConnected(tid),
    ): ComposerSendBlock | null => {
      if (!composerAcceptsPress(model, connected)) {
        if (connected && model?.op)
          return model.op.kind === "seal" ? "submitting" : "saving";
        return "unavailable";
      }
      for (const owner of writeOwnersRef.current.values()) {
        if (owner.tid !== tid) continue;
        if (owner.kind === "recall") return "returning";
        if (
          owner.kind === "draft" ||
          owner.kind === "panel-settings" ||
          owner.kind === "panel-title"
        )
          return "saving";
      }
      return null;
    },
    [composerConnected],
  );

  const publishComposerReadiness = useCallback(
    (tid: number) => {
      const task = findByTid(tid);
      const blocked = composerSendBlock(tid);
      if (task && task.composerSendBlock !== blocked)
        commitTask(task.uuid, { ...task, composerSendBlock: blocked });
    },
    [commitTask, composerSendBlock],
  );

  const ensureComposer = useCallback(
    (key: EditorId | number, task?: TaskState) => {
      const existing = composers.current.get(key);
      if (existing) return existing;
      const tid = typeof key === "number" ? key : undefined;
      const entry = {
        model: {
          ...makeComposer(tid),
          local: task?.serverDraft ?? "",
        },
      };
      composers.current.set(key, entry);
      return entry;
    },
    [],
  );

  const dispatchComposer = useCallback(
    (key: EditorId | number, event: ComposerEvent, publishTask = true) => {
      const entry = composers.current.get(key)!;
      const connected = event.type === "recover" || composerConnected(key);
      const previous = entry.model;
      const { model, effects, prepended } = reduceComposer(
        previous,
        event,
        crypto.randomUUID(),
        connected,
      );
      entry.model = model;
      if (typeof key === "number") {
        if (connected || composerIsClean(model))
          reconnectingComposers.delete(key);
        else reconnectingComposers.add(key);
      }
      for (const effect of effects) {
        if (effect.type === "toast")
          addToastRef.current("error", effect.reason);
        else {
          const request = effect.request;
          if (!connRef.current?.writeComposer(request))
            throw new Error("Composer request outside its connection epoch");
          writeOwnersRef.current.set(request.correlation_id!, {
            kind: "composer",
            tid: request.tid,
          });
        }
      }
      if (typeof key === "number" && publishTask) {
        const task = findByTid(key);
        if (task) {
          const pending = pendingSeals(model, task.pendingSeals);
          const blocked = composerSendBlock(key, model, connected);
          const owner = controlledOwnerByTidRef.current.get(key);
          const editor = owner && draftStore.state.editors[owner.editorId];
          const controlled =
            editor?.desired.kind === "editing" &&
            !pendingSeal(model) &&
            !task.outbox.length;
          const title = controlled
            ? editor.desired.kind === "editing" &&
              hasDraftTitle(editor.desired.title)
              ? editor.desired.title
              : projectedTitle(model.local)
            : task.title;
          const ordinaryDraftPresent = !controlled && model.local !== "";
          if (task.title !== title) rememberDraftCatalog(task);
          if (
            task.pendingSeals !== pending ||
            task.composerSendBlock !== blocked ||
            (event.type === "press" && task.draftReturn !== undefined) ||
            task.title !== title ||
            !!task.ordinaryDraftPresent !== ordinaryDraftPresent
          )
            commitTask(task.uuid, {
              ...task,
              pendingSeals: pending,
              composerSendBlock: blocked,
              ordinaryDraftPresent,
              draftReturn:
                event.type === "press" ? undefined : task.draftReturn,
              title,
            });
          if (model.local !== previous.local)
            ordinaryDraftStore.publish(task.uuid, prepended);
        }
      }
      if (model !== previous)
        for (const listener of composerListeners.current.get(key) ?? [])
          listener();
      return model;
    },
    [
      commitTask,
      composerSendBlock,
      draftStore,
      composerConnected,
      reconnectingComposers,
      ordinaryDraftStore,
      rememberDraftCatalog,
    ],
  );

  const editorKey = useCallback(
    (editorId: EditorId) => {
      const { remote } = getEditor(draftStore.state, editorId);
      return remote.kind === "present" ? remote.tid : editorId;
    },
    [draftStore],
  );

  const editOrdinary = useCallback(
    (uuid: string, text: string) => {
      const tid = liveStates.get(uuid)?.tid;
      if (typeof tid === "number") {
        ensureComposer(tid, liveStates.get(uuid));
        dispatchComposer(tid, { type: "edit", text });
      }
    },
    [dispatchComposer, ensureComposer],
  );
  ordinaryEdit.current = editOrdinary;

  const recallOutboxItem = useCallback(
    (tid: number, item_id: string) => {
      const correlation_id = crypto.randomUUID();
      if (
        connRef.current?.recallOutboxItem({
          type: "recall_outbox_item",
          tid,
          item_id,
          correlation_id,
        })
      ) {
        writeOwnersRef.current.set(correlation_id, { kind: "recall", tid });
        publishComposerReadiness(tid);
      }
    },
    [publishComposerReadiness],
  );
  const saveDraft = useCallback(
    (tid: number, trigger: DraftSaveTrigger) => {
      const task = findByTid(tid);
      if (!task || !admits(task, "draft")) return false;
      ensureComposer(tid, task);
      dispatchComposer(tid, { type: "flush", trigger });
      return isCurrentOpenEpoch(openConnectionEpochRef.current);
    },
    [dispatchComposer, ensureComposer, isCurrentOpenEpoch],
  );

  const showServerError = useCallback((message: string, tid?: number) => {
    console.error("Server error:", message, "tid:", tid);
    setServerError({ message, tid });
  }, []);

  const sendRealTask = useCallback(
    (uuid: string, text: string, images?: readonly DraftImage[]) => {
      const task = liveStates.get(uuid);
      if (!task || task.tid === null)
        throw new Error(`Cannot send to missing real task ${uuid}`);
      if (
        !isCurrentOpenEpoch(openConnectionEpochRef.current) ||
        !admits(task, "send") ||
        task.ending ||
        composerSendBlock(task.tid)
      )
        return false;
      const attachments = taskAttachmentView(task.tid);
      if (attachments.pending.length) return false;
      const settled = images ?? [];
      if (settled.length && task.imageInputUnavailable !== undefined)
        return false;
      if (text === "" && !settled.length) return false;
      dispatchComposer(task.tid, {
        type: "press",
        item: { id: crypto.randomUUID(), text, images: settled },
      });
      requestTaskHistory(task.tid);
      return true;
    },
    [
      composerSendBlock,
      dispatchComposer,
      isCurrentOpenEpoch,
      requestTaskHistory,
      taskAttachmentView,
    ],
  );

  const executeDraftEffects = useCallback(
    (effects: readonly DraftEffect[]) => {
      for (const effect of effects) {
        switch (effect.type) {
          case "schedule-create": {
            const existing = createRuntimeRef.current.get(effect.editorId);
            if (existing) {
              if (existing.correlationId !== effect.correlationId) {
                throw new Error(
                  "Different draft creation is already scheduled",
                );
              }
              break;
            }
            const token = ++createTokenRef.current;
            const handle = setTimeout(() => {
              const current = createRuntimeRef.current.get(effect.editorId);
              if (
                !current ||
                current.correlationId !== effect.correlationId ||
                current.token !== token
              )
                return;
              createRuntimeRef.current.delete(effect.editorId);
              const result = applyDraftEvent({
                type: "create-timer-due",
                editorId: effect.editorId,
                correlationId: effect.correlationId,
              });
              executeDraftEffectsRef.current(result.effects);
            }, effect.delayMs);
            createRuntimeRef.current.set(effect.editorId, {
              correlationId: effect.correlationId,
              token,
              handle,
            });
            break;
          }

          case "cancel-create-schedule": {
            const existing = createRuntimeRef.current.get(effect.editorId);
            if (existing?.correlationId === effect.correlationId) {
              clearTimeout(existing.handle);
              createRuntimeRef.current.delete(effect.editorId);
            }
            break;
          }

          case "create-task": {
            const editor = getEditor(draftStore.state, effect.editorId);
            connRef.current?.createTask(
              editor.project.workspace,
              editor.project.projectPath,
              effect.entryPoint,
              "",
              effect.agent,
              effect.correlationId,
            );
            break;
          }

          case "write-field": {
            const { tid, value, id, editorId } = effect;
            writeOwnersRef.current.set(id, { kind: "draft", editorId, tid });
            publishComposerReadiness(tid);
            connRef.current?.setTaskTitle(tid, value, id);
            break;
          }
          case "write-selection": {
            const {
              id,
              editorId,
              tid,
              entryPoint,
              agent,
              overrides,
              stoppedField,
            } = effect;
            writeOwnersRef.current.set(id, { kind: "draft", editorId, tid });
            publishComposerReadiness(tid);
            const conn = connRef.current;
            switch (stoppedField) {
              case "agent":
                conn?.setAgentName(tid, agent!, id);
                break;
              case "overrides":
                conn?.setTaskOverrides(tid, overrides!, id);
                break;
              case undefined:
                conn?.setDraftSelection(
                  tid,
                  { entryPoint, agent, overrides },
                  id,
                );
                break;
            }
            break;
          }
          case "show-error":
            showServerError(effect.message, effect.tid);
            break;

          case "clear-task-draft": {
            ensureComposer(effect.tid, findByTid(effect.tid));
            dispatchComposer(effect.tid, { type: "edit", text: "" });
            saveDraft(effect.tid, "controlled_clear");
            const list = findByTid(effect.tid)?.serverDraftImages;
            if (list) {
              for (const { id } of taskAttachmentView(effect.tid, list)
                .persisted)
                draftImageUploads!.remove(effect.tid, id, list);
            }
            break;
          }

          case "project-draft":
            projectDraft(effect.tid, effect.form);
            break;

          case "delete-task": {
            composers.current.delete(effect.tid);
            reconnectingComposers.delete(effect.tid);
            const uuid = tidToUuid.get(effect.tid);
            if (uuid !== undefined) {
              hiddenDeleteTids.add(effect.tid);
              unpublishTask(uuid);
            }
            const editor = getEditor(draftStore.state, effect.editorId);
            returnFromDeletedDraft(editor.project, effect.tid);
            connRef.current?.deleteTask(effect.tid);
            break;
          }

          default:
            assertNeverDraftEffect(effect);
        }
      }
    },
    [
      applyDraftEvent,
      dispatchComposer,
      ensureComposer,
      draftImageUploads,
      taskAttachmentView,
      draftStore,
      hiddenDeleteTids,
      reconnectingComposers,
      returnFromDeletedDraft,
      projectDraft,
      publishComposerReadiness,
      saveDraft,
      showServerError,
      unpublishTask,
    ],
  );
  executeDraftEffectsRef.current = executeDraftEffects;

  const materializeDraftTask = useCallback(
    (
      tid: number,
      workspace: string,
      projectPath: string,
      parentTid: number | undefined,
      relationType: string | undefined,
      agentName: string,
      actionRefusals: TaskCreatedMessage["action_refusals"],
      composerText: string,
      desired: Exclude<
        ReturnType<typeof getEditor>["desired"],
        { kind: "none" }
      >,
    ) => {
      if (desired.entryPoint === null)
        throw new Error("Created draft requires an entry point");
      const title = hasDraftTitle(desired.title)
        ? desired.title
        : projectedTitle(composerText);
      const base = makeTaskState(
        tid,
        false,
        false,
        title,
        false,
        workspace,
        projectPath,
        parentTid,
        relationType,
        "pending",
        false,
        false,
        false,
        false,
        undefined,
        false,
        undefined,
        undefined,
        undefined,
        desired.entryPoint,
      );
      const task: TaskState = {
        ...base,
        detailsLoaded: false,
        agentName,
        actionRefusals,
        composerSendBlock: "unavailable",
      };
      bindTaskUuid(tid, task.uuid);
      commitTask(task.uuid, task);
    },
    [bindTaskUuid, commitTask],
  );

  const releaseTombstonedActivity = useCallback(
    (
      editorId: EditorId,
      observation: TaskObservation,
    ): readonly DraftEffect[] | null => {
      if (!isActiveObservation(observation)) return null;
      const result = applyDraftEvent({
        type: "task-observed",
        editorId,
        observation,
      });
      return result.effects;
    },
    [applyDraftEvent],
  );

  // -- Live stdout message handler --
  // Reduces against the mutable liveStates map (synchronous), fires
  // notifications, then enqueues a Preact state update for rendering.
  const handleUnconfirmedUserMessage = useCallback(
    (
      dirty: Set<string>,
      tid: number,
      msg: AgnosticEvent,
      nonce?: string,
      nativeUuid?: string,
      agentAcked = false,
      seq?: number,
      correlationId?: string,
      base?: number | null,
    ) => {
      if (tombstoneTidToEditorRef.current.has(tid)) return;
      const editorId = controlledOwnerByTidRef.current.get(tid)?.editorId;
      const effects = editorId
        ? applyDraftEvent({
            type: "task-observed",
            editorId,
            observation: { tid, hasMessages: true },
          }).effects
        : [];
      const uuid = tidToUuid.get(tid);
      if (!uuid) {
        executeDraftEffectsRef.current(effects);
        return;
      }
      const prev = liveStates.get(uuid) ?? {
        ...makeTaskState(tid, true),
        detailsLoaded: false,
        uuid,
      };
      const origin = frameOrigin(prev, seq);
      const batch = batchFor(uuid);
      const updated = reduceUnconfirmedUserMessageIn(
        batch,
        prev,
        msg,
        nonce,
        nativeUuid,
        agentAcked,
        seq,
        correlationId,
        base,
        origin,
      );
      const replaying = isFullHistoryReplay(prev);
      const next = replaying ? batch.object(updated) : updated;
      if (replaying) {
        next.historyReceived = (next.historyReceived ?? 0) + 1;
      }
      markDirty(dirty, uuid, next);
      executeDraftEffectsRef.current(effects);
    },
    [applyDraftEvent],
  );

  const observeTaskMessage = useCallback(
    (tid: number) => {
      if (tombstoneTidToEditorRef.current.has(tid)) return [];
      const editorId = controlledOwnerByTidRef.current.get(tid)?.editorId;
      return editorId
        ? applyDraftEvent({
            type: "task-observed",
            editorId,
            observation: { tid, hasMessages: true },
          }).effects
        : [];
    },
    [applyDraftEvent],
  );

  const handleTaskMessage = useCallback(
    (
      dirty: Set<string>,
      tid: number,
      msg: AgnosticEvent,
      seq?: number,
      ts?: number,
      refs?: HistoryReferences,
      cursor?: number,
    ) => {
      if (tombstoneTidToEditorRef.current.has(tid)) return;
      const effects =
        msg.type === "cydo/event_patch" ? [] : observeTaskMessage(tid);
      const uuid = tidToUuid.get(tid);
      if (!uuid) {
        executeDraftEffectsRef.current(effects);
        return;
      }
      const prev = liveStates.get(uuid) ?? {
        ...makeTaskState(tid, true),
        detailsLoaded: false,
        uuid,
      };
      const origin = frameOrigin(prev, seq);
      const updated = reduceTaskEventIn(
        batchFor(uuid),
        prev,
        msg,
        seq,
        ts,
        refs,
        cursor,
        origin,
      );
      let recoveredDraft: string | undefined;
      if (
        msg.type === "user_message/consumed" &&
        msg.consumed_as === "cancelled" &&
        msg.correlation_id
      )
        recoveredDraft = settleUnsend(tid, msg.correlation_id);
      markDirty(dirty, uuid, updated);
      if (recoveredDraft !== undefined)
        dispatchComposer(tid, { type: "prepend", text: recoveredDraft });
      executeDraftEffectsRef.current(effects);
    },
    [observeTaskMessage, dispatchComposer, settleUnsend],
  );

  const handleDraftUpdatedMessage = useCallback(
    (msg: DraftUpdatedMessage) => {
      const task = findByTid(msg.tid);
      if (!task || hiddenDeleteTids.has(msg.tid)) return;
      const previous = composers.current.get(msg.tid)?.model;
      const updated = applyTaskControl(task, msg);
      // The draft frame can carry the composer image list as well as a receipt.
      const model = dispatchComposer(
        msg.tid,
        { type: "frame", frame: msg },
        false,
      );
      const controlled =
        controlledOwnerByTidRef.current.has(msg.tid) &&
        !updated.outbox.length &&
        !pendingSeal(model);
      const editorId = controlledOwnerByTidRef.current.get(msg.tid)?.editorId;
      const editor = editorId ? draftStore.state.editors[editorId] : undefined;
      const title =
        controlled &&
        editor?.desired.kind === "editing" &&
        !hasDraftTitle(editor.desired.title)
          ? projectedTitle(model.local)
          : updated.title;
      if (updated.title !== title) rememberDraftCatalog(updated);
      commitTask(task.uuid, {
        ...updated,
        title,
        pendingSeals: pendingSeals(model, task.pendingSeals),
        composerSendBlock: composerSendBlock(msg.tid, model),
        ordinaryDraftPresent: !controlled && model.local !== "",
      });
      if (model.local !== previous?.local)
        ordinaryDraftStore.publish(
          task.uuid,
          msg.op === "return" || msg.op === "recall",
        );
    },
    [
      commitTask,
      composerSendBlock,
      dispatchComposer,
      draftStore,
      ordinaryDraftStore,
      rememberDraftCatalog,
      hiddenDeleteTids,
    ],
  );

  const [taskPrompts, setTaskPrompts] = useState<
    Record<number, TaskPromptsMessage>
  >({});

  const receivedTaskPrompts = useRef(false);
  const invalidateTaskPrompts = useCallback(
    (matches: (tid: number) => boolean) => {
      setTaskPrompts((prompts) => {
        const entries = Object.entries(prompts);
        const retained = entries.filter(([tid]) => !matches(Number(tid)));
        return retained.length === entries.length
          ? prompts
          : Object.fromEntries(retained);
      });
    },
    [],
  );

  const invalidatePanelCatalog = useCallback(
    (projectPath?: string) => {
      const matches = (tid: number) =>
        projectPath === undefined ||
        projectPath === findByTid(tid)?.projectPath;
      const updated = new Map<number, TaskPanelSettings>();
      for (const [tid, settings] of taskSettingsRef.current) {
        if (!matches(tid)) continue;
        updated.set(tid, {
          ...settings,
          defaults: undefined,
          loadingIdentity: undefined,
          typeChoice: undefined,
          catalogRevision: (settings.catalogRevision ?? 0) + 1,
        });
      }
      if (updated.size)
        publishTaskSettings(new Map([...taskSettingsRef.current, ...updated]));
      invalidateTaskPrompts(matches);
    },
    [invalidateTaskPrompts, publishTaskSettings],
  );

  const applyTaskSnapshotEntry = useCallback(
    (
      tid: number,
      row: TaskCatalogRow | undefined,
      details: TaskDetails | undefined,
      draftImagesSeq: number,
      initialCatalog = false,
    ) => {
      if (
        initialCatalog &&
        row &&
        !tidToUuid.has(tid) &&
        !stashedHistoryRef.current.has(tid) &&
        !tombstoneTidToEditorRef.current.has(tid) &&
        !controlledOwnerByTidRef.current.has(tid) &&
        !taskSettingsRef.current.has(tid) &&
        !composers.current.has(tid) &&
        !composerListeners.current.has(tid) &&
        !writeOwnersRef.current.size &&
        !receivedTaskPrompts.current
      ) {
        const updated = taskStateFromCatalogRow(
          row,
          undefined,
          undefined,
          draftImagesSeq,
        );
        bindTaskUuid(tid, updated.uuid);
        const local = updated.serverDraft ?? "";
        composers.current.set(tid, {
          model: {
            ...makeComposer(tid),
            local,
            base: serverComposer(updated),
          },
        });
        updated.pendingSeals = noPendingSeals;
        updated.composerSendBlock = null;
        updated.ordinaryDraftPresent = local !== "";
        return { updated, effects: noDraftEffects, firstInsert: true };
      }
      const existing = findByTid(tid);
      const observation = taskObservationFromEntry(
        tid,
        row,
        (existing?.messages.length ?? 0) > 0 &&
          (row?.status !== "pending" || row.first_submission_accepted === true),
      );
      const tombstoneEditorId = tombstoneTidToEditorRef.current.get(tid);
      const effects: DraftEffect[] = [];
      if (tombstoneEditorId) {
        const released = releaseTombstonedActivity(
          tombstoneEditorId,
          observation,
        );
        if (!released) {
          if (row) {
            const hidden = taskStateFromCatalogRow(
              row,
              existing,
              tidToUuid.get(tid),
              draftImagesSeq,
            );
            bindTaskUuid(tid, hidden.uuid);
            projectedCatalog.delete(tid);
            hiddenDeleteTids.add(tid);
            // The row is part of the checkpoint even while deletion hides it.
            commitTask(hidden.uuid, hidden, "if-present");
          }
          return null;
        }
        effects.push(...released);
      }
      if (!row && !existing) return null;
      const stash =
        row && row.status !== "importable"
          ? stashedHistoryRef.current.get(tid)
          : undefined;
      const wasHidden = hiddenDeleteTids.has(tid);
      if (row) {
        stashedHistoryRef.current.delete(tid);
        projectedCatalog.delete(tid);
        hiddenDeleteTids.delete(tid);
      }
      let updated = row
        ? taskStateFromCatalogRow(
            row,
            stash ? undefined : existing,
            stash?.carried.uuid ?? tidToUuid.get(tid),
            draftImagesSeq,
            initialCatalog,
          )
        : existing!;
      if (details) updated = applyTaskDetails(updated, details);
      const retainedComposer = composers.current.get(tid)?.model;
      if (
        initialCatalog &&
        !wasHidden &&
        updated === existing &&
        retainedComposer &&
        composerIsClean(retainedComposer) &&
        composerMatchesTask(retainedComposer.base, updated) &&
        !updated.composerSendBlock &&
        updated.ordinaryDraftPresent === (retainedComposer.local !== "") &&
        !reconnectingComposers.has(tid) &&
        !controlledOwnerByTidRef.current.has(tid) &&
        !taskSettingsRef.current.has(tid) &&
        !writeOwnersRef.current.size
      )
        return {
          updated,
          effects: noDraftEffects,
          firstInsert: false,
          unchanged: true,
        };
      const loadingIdentity =
        existing?.taskType !== updated.taskType
          ? "taskType"
          : existing?.agentName !== updated.agentName
            ? "agent"
            : undefined;
      const defaultsChanged =
        loadingIdentity !== undefined ||
        existing?.entryPoint !== updated.entryPoint ||
        existing?.workspace !== updated.workspace ||
        existing?.projectPath !== updated.projectPath ||
        (existing?.status === "importable") !==
          (updated.status === "importable");
      if (
        defaultsChanged ||
        existing?.overrides?.prompt_template !==
          updated.overrides?.prompt_template ||
        existing?.overrides?.system_prompt_template !==
          updated.overrides?.system_prompt_template
      ) {
        invalidateTaskPrompts((candidateTid) => candidateTid === tid);
      }
      const settings = taskSettingsRef.current.get(tid);
      if (settings && updated.detailsLoaded) {
        const edit = observeTaskType(
          observeAgent(
            observe(settings.edit, updated.overrides ?? {}),
            updated.agentName ?? "",
          ),
          updated.taskType ?? "",
        );
        if (defaultsChanged || edit !== settings.edit)
          updateTaskSettings(tid, {
            ...settings,
            defaults: defaultsChanged ? undefined : settings.defaults,
            loadingIdentity: defaultsChanged
              ? loadingIdentity
              : settings.loadingIdentity,
            edit,
          });
      }
      bindTaskUuid(tid, updated.uuid);
      const hadComposer = composers.current.has(tid);
      const entryModel = ensureComposer(tid, updated);
      const base = serverComposer(updated);
      const model = row
        ? dispatchComposer(
            tid,
            !hadComposer || composerConnected(tid)
              ? { type: "entry", entry: base }
              : { type: "recover", snapshot: base },
            false,
          )
        : entryModel.model;
      const owner = controlledOwnerByTidRef.current.get(tid);
      if (owner) {
        effects.push(
          ...applyDraftEvent({
            type: "task-observed",
            editorId: owner.editorId,
            observation,
          }).effects,
        );
      }
      const seeded = {
        ...(stash ? seedRetainedTask(updated, stash) : updated),
        pendingSeals: pendingSeals(model, updated.pendingSeals),
        composerSendBlock: composerSendBlock(
          tid,
          model,
          !!row || composerConnected(tid),
        ),
        ordinaryDraftPresent:
          !controlledOwnerByTidRef.current.has(tid) && model.local !== "",
      };
      return {
        updated: stash ? (ensureHistory(seeded, "") ?? seeded) : seeded,
        effects,
        firstInsert: false,
      };
    },
    [
      applyDraftEvent,
      bindTaskUuid,
      commitTask,
      ensureHistory,
      composerSendBlock,
      composerConnected,
      ensureComposer,
      dispatchComposer,
      releaseTombstonedActivity,
      invalidateTaskPrompts,
      updateTaskSettings,
      projectedCatalog,
      hiddenDeleteTids,
    ],
  );

  const applyCatalogRows = useCallback(
    (
      rows: readonly TaskCatalogRow[],
      draftImagesSeq: number,
      historyTid: number | undefined,
    ) => {
      const updates = new Map<string, TaskState>();
      const effects: DraftEffect[] = [];
      let firstInsert = true;
      for (const entry of rows) {
        const result = applyTaskSnapshotEntry(
          entry.tid,
          entry,
          undefined,
          draftImagesSeq,
          true,
        );
        if (result?.unchanged && entry.tid !== historyTid) continue;
        firstInsert &&= result?.firstInsert === true;
        if (!result) continue;
        let updated = result.updated;
        if (entry.tid === historyTid) {
          const config = historyConfigRef.current;
          if (!config) throw new Error("Focus history requires server status");
          updated = registerHistoryRequest(
            updated,
            "replace",
            config.initial_events,
          );
        }
        updates.set(updated.uuid, updated);
        effects.push(...result.effects);
      }
      return { updates, effects, firstInsert };
    },
    [applyTaskSnapshotEntry, registerHistoryRequest],
  );

  const handleControlMessage = useCallback(
    (dirty: Set<string>, msg: Exclude<ControlMessage, DraftUpdatedMessage>) => {
      const invalidatedTid = stashInvalidatedBy(msg);
      if (invalidatedTid !== undefined)
        stashedHistoryRef.current.delete(invalidatedTid);
      const controlledTid =
        msg.type === "task_updated"
          ? msg.task.tid
          : "tid" in msg && typeof msg.tid === "number"
            ? msg.tid
            : undefined;
      const historyReply =
        msg.type === "task_history_start" || msg.type === "task_history_resume"
          ? "start"
          : msg.type === "task_history_end"
            ? "end"
            : msg.type === "error" && msg.operation === "request_history"
              ? "error"
              : undefined;
      if (historyReply && controlledTid !== undefined) {
        const deleted = deletedHistoryRequestsRef.current.get(controlledTid);
        if (deleted) {
          assertHistoryReplyPhase(historyReply, deleted, controlledTid);
          deleted.started = historyReply === "start";
          if (historyReply !== "start" && --deleted.outstanding === 0)
            deletedHistoryRequestsRef.current.delete(controlledTid);
          return;
        }
      }
      if (
        controlledTid !== undefined &&
        msg.type !== "task_write_result" &&
        msg.type !== "task_deleted" &&
        msg.type !== "task_updated" &&
        tombstoneTidToEditorRef.current.has(controlledTid)
      )
        return;
      switch (msg.type) {
        case "question_event_location":
          setQuestionEventLocation(msg);
          break;
        case "task_write_result": {
          if (msg.tid === -1 && msg.error !== undefined) {
            const attempt = settingsCreateRef.current;
            if (attempt && attempt.correlation === msg.correlation_id) {
              settingsCreateRef.current = null;
              setSettingsCreatePending(false);
              setSettingsCreateError({
                agent: attempt.agent,
                message: msg.error,
              });
              break;
            }
            const editorId = correlationToEditorRef.current.get(
              msg.correlation_id,
            );
            if (editorId !== undefined) {
              const model = composers.current.get(editorId)?.model;
              executeDraftEffects(
                applyDraftEvent({
                  type: "create-rejected",
                  editorId,
                  reason: msg.error,
                  errorField: msg.error_field,
                  hasText: model && model.local !== "",
                }).effects,
              );
            }
            break;
          }
          const owner = writeOwnersRef.current.get(msg.correlation_id);
          if (!owner || owner.tid !== msg.tid)
            throw new Error(`Unknown task write result: ${msg.correlation_id}`);
          writeOwnersRef.current.delete(msg.correlation_id);
          switch (owner.kind) {
            case "send-now":
              setPendingSendNow((pending) => {
                const next = new Set(pending);
                next.delete(`${owner.tid}:${owner.nonce}`);
                return next;
              });
              if (msg.error !== undefined) showServerError(msg.error, msg.tid);
              else if (msg.notice !== undefined)
                addToastRef.current("info", msg.notice);
              break;
            case "prompt-draft": {
              const task = findByTid(msg.tid);
              if (task) {
                const updated = settlePromptDraft(task, msg.correlation_id);
                if (updated !== task)
                  commitTask(task.uuid, updated, "if-present");
              }
              break;
            }
            case "composer": {
              if (
                msg.error === undefined ||
                tombstoneTidToEditorRef.current.has(msg.tid)
              )
                break;
              const task = findByTid(msg.tid);
              if (!task) break;
              dispatchComposer(msg.tid, {
                type: "refused",
                correlation: msg.correlation_id,
                error: msg.error,
              });
              break;
            }
            case "recall":
              if (msg.error !== undefined && msg.error !== "already_returned")
                addToastRef.current(
                  "info",
                  msg.error === "already_sent"
                    ? "The message was already sent."
                    : msg.error,
                );
              publishComposerReadiness(owner.tid);
              break;
            case "disk_cleanup":
            case "mcp":
              owner.onResult(msg.error);
              break;
            case "resume":
              if (msg.error !== undefined) showServerError(msg.error, msg.tid);
              break;
            case "draft": {
              if (draftStore.state.editors[owner.editorId])
                executeDraftEffects(
                  applyDraftEvent({
                    type: "write-result",
                    editorId: owner.editorId,
                    id: msg.correlation_id,
                    error: msg.error,
                    errorField: msg.error_field,
                    notice: msg.notice,
                  }).effects,
                );
              publishComposerReadiness(owner.tid);
              break;
            }
            case "panel-settings": {
              const settings = taskSettingsRef.current.get(owner.tid)!;
              updateTaskSettings(owner.tid, {
                ...settings,
                edit:
                  owner.field === "agent"
                    ? settleAgent(settings.edit, msg.correlation_id, msg.error)
                    : owner.field === "taskType"
                      ? settleTaskType(
                          settings.edit,
                          msg.correlation_id,
                          msg.error,
                        )
                      : settle(
                          settings.edit,
                          msg.correlation_id,
                          msg.error,
                          msg.error_field,
                        ),
              });
              publishComposerReadiness(owner.tid);
              break;
            }
            case "prompt-answer":
              owner.onSettled();
              if (msg.error !== undefined) showServerError(msg.error, msg.tid);
              break;
            case "panel-title":
              setPendingTitleSaves((pending) => {
                const next = new Set(pending);
                next.delete(owner.tid);
                return next;
              });
              owner.onResult(msg.error === undefined);
              if (msg.error !== undefined) showServerError(msg.error, msg.tid);
              publishComposerReadiness(owner.tid);
              break;
          }
          break;
        }
        case "workspaces_list": {
          rememberRouteProject();
          workspacesRef.current = msg.workspaces;
          rememberRouteProject();
          setWorkspaces(msg.workspaces);
          setWorkspacesReceived(true);
          executeDraftEffects(
            applyDraftEvent({
              type: "workspace-draft-defaults",
              projects: msg.workspaces
                .filter((workspace) => workspaceAcceptsTasks(workspace.name))
                .flatMap((workspace) =>
                  workspace.projects.map(({ path }) => ({
                    project: { workspace: workspace.name, projectPath: path },
                    entryPoint: workspace.default_task_type || null,
                  })),
                ),
            }).effects,
          );
          break;
        }
        case "scan_status": {
          setScanState(msg.scanning ? "scanning" : "idle");
          break;
        }
        case "task_types_list":
        case "project_task_types_list": {
          const { workspace, project_path, entry_points, type_info } = msg;
          invalidatePanelCatalog(project_path || undefined);
          if (!workspace && !project_path && msg.type === "task_types_list") {
            executeDraftEffects(
              applyDraftEvent({
                type: "global-draft-defaults",
                entryPoint: msg.default_task_type,
              }).effects,
            );
          }
          executeDraftEffects(
            applyDraftEvent({
              type: "project-catalog",
              project: { workspace, projectPath: project_path },
              catalog: entry_points,
            }).effects,
          );
          setProjectTypeInfo((prev) => {
            const next = new Map(prev);
            next.set(createProjectKey(workspace, project_path), type_info);
            return next;
          });
          break;
        }
        case "agents_list": {
          invalidatePanelCatalog();
          executeDraftEffects(
            applyDraftEvent({
              type: "agents-list",
              agents: msg.agents,
            }).effects,
          );
          break;
        }
        case "task_created": {
          const tid = msg.tid;
          const workspace = msg.workspace;
          const projectPath = msg.project_path;
          const parentTid = msg.parent_tid || undefined;
          const relationType = msg.relation_type || undefined;

          const correlationId = msg.correlation_id;
          const editorId = correlationId
            ? correlationToEditorRef.current.get(correlationId)
            : undefined;
          const before = editorId
            ? getEditor(draftStore.state, editorId)
            : undefined;
          if (editorId && correlationId && before?.remote.kind === "creating") {
            if (
              before.project.workspace !== workspace ||
              before.project.projectPath !== projectPath
            ) {
              throw new Error(
                "Draft creation acknowledgement has wrong project",
              );
            }
            if (!msg.agent_name)
              throw new Error(
                "Draft creation acknowledgement requires a saved agent",
              );
            const desired = before.desired;
            const attachedProjectName =
              draftStore.state.newTaskByProject[
                createProjectKey(workspace, projectPath)
              ] === editorId
                ? currentDraftRouteProjectName(before.project, null)
                : null;
            const result = applyDraftEvent({
              type: "task-created",
              editorId,
              correlationId,
              tid,
              agent: msg.agent_name,
              successor:
                desired.kind === "none" ? undefined : mintCompositionId(),
            });
            expectedFocusRef.current.add(`0:${tid}`);
            if (desired.kind !== "none") {
              materializeDraftTask(
                tid,
                workspace,
                projectPath,
                parentTid,
                relationType,
                msg.agent_name,
                msg.action_refusals,
                composers.current.get(editorId)?.model.local ?? "",
                desired,
              );
            }
            const unbound = composers.current.get(editorId);
            if (unbound && desired.kind !== "none") {
              composers.current.set(tid, unbound);
            } else if (desired.kind !== "none") {
              ensureComposer(tid);
            }
            executeDraftEffects(result.effects);
            if (composers.current.has(tid))
              dispatchComposer(tid, {
                type: "bind",
                tid,
              });
            if (unbound) {
              composers.current.delete(editorId);
              clearTimeout(composerTimers.current.get(editorId));
              composerTimers.current.delete(editorId);
            }
            if (desired.kind !== "none" && attachedProjectName) {
              navigate(
                { workspace, project: attachedProjectName, tid: String(tid) },
                true,
              );
            }
            break;
          }

          // Non-draft task_created (unicast to this client for a task created
          // without a matching draft — e.g. from another code path).
          const settingsAttempt = settingsCreateRef.current;
          const settingsDraft =
            settingsAttempt && settingsAttempt.correlation === correlationId;
          const created = taskStateFromCreated(msg);
          const t = settingsDraft
            ? {
                ...created,
                entryPoint: configureEntryPoint,
                agentName: msg.agent_name,
              }
            : created;
          if (settingsDraft) {
            expectedFocusRef.current.add(`0:${tid}`);
            settingsCreateRef.current = null;
            setSettingsCreatePending(false);
          }
          bindTaskUuid(tid, t.uuid);
          commitTask(t.uuid, { ...t, composerSendBlock: "unavailable" });
          if (
            relationType === "fork" &&
            parentTid !== undefined &&
            expectedFocusRef.current.delete(`fork:${parentTid}`)
          ) {
            expectedFocusRef.current.add(`${parentTid}:${tid}`);
          }
          break;
        }
        case "tasks_list":
        case "tasks_resume": {
          const resume = msg.type === "tasks_resume";
          const complete = resume || msg.complete;
          const ingestStart = performance.now();
          const epoch = openConnectionEpochRef.current;
          if (!isCurrentOpenEpoch(epoch))
            throw new Error("Tasks list arrived outside an open connection");
          if (
            (!resume && typeof msg.complete !== "boolean") ||
            !Array.isArray(msg.tasks)
          )
            throw new Error(
              resume
                ? "Invalid tasks resume packet"
                : "Invalid tasks list packet",
            );

          const packetTids = new Set<number>();
          for (const rawEntry of msg.tasks as unknown[]) {
            if (typeof rawEntry !== "object" || rawEntry === null)
              throw new Error("Invalid tasks list entry");
            const entry = rawEntry as Partial<TaskCatalogRow>;
            const tid = entry.tid;
            const childCount = entry.child_count;
            if (
              typeof tid !== "number" ||
              !Number.isSafeInteger(tid) ||
              tid <= 0 ||
              typeof childCount !== "number" ||
              !Number.isSafeInteger(childCount) ||
              childCount < 0 ||
              (entry.alive !== undefined && typeof entry.alive !== "boolean") ||
              (entry.resumable !== undefined &&
                typeof entry.resumable !== "boolean") ||
              (entry.browse_only !== undefined &&
                typeof entry.browse_only !== "boolean") ||
              (entry.isProcessing !== undefined &&
                typeof entry.isProcessing !== "boolean")
            )
              throw new Error("Invalid tasks list entry");
            if (packetTids.has(tid))
              throw new Error("Tasks list contains a duplicate tid");
            packetTids.add(tid);
          }
          const receiving = catalogSync.phase === "receiving";
          if (resume) removeAbsentTasks(msg.deleted);
          else catalogSync.list(packetTids);

          const applied = applyCatalogRows(
            msg.tasks,
            msg.draft_images_seq,
            msg.history_tid,
          );
          const { updates, effects } = applied;
          let { firstInsert } = applied;
          if (resume) {
            // Recover only the socket-scoped parts of retained rows. Untouched
            // catalog-only rows keep their object and index identities.
            const recoverTids = new Set([
              ...stashedHistoryRef.current.keys(),
              ...projectedCatalog.keys(),
              ...hiddenDeleteTids,
              ...reconnectingComposers,
            ]);
            for (const tid of recoverTids) {
              if (packetTids.has(tid)) continue;
              const uuid = tidToUuid.get(tid);
              if (uuid === undefined) continue;
              const task = liveStates.get(uuid)!;
              let updated = task;
              const projected = projectedCatalog.get(tid);
              if (projected && !controlledOwnerByTidRef.current.has(tid)) {
                updated = { ...updated, ...projected };
                projectedCatalog.delete(tid);
              }
              const entry = ensureComposer(tid, updated);
              if (hiddenDeleteTids.has(tid))
                entry.model.base = serverComposer(updated);
              const model = reconnectingComposers.has(tid)
                ? dispatchComposer(
                    tid,
                    { type: "recover", snapshot: serverComposer(updated) },
                    false,
                  )
                : entry.model;
              const blocked = composerSendBlock(tid, model, true);
              const ordinary =
                !controlledOwnerByTidRef.current.has(tid) && model.local !== "";
              if (
                blocked !== updated.composerSendBlock ||
                ordinary !== updated.ordinaryDraftPresent
              )
                updated = {
                  ...updated,
                  composerSendBlock: blocked,
                  ordinaryDraftPresent: ordinary,
                };
              const stash = stashedHistoryRef.current.get(tid);
              if (stash) {
                updated = seedRetainedTask(updated, stash);
                updated = ensureHistory(updated, "") ?? updated;
              }
              const wasHidden = hiddenDeleteTids.delete(tid);
              if (updated !== task || wasHidden) {
                firstInsert = false;
                updates.set(uuid, updated);
              }
            }
          }
          commitTasks(updates, firstInsert, !complete && receiving);
          executeDraftEffects(effects);
          if (complete) {
            if (resume) {
              catalogSync.completeResume(msg);
            } else {
              removeAbsentTasks(catalogSync.staleListTids(tidToUuid.keys()));
              catalogSync.completeList(msg.catalog_epoch!, msg.catalog_rev!);
            }
            store.releaseIndexes();
            reconnectingComposers.clear();
            stashedHistoryRef.current.clear();
            tasksListEpochRef.current = epoch;
            setTasksListEpoch(epoch);
          }
          const kind = resume ? "tasks-resume" : "tasks-list";
          performance.measure(`cydo:${kind}:ingest`, { start: ingestStart });
          if (complete) performance.mark(`cydo:${kind}:complete`);
          break;
        }
        case "task_settings": {
          const task = findByTid(msg.tid);
          if (
            !task?.detailsLoaded ||
            task.agentName !== msg.agent_name ||
            task.taskType !== msg.task_type
          )
            break;
          const previous = taskSettingsRef.current.get(msg.tid);
          updateTaskSettings(msg.tid, {
            ...previous,
            defaults: {
              agentName: msg.agent_name,
              taskType: msg.task_type,
              values: msg.defaults,
            },
            typeChoice: { ...msg.task_types, taskType: msg.task_type },
            loadingIdentity: undefined,
            edit: previous
              ? observe(previous.edit, msg.overrides)
              : existingTaskSettings(
                  msg.overrides,
                  msg.agent_name,
                  msg.task_type,
                ),
          });
          break;
        }
        case "task_details": {
          const result = applyTaskSnapshotEntry(
            msg.tid,
            undefined,
            msg.details,
            0,
          );
          if (!result) break;
          commitTask(result.updated.uuid, result.updated);
          executeDraftEffects(result.effects);
          break;
        }
        case "task_catalog_updated":
        case "task_updated": {
          const details = msg.type === "task_updated" ? msg.details : undefined;
          const result = applyTaskSnapshotEntry(
            msg.task.tid,
            msg.task,
            details,
            msg.draft_images_seq,
          );
          if (!result) break;
          const { updated, effects } = result;
          commitTask(updated.uuid, updated);
          if (updated.ending) dispatchComposer(msg.task.tid, { type: "end" });
          executeDraftEffects(effects);
          if (updated.pendingSeals.length) requestTaskHistory(updated.tid!);
          break;
        }
        case "focus_hint": {
          const fromTid = msg.from_tid;
          const toTid = msg.to_tid;
          const expectedKey = `${fromTid}:${toTid}`;
          const expected = expectedFocusRef.current.delete(expectedKey);
          if (fromTid === 0 && expected) break;
          if (
            tombstoneTidToEditorRef.current.has(fromTid) ||
            tombstoneTidToEditorRef.current.has(toTid)
          )
            break;
          const target = findByTid(toTid);
          const currentId = getActiveTaskId();
          const currentTid = currentId !== null ? parseInt(currentId, 10) : NaN;
          const matches =
            fromTid === 0
              ? currentId === null || isNaN(currentTid)
              : currentId === String(fromTid);
          const sourceUuid = tidToUuid.get(fromTid);
          const mayLeaveSource =
            fromTid === 0 ||
            (sourceUuid !== undefined &&
              (expected || !paneRetention.isScrolledUp(sourceUuid)));
          if (matches && mayLeaveSource && target) {
            focusHintTargetRef.current = String(toTid);
            navigate(taskRoute(String(toTid), findByTid));
          }
          break;
        }
        case "task_reload": {
          const { tid } = msg;
          if (tombstoneTidToEditorRef.current.has(tid)) break;
          const t = findByTid(tid);
          if (!t) break;
          endUnsendDelivery(tid);
          const reset = applyTaskControl(t, msg);

          // Re-request history if this is the active task — the useEffect
          // won't re-fire because activeTaskId hasn't changed.
          let final = reset;
          if (String(tid) === getActiveTaskId()) {
            const workspace =
              t.status === "importable"
                ? (readBrowserRoute().workspace ?? "")
                : "";
            final = requestHistory(reset, "replace", workspace) ?? reset;
          }

          commitTask(t.uuid, final, "if-present");
          break;
        }
        case "task_history_resume":
        case "task_history_start": {
          const { tid } = msg;
          if (tombstoneTidToEditorRef.current.has(tid)) break;
          const t0 = findByTid(tid);
          if (!t0) break;
          const t = applyTaskControl(t0, msg);
          commitTask(t0.uuid, t, "if-present");
          if (stagesHistoryReplay(t)) dirty.add(t0.uuid);
          break;
        }
        case "task_history_end": {
          const { tid } = msg;
          if (tombstoneTidToEditorRef.current.has(tid)) break;
          const t0 = findByTid(tid);
          if (!t0) break;

          const t = applyTaskControl(t0, msg);
          const through = t.recoveredDrafts.at(-1)?.seq;
          if (through === undefined) {
            commitTask(t0.uuid, t, "if-present");
          } else {
            commitTask(
              t0.uuid,
              acknowledgeTaskRecoveredDrafts(t, through),
              "if-present",
            );
            for (const { text } of t.recoveredDrafts)
              dispatchComposer(tid, { type: "prepend", text });
          }
          break;
        }
        case "task_prompts":
          receivedTaskPrompts.current = true;
          setTaskPrompts((previous) => ({ ...previous, [msg.tid]: msg }));
          break;
        case "title_update": {
          const { tid, title } = msg;
          const projected = projectedCatalog.get(tid);
          if (projected) projected.title = title || undefined;
          const t = findByTid(tid);
          if (t) {
            const updated = applyTaskControl(t, msg);
            commitTask(t.uuid, updated, "if-present");
          }
          const owner = controlledOwnerByTidRef.current.get(tid);
          if (owner)
            executeDraftEffects(
              applyDraftEvent({
                type: "task-observed",
                editorId: owner.editorId,
                observation: { tid, title },
              }).effects,
            );
          break;
        }
        case "task_status_file": {
          const { tid } = msg;
          const t = findByTid(tid);
          if (!t) break;
          const updated = applyTaskControl(t, msg);
          commitTask(t.uuid, updated, "if-present");
          break;
        }
        case "task_deleted": {
          const { tid } = msg;
          if (catalogSync.checkpoint && !catalogSync.isConfirmed(tid)) break;
          const task = findByTid(tid);
          if (task?.historyRequests.length)
            deletedHistoryRequestsRef.current.set(tid, {
              outstanding: task.historyRequests.length,
              started: task.historyReplyStarted,
            });
          const editorId =
            controlledOwnerByTidRef.current.get(tid)?.editorId ??
            tombstoneTidToEditorRef.current.get(tid);
          const deletedSlot = editorId
            ? getEditor(draftStore.state, editorId)
            : null;
          const deletedProject = deletedSlot?.project ?? null;
          const wasDeleting = deletedSlot?.remote.kind === "deleting";
          const result = editorId
            ? applyDraftEvent({ type: "task-deleted", editorId, tid })
            : null;
          unsendRequestsRef.current.delete(tid);
          draftImageUploads?.forgetTask(tid);
          composers.current.delete(tid);
          interruptedPromptEditsRef.current.delete(tid);
          if (taskSettingsRef.current.has(tid))
            updateTaskSettings(tid, undefined);
          removeTaskIdentity(tid);
          if (result) executeDraftEffects(result.effects);
          if (deletedProject && !wasDeleting) {
            returnFromDeletedDraft(deletedProject, tid);
          }
          break;
        }
        case "task_state": {
          const { tid } = msg;
          // These fields replace two unsequenced task events, in this order.
          const statusEffects =
            msg.session_status === null ? [] : observeTaskMessage(tid);
          const task = findByTid(tid);
          if (task)
            commitObservedPromptEdits(
              tid,
              applyTaskControl(task, msg),
              promptFields,
              "if-present",
            );
          executeDraftEffects(statusEffects);
          if (msg.turn_working_ts !== null)
            executeDraftEffects(observeTaskMessage(tid));
          break;
        }
        case "task_disk_usage": {
          const task = findByTid(msg.tid);
          if (!task) break;
          const updated = applyTaskControl(task, msg);
          if (updated === task) break;
          commitTask(task.uuid, updated, "if-present");
          if (task.diskUsage?.queued) requestDiskUsage(msg.tid);
          break;
        }
        case "task_mcp_status":
        case "history_operations": {
          const { tid } = msg;
          const t = findByTid(tid);
          if (!t) break;
          const updated = applyTaskControl(t, msg);
          commitTask(t.uuid, updated, "if-present");
          break;
        }
        case "undo_preview": {
          const t = findByTid(msg.tid);
          if (!t) break;
          const updated = applyTaskControl(t, msg);
          if (updated !== t) commitTask(t.uuid, updated, "if-present");
          break;
        }
        case "undo_result": {
          const { tid, output, files_skipped } = msg;
          const t = findByTid(tid);
          if (!t) break;
          const updated = applyTaskControl(t, msg);
          if (updated !== t) commitTask(t.uuid, updated);
          if (output || files_skipped) {
            const { uuid } = t;
            const epoch = openConnectionEpochRef.current;
            setTimeout(() => {
              if (!isCurrentOpenEpoch(epoch)) return;
              const cur = liveStates.get(uuid);
              if (!cur) return;
              const cleared = { ...cur, undoResult: null };
              commitTask(uuid, cleared);
            }, 8000);
          }
          break;
        }
        case "draft_images_updated": {
          const task = findByTid(msg.tid);
          if (!task || hiddenDeleteTids.has(msg.tid)) break;
          commitTask(task.uuid, applyTaskControl(task, msg), "if-present");
          dispatchComposer(msg.tid, {
            type: "images",
            ids: msg.draft_images.images.map(({ id }) => id),
          });
          break;
        }
        case "ask_user_question":
        case "permission_prompt": {
          const task = findByTid(msg.tid);
          if (!task) break;
          commitObservedPromptEdits(
            msg.tid,
            applyTaskControl(task, msg),
            [
              msg.type === "ask_user_question"
                ? "pendingAskUser"
                : "pendingPermission",
            ],
            "always",
          );
          break;
        }
        case "agent_dialog": {
          const task = findByTid(msg.tid);
          if (!task) break;
          commitObservedPromptEdits(
            msg.tid,
            applyTaskControl(task, msg),
            ["pendingAgentDialog"],
            "always",
          );
          break;
        }
        case "agent_dialog_draft_updated":
        case "ask_user_draft_updated":
        case "permission_draft_updated":
        case "permission_prompt_timeout_cancelled": {
          const t = findByTid(msg.tid);
          if (!t) break;
          const updated = applyTaskControl(t, msg);
          if (updated !== t) commitTask(t.uuid, updated);
          break;
        }
        case "server_status": {
          setAuthEnabled(msg.auth_enabled);
          setDevMode(msg.dev_mode);
          historyConfigRef.current = msg.ui.history;
          setUi(msg.ui);
          setCustomCss(msg.custom_css);
          heicConversionRef.current = msg.heic_conversion;
          setHeicConversion(msg.heic_conversion);
          const localBuildId = readLocalBuildId();
          const serverBuildId = msg.build_id;
          if (
            serverBuildId.length > 0 &&
            localBuildId.length > 0 &&
            serverBuildId !== localBuildId
          ) {
            setLocalNotices((prev) => ({
              ...prev,
              frontend_update: {
                level: "info",
                description: "This page is running an outdated CyDo UI.",
                impact: "Reload to load the current frontend.",
                action: "Reload",
                action_kind: "reload",
              },
            }));
          } else {
            setLocalNotices((prev) => {
              if (!("frontend_update" in prev)) return prev;
              const { frontend_update: _, ...rest } = prev;
              return rest;
            });
          }
          break;
        }
        case "notices_list": {
          setNotices(msg.notices);
          if (!initialNoticeLoadRef.current) {
            const newIds = Object.keys(msg.notices).filter(
              (id) => !prevNoticeIdsRef.current.has(id),
            );
            for (const id of newIds) {
              const notice = msg.notices[id]!;
              addToastRef.current(
                notice.level === "alert" ? "error" : notice.level,
                notice.description,
              );
            }
          }
          prevNoticeIdsRef.current = new Set(Object.keys(msg.notices));
          initialNoticeLoadRef.current = false;
          break;
        }
        case "agent_usage": {
          setAgentUsage((prev) => applyAgentUsage(prev, msg));
          break;
        }
        case "error": {
          const { message, tid, operation, correlation_id } = msg;
          if (operation === "undo_preview") {
            const task = findByTid(tid);
            if (
              task?.undoPending?.kind !== "requesting" ||
              task.undoPending.requestId !== correlation_id
            )
              break;
            commitTask(task.uuid, { ...task, undoPending: null }, "if-present");
          } else if (operation === "undo") {
            const task = findByTid(tid);
            if (
              task?.undoPending?.kind === "applying" &&
              task.undoPending.requestId === correlation_id
            )
              commitTask(
                task.uuid,
                { ...task, undoPending: null },
                "if-present",
              );
          } else if (operation === "unsend_message" && correlation_id) {
            settleUnsend(tid, correlation_id);
          } else if (operation === "request_history") {
            const task = findByTid(tid);
            if (task)
              commitTask(
                task.uuid,
                settleHistoryRequestError(task),
                "if-present",
              );
          }
          showServerError(message, tid);
          break;
        }
      }
    },
    [
      applyDraftEvent,
      observeTaskMessage,
      bindTaskUuid,
      paneRetention,
      currentDraftRouteProjectName,
      navigate,
      rememberRouteProject,
      returnFromDeletedDraft,
      taskRoute,
      executeDraftEffects,
      ensureComposer,
      dispatchComposer,
      publishComposerReadiness,
      requestTaskHistory,
      materializeDraftTask,
      draftStore,
      removeTaskIdentity,
      removeAbsentTasks,
      catalogSync,
      projectedCatalog,
      hiddenDeleteTids,
      reconnectingComposers,
      composerSendBlock,
      endUnsendDelivery,
      settleUnsend,
      draftImageUploads,
      updateTaskSettings,
      invalidatePanelCatalog,
      applyTaskSnapshotEntry,
      applyCatalogRows,
      registerHistoryRequest,
      ensureHistory,
      requestHistory,
      ordinaryDraftStore,
      saveDraft,
      showServerError,
      isCurrentOpenEpoch,
      commitTask,
      commitTasks,
      store,
      commitObservedPromptEdits,
      requestDiskUsage,
    ],
  );

  useEffect(() => {
    const localBuildId = readLocalBuildId();
    const legacyOutboxKey = "cydo.outbox.v1";
    if (localStorage.getItem(legacyOutboxKey) !== null) {
      console.warn("Discarding the legacy browser message queue.");
      localStorage.removeItem(legacyOutboxKey);
      localStorage.removeItem("cydo.outbox.accepted-draft-images.v1");
    }
    let disposed = false;
    // The cache offered by the first connection, until that connection ends.
    let cached:
      | { manifest: LiveManifest; read: Promise<CatalogRead> }
      | undefined;
    // The key of the cache this tab read, kept after that offer is dropped.
    let readKeyId: string | undefined;
    let database: IDBDatabase | undefined;
    let writer: CatalogWriter | undefined;
    let catalogKeyId: string | undefined;
    let warm: WarmLoad<BufferedMsg> | undefined;
    let heldSince: number | undefined;
    // Whether the replay that the last tasks_resume pushed is outstanding.
    let pushedReplay: (() => boolean) | undefined;
    const conn = new Connection(
      localBuildId,
      (tid) => !stashedHistoryRef.current.has(tid),
      () =>
        catalogSync.offer ??
        (cached && {
          epoch: cached.manifest.epoch,
          rev: cached.manifest.rev,
          keyId: cached.manifest.keyId,
        }),
    );
    const invalidateCatalogBase = () => {
      catalogSync.invalidate();
      writer?.stop();
    };
    conn.onFrameFailure = invalidateCatalogBase;
    connRef.current = conn;

    // Buffer incoming messages and flush on rAF so that hundreds of replay
    // messages are processed in a single render pass instead of one-per-message.
    type BufferedPayload =
      | {
          kind: "task";
          tid: number;
          msg: AgnosticEvent;
          seq?: number;
          ts?: number;
          refs?: HistoryReferences;
          cursor?: number;
        }
      | {
          kind: "unconfirmed";
          tid: number;
          msg: AgnosticEvent;
          browserNonce?: string;
          nativeUuid?: string;
          agentAcked?: boolean;
          seq?: number;
          correlationId?: string;
          base?: number | null;
        }
      | {
          kind: "draftUpdated";
          msg: DraftUpdatedMessage;
        }
      | {
          kind: "control";
          msg: Exclude<ControlMessage, DraftUpdatedMessage>;
          // The resume as received, when msg was folded with the cache.
          received?: TasksResumeMessage;
        }
      | { kind: "cache"; rows: Map<number, TaskCatalogRow> }
      | { kind: "roots"; roots: CachedRoots; load: WarmLoad<BufferedMsg> }
      // What a resume that arrived before the cache is decoded shows at once.
      | { kind: "early"; msg: TasksResumeMessage };
    type BufferedMsg = BufferedPayload & { epoch: number };
    let buffer: BufferedMsg[] = [];
    let flushId: number | null = null;
    let flushTimerId: ReturnType<typeof setTimeout> | null = null;

    const detachUnretained = (tids: Iterable<number>) => {
      const retained = retainedHistoryRef.current;
      if (!retained) return;
      const channel = historyChannelRef.current;
      for (const tid of tids) {
        if (!channel.subscribed(tid)) continue;
        const task = findByTid(tid);
        if (
          task &&
          !retained.has(tid) &&
          String(tid) !== activeTaskIdRef.current &&
          String(tid) !== getActiveTaskId() &&
          !channel.inFlight(tid) &&
          // task_updated can request history while an outbox seal is pending.
          !task.pendingSeals.length &&
          !Array.from(unsendRequestsRef.current.get(tid)?.values() ?? []).some(
            (request) => request.pending,
          )
        ) {
          conn.unsubscribeHistory(tid);
          channel.detach(tid);
          commitTask(task.uuid, detachTaskHistory(task), "if-present");
        }
      }
    };

    // Returns what to process now instead of `item` during a warm load, or
    // undefined to process `item` itself.
    const routeWarmLoad = (
      load: WarmLoad<BufferedMsg>,
      item: BufferedMsg,
    ): BufferedMsg[] | undefined => {
      const { epoch } = item;
      const finish = ({ complete, resume }: WarmResult): BufferedMsg[] => {
        warm = undefined;
        if (heldSince !== undefined)
          performance.measure("cydo:catalog-cache:held", { start: heldSince });
        const { manifest } = cached!;
        writer!.restore(manifest.epoch, manifest.rev);
        setLoadingOtherTasks(false);
        return [
          { kind: "control", msg: complete, received: resume, epoch },
          ...load.held,
        ];
      };
      if (item.kind === "cache") return finish(load.cached(item.rows));
      if (item.kind === "roots") {
        const early = load.cachedRoots(item.roots);
        return early ? [{ kind: "early", msg: early, epoch }] : [];
      }
      if (item.kind === "control") {
        const { msg } = item;
        if (msg.type === "tasks_resume") {
          const early = load.resumed(msg, conn.focusTid);
          decodeGateRef.current?.resumed(
            !conn.focusTid
              ? () => !load.rootsShown
              : msg.history_tid === undefined
                ? null
                : pushedReplay!,
          );
          return [{ kind: "early", msg: early, epoch }];
        }
        // A refused offer: the snapshot is not decoded and nothing from the
        // cache is shown.
        if (msg.type === "tasks_list") {
          warm = undefined;
          return [...load.held, item];
        }
        if (!isHeldDuringWarmLoad(msg)) return;
      } else if (item.kind !== "draftUpdated") return;
      if (!load.held.length) heldSince = performance.now();
      load.held.push(item);
      return [];
    };

    const applyBufferedFrames = () => {
      flushId = null;
      if (flushTimerId !== null) {
        clearTimeout(flushTimerId);
        flushTimerId = null;
      }
      let batch = buffer;
      buffer = [];
      const dirty = new Set<string>();
      const historyTids = new Set<number>();
      let confirmed = false;
      for (let index = 0; index < batch.length; index++) {
        const item = batch[index]!;
        if (!isCurrentOpenEpoch(item.epoch)) continue;
        // The roots of a refused offer can be queued behind its full list.
        if (item.kind === "roots" && warm !== item.load) continue;
        if (warm) {
          const released = routeWarmLoad(warm, item);
          if (released) {
            // One by one: a warm load can release more items than a call
            // takes arguments.
            batch = batch
              .slice(0, index)
              .concat(released, batch.slice(index + 1));
            index--;
            continue;
          }
        }
        if ("tid" in item && deletedHistoryRequestsRef.current.has(item.tid))
          continue;
        if (item.kind === "early") {
          const { msg } = item;
          const { updates, effects, firstInsert } = applyCatalogRows(
            msg.tasks,
            msg.draft_images_seq,
            msg.history_tid,
          );
          commitTasks(updates, firstInsert, false);
          executeDraftEffectsRef.current(effects);
          for (const { tid } of msg.tasks) {
            historyTids.add(tid);
            catalogSync.confirm(tid);
          }
          setLoadingOtherTasks(true);
        } else if (item.kind === "cache" || item.kind === "roots") {
          throw new Error("Cached catalog outside a warm load");
        } else if (item.kind === "draftUpdated" || item.kind === "control") {
          const { msg } = item;
          const receiving = catalogSync.phase === "receiving";
          const catalogTid = receiving ? liveCatalogTid(msg) : undefined;
          const previousTask =
            catalogTid === undefined ? undefined : findByTid(catalogTid);
          // A refused composer write can restore a local draft or its title.
          const writeTid =
            receiving && msg.type === "task_write_result" ? msg.tid : undefined;
          const previousRow =
            writeTid === undefined
              ? undefined
              : store.projectTid(writeTid, sidebarRow);
          if (msg.type === "draft_updated") handleDraftUpdatedMessage(msg);
          else handleControlMessage(dirty, msg);
          catalogSync.applied(msg);
          if (catalogSync.phase === "complete" && catalogSync.offer)
            writer?.applied(
              item.kind === "control" && item.received ? item.received : msg,
            );
          if (
            (catalogTid !== undefined &&
              previousTask !== findByTid(catalogTid)) ||
            (writeTid !== undefined &&
              previousRow !== store.projectTid(writeTid, sidebarRow))
          )
            store.releaseIndexes();
          if (msg.type === "draft_updated") historyTids.add(msg.tid);
          else if ("tid" in msg && msg.tid >= 0) historyTids.add(msg.tid);
          if (msg.type === "tasks_list" || msg.type === "tasks_resume") {
            for (const entry of msg.tasks) {
              historyTids.add(entry.tid);
              confirmed = catalogSync.confirm(entry.tid) || confirmed;
            }
          } else if (
            msg.type === "task_updated" ||
            msg.type === "task_catalog_updated"
          ) {
            historyTids.add(msg.task.tid);
            confirmed = catalogSync.confirm(msg.task.tid) || confirmed;
          } else if (msg.type === "task_created") {
            confirmed = catalogSync.confirm(msg.tid) || confirmed;
          }
        } else if (item.kind === "unconfirmed")
          handleUnconfirmedUserMessage(
            dirty,
            item.tid,
            item.msg,
            item.browserNonce,
            item.nativeUuid,
            item.agentAcked,
            item.seq,
            item.correlationId,
            item.base,
          );
        else {
          if (tombstoneTidToEditorRef.current.has(item.tid)) continue;
          handleTaskMessage(
            dirty,
            item.tid,
            item.msg,
            item.seq,
            item.ts,
            item.refs,
            item.cursor,
          );
          if (item.msg.type === "user_message/consumed")
            historyTids.add(item.tid);
        }
      }
      for (const tid of historyTids) {
        if (tombstoneTidToEditorRef.current.has(tid)) continue;
        const task = findByTid(tid);
        if (
          task &&
          historyChannelRef.current.inFlight(tid) !==
            task.historyRequests.length
        )
          throw new Error(`History request count differs for task ${tid}`);
      }
      if (confirmed && catalogSync.checkpoint)
        setCatalogConfirmation((version) => version + 1);
      publishDirtyTasks(dirty);
      detachUnretained(historyTids);
      decodeGateRef.current?.check();
    };

    const flush = () => {
      try {
        applyBufferedFrames();
      } catch (error) {
        invalidateCatalogBase();
        throw error;
      }
    };

    // Batch via rAF when visible for render-aligned updates. When hidden,
    // flush synchronously — there's no rendering benefit to batching, and
    // browsers throttle timers / pause rAF in background tabs.
    const cancelPendingFlush = () => {
      if (flushId !== null) {
        cancelAnimationFrame(flushId);
        flushId = null;
      }
      if (flushTimerId !== null) {
        clearTimeout(flushTimerId);
        flushTimerId = null;
      }
    };

    reconcileHistoryRef.current = () => {
      cancelPendingFlush();
      flush();
      detachUnretained(historyChannelRef.current.tids());
    };

    const scheduleFlush = () => {
      if (document.hidden) {
        cancelPendingFlush();
        flush();
        return;
      }
      if (flushId !== null) return;
      flushId = requestAnimationFrame(flush);
      // Fallback: if rAF is deprioritized (e.g. headless Chromium with no
      // interaction), flush after 50ms so tests don't time out.
      flushTimerId = setTimeout(() => {
        if (flushId !== null) {
          cancelAnimationFrame(flushId);
          flushId = null;
          flush();
        }
      }, 50);
    };

    // If the tab becomes hidden while a rAF is pending, it will never fire.
    // Flush immediately so notifications can still trigger.
    const onVisibilityChange = () => {
      if (!document.hidden) return;
      if (buffer.length > 0) {
        cancelPendingFlush();
        flush();
      }
      decodeGateRef.current?.check();
      writer?.flush();
    };
    document.addEventListener("visibilitychange", onVisibilityChange);

    const flushPendingDraftSaves = (trigger: DraftSaveTrigger) => {
      for (const key of composers.current.keys()) {
        if (composerTimers.current.has(key) || typeof key !== "number")
          dispatchComposer(key, { type: "flush", trigger });
      }
    };
    const onPageHide = () => {
      flushPendingDraftSaves("controlled_pagehide");
    };
    window.addEventListener("pagehide", onPageHide);

    const cancelDraftTimers = () => {
      for (const runtime of createRuntimeRef.current.values())
        clearTimeout(runtime.handle);
      for (const timer of composerTimers.current.values()) clearTimeout(timer);
      createRuntimeRef.current.clear();
      composerTimers.current.clear();
    };

    conn.onSessionEnded = () => {
      cancelPendingFlush();
      buffer = [];
      openConnectionEpochRef.current = null;
      warm = undefined;
      cached = undefined;
      setLoadingOtherTasks(false);
      writer?.endSession();
      // The session can end before this page was sent its key, and the cache it
      // read can be sealed for another one.
      if (database)
        void purgeCatalog(database, [catalogKeyId, readKeyId]).catch(
          (error: unknown) => {
            console.warn("Failed to purge the catalog cache", error);
          },
        );
      catalogSync.clear();
      projectedCatalog.clear();
      hiddenDeleteTids.clear();
      reconnectingComposers.clear();
      store.releaseIndexes();
      clearTasks();
      tidToUuid.clear();
      setSignedOut(true);
    };

    conn.onWaitChange = setConnectionWait;

    conn.onProtocolMismatch = (serverBuildId) => {
      const action = classifyProtocolMismatch(
        localBuildId,
        serverBuildId,
        readReloadAttempt(),
      );
      switch (action) {
        case "reload":
          recordReloadAttempt({ from: localBuildId, to: serverBuildId! });
          location.reload();
          break;
        case "stale_server":
          setLocalNotices((prev) => ({
            ...prev,
            protocol_mismatch: {
              level: "alert",
              description:
                "The running CyDo server does not match this UI's protocol.",
              impact:
                "Sending is paused and unsent messages are kept. Restart the server, or rebuild the frontend.",
            },
          }));
          break;
        case "reload_failed":
          setLocalNotices((prev) => ({
            ...prev,
            protocol_mismatch: {
              level: "alert",
              description:
                "Reloading did not load a UI that matches the CyDo server's protocol.",
              impact: "Sending is paused and unsent messages are kept.",
              action: "Reload",
              action_kind: "reload",
            },
          }));
          break;
      }
    };

    // An acknowledgement that was received still applies when its frame is
    // dropped with the connection, or the write would be made again. The epoch
    // is closed by now, so applying one writes nothing.
    const applyAcknowledgements = (dropped: readonly BufferedMsg[]) => {
      for (const item of dropped) {
        if (item.kind === "draftUpdated") {
          const { msg } = item;
          const op = composers.current.get(msg.tid)?.model.op;
          if (op && msg.correlation_id === op.correlation)
            handleDraftUpdatedMessage(msg);
        } else if (item.kind === "control") {
          const { msg } = item;
          if (
            (msg.type === "task_write_result" &&
              (writeOwnersRef.current.has(msg.correlation_id) ||
                correlationToEditorRef.current.has(msg.correlation_id) ||
                settingsCreateRef.current?.correlation ===
                  msg.correlation_id)) ||
            (msg.type === "task_created" &&
              (correlationToEditorRef.current.has(msg.correlation_id) ||
                settingsCreateRef.current?.correlation === msg.correlation_id))
          )
            handleControlMessage(new Set(), msg);
        }
      }
    };

    conn.onStatusChange = (status) => {
      setConnectionStatus(status);
      if (status === "disconnected") {
        const disconnectStart = performance.now();
        // Held frames go with the socket, like buffered ones.
        const dropped = [...(warm?.held ?? []), ...buffer];
        warm = undefined;
        cached = undefined;
        setLoadingOtherTasks(false);
        connectionEpochRef.current++;
        openConnectionEpochRef.current = null;
        cancelPendingFlush();
        applyAcknowledgements(dropped);
        deletedHistoryRequestsRef.current.clear();
        for (const tid of unsendRequestsRef.current.keys())
          endUnsendDelivery(tid);
        for (const owner of writeOwnersRef.current.values()) {
          if (findByTid(owner.tid)?.composerSendBlock)
            reconnectingComposers.add(owner.tid);
          if (owner.kind === "mcp" || owner.kind === "disk_cleanup")
            owner.onResult("Connection closed");
          if (owner.kind === "prompt-answer") owner.onSettled();
        }
        writeOwnersRef.current.clear();
        for (const task of liveStates.values()) {
          if (task.diskUsage?.pending)
            commitTask(
              task.uuid,
              {
                ...task,
                diskUsage: {
                  ...task.diskUsage,
                  pending: false,
                  queued: false,
                  error: "Connection closed",
                },
              },
              "if-present",
            );
        }
        setPendingSendNow(new Set());
        setPendingTitleSaves(new Set());
        taskSettingsRef.current = new Map();
        setTaskSettings(taskSettingsRef.current);
        setWorkspacesReceived(false);
        historyConfigRef.current = undefined;
        for (const [projectKey, editorId] of Object.entries(
          draftStore.state.newTaskByProject,
        )) {
          const entry = composers.current.get(editorId);
          if (entry?.model.local)
            disconnectedWelcome.current.set(projectKey, entry);
        }
        for (const [key, { model }] of composers.current) {
          if (typeof key !== "number") {
            composers.current.delete(key);
          } else if (model.op) {
            dispatchComposer(key, { type: "disconnect" }, false);
          } else if (
            !composerIsClean(model) ||
            (!catalogSync.checkpoint && model.local !== "")
          ) {
            reconnectingComposers.add(key);
          } else if (!catalogSync.checkpoint) {
            composers.current.delete(key);
          }
        }
        const retainCatalog = catalogSync.checkpoint !== undefined;
        const updates = new Map<string, TaskState>();
        for (const task of liveStates.values()) {
          if (task.tid !== null) {
            const tid = task.tid;
            const stash = stashOf(task);
            if (stash) stashedHistoryRef.current.set(tid, stash);
            const interrupted = interruptPromptEdits(
              task,
              interruptedPromptEditsRef.current.get(tid),
            );
            if (interrupted)
              interruptedPromptEditsRef.current.set(tid, interrupted);
            else interruptedPromptEditsRef.current.delete(tid);
            const model = retainCatalog
              ? composers.current.get(tid)?.model
              : undefined;
            if (model && !composerMatchesTask(model.base, task))
              reconnectingComposers.add(tid);
          }
          if (retainCatalog) {
            const row = catalogOnlyState(task);
            const saved =
              projectedCatalog.size && task.tid !== null
                ? projectedCatalog.get(task.tid)
                : undefined;
            if (saved) updates.set(row.uuid, { ...row, ...saved });
            else if (row !== task) updates.set(row.uuid, row);
          }
        }
        // Buffered and held frames are dropped with the closed epoch, but their
        // stash invalidations still apply because the reconnect stash crosses
        // epochs.
        for (const item of dropped) {
          if (item.kind !== "control") continue;
          const tid = stashInvalidatedBy(item.msg);
          if (tid !== undefined) stashedHistoryRef.current.delete(tid);
        }
        buffer = [];
        if (retainCatalog) {
          commitTasks(updates, false, false, "if-present");
        } else {
          clearTasks();
          tidToUuid.clear();
          projectedCatalog.clear();
          hiddenDeleteTids.clear();
          workspacesRef.current = [];
          setWorkspaces([]);
        }
        store.releaseIndexes();
        ordinaryDraftStore.clear();
        historyChannelRef.current = new HistoryChannel();
        tasksListEpochRef.current = null;
        catalogSync.resetConnection();
        cancelDraftTimers();
        composerResetEpochRef.current++;
        applyDraftEvent({ type: "connection-reset" });
        expectedFocusRef.current.clear();
        settingsCreateRef.current = null;
        setSettingsCreatePending(false);
        setSettingsCreateError(null);
        routeProjectCacheRef.current = null;
        requestedProjectTypesRef.current.clear();
        receivedTaskPrompts.current = false;
        setTaskPrompts({});
        setProjectTypeInfo(new Map());
        setTasksListEpoch(null);
        setAgentUsage({});
        performance.measure("cydo:catalog-disconnect", {
          start: disconnectStart,
        });
      } else {
        clearReloadAttempt();
        setLocalNotices((prev) => {
          if (!("protocol_mismatch" in prev)) return prev;
          const { protocol_mismatch: _, ...rest } = prev;
          return rest;
        });
        historyChannelRef.current = new HistoryChannel();
        openConnectionEpochRef.current = connectionEpochRef.current;
        catalogSync.resetConnection();
        writer?.beginConnection();
        warm = cached ? new WarmLoad() : undefined;
        heldSince = undefined;
        decodeGateRef.current = warm
          ? new DecodeGate(
              conn.focusTid,
              () => parseTaskId(getActiveTaskId()) ?? 0,
            )
          : undefined;
        initialNoticeLoadRef.current = true;
      }
    };

    const enqueue = (item: BufferedPayload, settleOutbox = false) => {
      const epoch = openConnectionEpochRef.current;
      if (!isCurrentOpenEpoch(epoch)) return;
      buffer.push({ ...item, epoch });
      if (settleOutbox) {
        // Preserve wire order, including task snapshots and diagnostics ahead
        // of the receipt, without leaving it in a batch a disconnect can drop.
        cancelPendingFlush();
        flush();
      } else scheduleFlush();
    };

    conn.onTaskMessage = (tid, msg, seq, ts, refs, cursor) => {
      if (historyChannelRef.current.detached(tid)) return;
      enqueue({ kind: "task", tid, msg, seq, ts, refs, cursor });
    };
    conn.onUnconfirmedUserMessage = (
      tid,
      msg,
      browserNonce,
      nativeUuid,
      agentAcked,
      seq,
      correlationId,
      base,
    ) => {
      if (historyChannelRef.current.detached(tid)) return;
      enqueue({
        kind: "unconfirmed",
        tid,
        msg,
        browserNonce,
        nativeUuid,
        agentAcked,
        seq,
        correlationId,
        base,
      });
    };
    conn.onControlMessage = (msg) => {
      if (!isCurrentOpenEpoch(openConnectionEpochRef.current)) return;
      if (
        (msg.type === "tasks_list" || msg.type === "tasks_resume") &&
        msg.history_tid !== undefined
      )
        pushedReplay = historyChannelRef.current.expect(
          msg.history_tid,
          "",
          getActiveTaskId() === String(msg.history_tid),
        );
      historyChannelRef.current.receive(msg);
      if (historyChannelRef.current.drops(msg)) return;
      if (msg.type === "draft_updated") {
        enqueue({ kind: "draftUpdated", msg });
        return;
      }
      enqueue(
        { kind: "control", msg },
        msg.type === "task_write_result" || msg.type === "draft_images_updated",
      );
    };
    conn.onClientError = (message) => {
      addToastRef.current("error", message);
    };
    conn.onBootstrapFrame = (frame) => {
      writer?.collect(frame);
    };
    const setPurgeTarget = (db: IDBDatabase, keyId?: string) => {
      setLogoutPurgeTarget({
        db,
        keyId,
        stopWriting: () => {
          writer!.endSession();
        },
      });
    };
    conn.onCatalogKey = (message) => {
      catalogKeyId = message.key_id;
      const key = importCatalogKey(message.key);
      writer?.setKey(message.key_id, key);
      if (database) setPurgeTarget(database, message.key_id);
      // A foreign key ID is refused, and the cache is dropped unread.
      const load = warm;
      if (!load || cached!.manifest.keyId !== message.key_id) return;
      const { read } = cached!;
      const db = database!;
      let decodeStart = 0;
      const gate = decodeGateRef.current!;
      void Promise.all([read, key])
        .then(async ([records, cryptoKey]) => {
          // Nothing is decrypted for a connection or session that ended.
          if (warm !== load) return;
          if (!conn.focusTid) {
            const rootsStart = performance.now();
            const roots = await decodeRoots(cryptoKey, records);
            performance.measure("cydo:catalog-cache:roots", {
              start: rootsStart,
            });
            if (warm !== load) return;
            enqueue({ kind: "roots", roots, load });
          }
          await gate.open;
          if (warm !== load) return;
          decodeStart = performance.now();
          return decodeCatalog(cryptoKey, records);
        })
        .then(
          (rows) => {
            if (!rows) return;
            performance.measure("cydo:catalog-cache:decode", {
              start: decodeStart,
            });
            if (warm === load) enqueue({ kind: "cache", rows });
          },
          async (error: unknown) => {
            // A refused offer brings a full list, so the failure is moot.
            await load.accepted;
            if (warm !== load) return;
            console.warn("Discarding an unreadable catalog cache", error);
            // A read that failed leaves nothing to identify the cache by.
            await read
              .then((records) => discardCatalog(db, records))
              .catch((failure: unknown) => {
                console.warn("Failed to discard the catalog cache", failure);
              });
            // The server may already have resumed from this cache.
            if (warm === load) conn.restart();
          },
        );
    };

    // The first connection waits for the cache's manifest, which holds the
    // base to offer. The same transaction goes on reading the payload.
    if (typeof indexedDB === "undefined") conn.connect();
    else {
      conn.awaitSavedCatalog();
      const readStart = performance.now();
      void openCatalogDatabase().then((db) => {
        if (disposed) return;
        if (!db) {
          conn.connect();
          return;
        }
        database = db;
        writer = new CatalogWriter(db);
        setPurgeTarget(db);
        let dialed = false;
        const dial = () => {
          if (disposed || dialed) return;
          dialed = true;
          conn.connect();
        };
        const read: Promise<CatalogRead> = readCatalog(db, (manifest) => {
          if (manifest) {
            cached = { manifest, read };
            readKeyId = manifest.keyId;
          }
          dial();
        });
        read.then(
          () => {
            performance.measure("cydo:catalog-cache:read", {
              start: readStart,
            });
          },
          (error: unknown) => {
            console.warn("Failed to read the catalog cache", error);
            dial();
          },
        );
      });
    }
    return () => {
      disposed = true;
      writer?.endSession();
      reconcileHistoryRef.current = undefined;
      cancelPendingFlush();
      document.removeEventListener("visibilitychange", onVisibilityChange);
      if (typeof window !== "undefined")
        window.removeEventListener("pagehide", onPageHide);
      flushPendingDraftSaves("controlled_teardown");
      cancelDraftTimers();
      if (controlledImageStore) resetControlledImageStore(controlledImageStore);
      draftImageUploads?.dispose();
      stashedHistoryRef.current.clear();
      catalogSync.clear();
      projectedCatalog.clear();
      hiddenDeleteTids.clear();
      reconnectingComposers.clear();
      clearTasks();
      ordinaryDraftStore.clear();
      tidToUuid.clear();
      conn.disconnect();
    };
  }, [
    catalogSync,
    projectedCatalog,
    hiddenDeleteTids,
    reconnectingComposers,
    clearTasks,
    commitTasks,
    endUnsendDelivery,
    controlledImageStore,
    draftImageUploads,
    dispatchComposer,
    handleTaskMessage,
    handleDraftUpdatedMessage,
    handleControlMessage,
    handleUnconfirmedUserMessage,
    applyCatalogRows,
    isCurrentOpenEpoch,
    publishDirtyTasks,
    ordinaryDraftStore,
    store,
  ]);

  const activeTid = parseTaskId(activeTaskId);
  const routeDraftProject = useMemo(
    () => resolveRouteProject(parsed),
    [parsed, renderedConnectionEpoch, resolveRouteProject, workspaces],
  );

  const selectedTid = activeTid;
  const draftProjectKey = routeDraftProject
    ? createProjectKey(
        routeDraftProject.workspace,
        routeDraftProject.projectPath,
      )
    : null;
  // Draft form edits preserve this snapshot, so only routing and metadata
  // changes can schedule a manager render through the draft store.
  const getDraftStructure = useMemo(() => {
    let cached:
      | {
          metadata: DraftState["metadata"];
          editorId: EditorId | undefined;
          project: EditorState["project"] | undefined;
          remoteTid: number | null;
          tombstoned: boolean;
        }
      | undefined;
    return () => {
      const state = draftStore.state;
      const editorId =
        activeTaskId === null
          ? draftProjectKey === null
            ? undefined
            : state.newTaskByProject[draftProjectKey]
          : selectedTid === null
            ? undefined
            : controlledOwnerByTidRef.current.get(selectedTid)?.editorId;
      const editor =
        editorId === undefined ? undefined : getEditor(state, editorId);
      const project = editor?.project;
      const remoteTid = editor ? draftRemoteTid(editor) : null;
      const tombstoned =
        selectedTid !== null &&
        tombstoneTidToEditorRef.current.has(selectedTid);
      if (
        cached?.metadata === state.metadata &&
        cached.editorId === editorId &&
        cached.project === project &&
        cached.remoteTid === remoteTid &&
        cached.tombstoned === tombstoned
      )
        return cached;
      return (cached = {
        metadata: state.metadata,
        editorId,
        project,
        remoteTid,
        tombstoned,
      });
    };
  }, [activeTaskId, draftProjectKey, draftStore, selectedTid]);
  const draftStructure = useLayoutExternalStore(
    draftStore.subscribe,
    getDraftStructure,
  );
  const {
    metadata: draftMetadata,
    editorId: ownedRouteEditorId,
    tombstoned,
  } = draftStructure;
  const showingOutbox = useLayoutExternalStore(
    activeTid === null ? subscribeNothing : store.subscribeTid(activeTid),
    () => {
      const task = activeTid === null ? undefined : store.getByTid(activeTid);
      return Boolean(task && (task.outbox.length || task.pendingSeals.length));
    },
  );
  const routeEditorId = showingOutbox ? undefined : ownedRouteEditorId;
  const projectEntryPoints = draftMetadata.catalogs;
  const settingsConfig = ui.config_editor;
  const settingsWorkspace = settingsConfig?.enabled
    ? settingsConfig.workspace
    : undefined;
  const settingsProjectPath = settingsConfig?.enabled
    ? settingsConfig.project_path
    : undefined;
  const settingsCatalog =
    settingsWorkspace !== undefined && settingsProjectPath !== undefined
      ? projectEntryPoints.get(
          createProjectKey(settingsWorkspace, settingsProjectPath),
        )
      : undefined;
  const settingsEntryPoint = settingsCatalog
    ? (settingsCatalog.find(({ name }) => name === configureEntryPoint) ?? null)
    : undefined;

  // Track the task and ownership inputs to the redirect and history guards.
  const activeRouteKey = useLayoutExternalStore(
    activeTid === null ? subscribeNothing : store.subscribeTid(activeTid),
    () => {
      if (activeTid === null) return "null";
      const held = ownedRouteEditorId !== undefined || tombstoned;
      const task = store.getByTid(activeTid);
      return JSON.stringify(
        task
          ? [
              held,
              task.uuid,
              task.workspace,
              task.projectPath,
              task.status === "importable",
              task.browseOnly,
              task.detailsLoaded,
              task.detailsLoaded && task.importWorkspaces,
              task.historyLoaded,
            ]
          : [held],
      );
    },
  );

  // Task URLs use persisted ownership after promotion. An importable preview
  // can carry its destination in the URL until the offer is promoted.
  useEffect(() => {
    const current = readBrowserRoute();
    const tid = parseTaskId(current.tid);
    if (tid === null) return;
    const [ws, proj] = taskContext(getPublishedTask(tid));
    const target = canonicalTaskRedirect({
      tid,
      taskWorkspace: ws,
      taskProject: proj,
      urlWorkspace: current.workspace,
      urlProject: current.project,
    });
    if (target !== null)
      navigate(
        { workspace: ws, project: proj, tid: String(tid) },
        true,
        location.search,
      );
  }, [
    activeTaskId,
    activeWorkspace,
    activeProject,
    activeRouteKey,
    workspaces,
    taskContext,
    getPublishedTask,
    navigate,
  ]);

  // Retry on a new visit, without requesting again on each history update.
  const activeHistoryTid =
    activeTaskId === null ? null : parseTaskId(activeTaskId);
  const activeHistoryTask =
    activeHistoryTid === null || !isCatalogTaskConfirmed(activeHistoryTid)
      ? undefined
      : findByTid(activeHistoryTid);
  const activeHistoryUuid = activeHistoryTask?.uuid;
  const decodeGateRef = useRef<DecodeGate | undefined>(undefined);
  useEffect(() => {
    decodeGateRef.current?.check();
  }, [activeHistoryTid]);
  useEffect(() => {
    if (activeHistoryTid === null) return;
    return () => {
      historyChannelRef.current.releaseVisit(activeHistoryTid);
    };
  }, [activeHistoryTid]);
  const activeHistoryWorkspace = historyRequestWorkspace(
    activeHistoryTask,
    activeWorkspace,
  );
  useEffect(() => {
    const tid = activeHistoryTid;
    if (
      !connected ||
      tid === null ||
      !activeHistoryUuid ||
      !historyConfigRef.current
    )
      return;
    if (tombstoneTidToEditorRef.current.has(tid)) return;
    if (
      ownedRouteEditorId !== undefined ||
      controlledOwnerByTidRef.current.has(tid)
    )
      return;
    const t = findByTid(tid);
    if (!t) return;
    if (t.detailsLoaded && controlledOwnerByTidRef.current.has(tid)) return;
    if (historyChannelRef.current.failedVisit(tid)) return;
    const requested = ensureHistory(t, activeHistoryWorkspace);
    if (!requested) return;
    if (requested !== t) commitTask(t.uuid, requested, "if-present");
  }, [
    connected,
    activeHistoryTid,
    activeHistoryWorkspace,
    activeHistoryUuid,
    ownedRouteEditorId,
    tombstoned,
    ui.history,
    commitTask,
    ensureHistory,
  ]);

  useEffect(() => {
    const epoch = renderedConnectionEpoch;
    if (!connected || tasksListEpoch !== epoch || !isCurrentOpenEpoch(epoch))
      return;
    const taskIsMissing = (tid: number) => !tidToUuid.has(tid);
    draftImageUploads?.forgetMissingTasks(taskIsMissing);
    for (const tid of composers.current.keys())
      if (typeof tid === "number" && taskIsMissing(tid))
        composers.current.delete(tid);
  }, [
    connected,
    tasksListEpoch,
    renderedConnectionEpoch,
    isCurrentOpenEpoch,
    draftImageUploads,
  ]);

  // Project task types are keyed by the canonical workspace metadata path,
  // which only exists after the workspace bootstrap has arrived.
  useEffect(() => {
    if (!connected) return;
    const epoch = renderedConnectionEpoch;
    const connection = connRef.current;
    if (!connection || !isCurrentOpenEpoch(epoch)) return;
    const selectedTask =
      activeTid === null ? undefined : getPublishedTask(activeTid);
    for (const project of [
      routeDraftProject,
      settingsOpen && settingsWorkspace !== undefined
        ? { workspace: settingsWorkspace, projectPath: settingsProjectPath }
        : undefined,
      {
        workspace: selectedTask?.workspace ?? "",
        projectPath: selectedTask
          ? (selectedTask.projectPath ?? "")
          : undefined,
      },
    ]) {
      if (project?.projectPath === undefined) continue;
      const { workspace, projectPath } = project;
      const projectKey = createProjectKey(workspace, projectPath);
      if (
        projectEntryPoints.has(projectKey) ||
        requestedProjectTypesRef.current.get(projectKey) === epoch
      )
        continue;
      connection.requestTaskTypes(workspace, projectPath);
      if (isCurrentOpenEpoch(epoch))
        requestedProjectTypesRef.current.set(projectKey, epoch);
    }
  }, [
    connected,
    routeDraftProject,
    activeTid,
    activeRouteKey,
    getPublishedTask,
    projectEntryPoints,
    settingsOpen,
    settingsWorkspace,
    settingsProjectPath,
    renderedConnectionEpoch,
    isCurrentOpenEpoch,
  ]);

  const dispatchDraftIntent = useCallback(
    (event: DraftEvent) => {
      const result = applyDraftEvent(event);
      executeDraftEffects(result.effects);
    },
    [applyDraftEvent, executeDraftEffects],
  );

  const selectedBrowseOnly =
    activeTid !== null && store.getByTid(activeTid)?.browseOnly;
  const selectedDraft = useLayoutExternalStore(
    activeTid === null ? subscribeNothing : store.subscribeTid(activeTid),
    () => {
      if (
        activeTid === null ||
        !connected ||
        !isCatalogTaskConfirmed(activeTid) ||
        !routeDraftProject?.projectPath ||
        !workspaceAcceptsTasks(routeDraftProject.workspace) ||
        ownedRouteEditorId !== undefined ||
        tombstoned
      )
        return null;
      const draft = store.projectTid(activeTid, persistedDraft);
      return draft?.workspace === routeDraftProject.workspace &&
        draft.projectPath === routeDraftProject.projectPath
        ? draft
        : null;
    },
  );
  const openPersistedEvent = useMemo<Extract<
    DraftEvent,
    { type: "open-persisted" }
  > | null>(() => {
    if (!selectedDraft) return null;
    const { workspace, projectPath, serverDraftImages, ...snapshot } =
      selectedDraft;
    const { persisted, pending } = taskAttachmentView(
      snapshot.tid,
      serverDraftImages,
    );
    return {
      type: "open-persisted",
      editorId: `task:${snapshot.tid}`,
      project: { workspace, projectPath },
      snapshot: {
        ...snapshot,
        attachmentCount: persisted.length + pending.length,
      },
      hasText: (composers.current.get(snapshot.tid)?.model.local ?? "") !== "",
    };
  }, [selectedDraft, taskAttachmentView]);

  useLayoutEffect(() => {
    if (!isCurrentOpenEpoch(renderedConnectionEpoch)) return;
    if (
      !connected ||
      !routeDraftProject ||
      !workspaceAcceptsTasks(routeDraftProject.workspace) ||
      !routeDraftProject.projectPath
    )
      return;
    const current = readBrowserRoute();
    if (
      current.tid !== activeTaskId ||
      current.workspace !== routeDraftProject.workspace ||
      current.project !== routeDraftProject.projectName
    )
      return;
    if (activeTaskId === null) {
      const { workspace, projectPath } = routeDraftProject;
      const projectKey = createProjectKey(workspace, projectPath);
      if (!draftStore.state.newTaskByProject[projectKey]) {
        const editorId = mintCompositionId();
        const retained = disconnectedWelcome.current.get(projectKey);
        if (retained) {
          disconnectedWelcome.current.delete(projectKey);
          retained.model = {
            ...makeComposer(),
            local: retained.model.local,
          };
          composers.current.set(editorId, retained);
        }
        const { model } = ensureComposer(editorId);
        dispatchDraftIntent({
          type: "attach-new-task",
          project: { workspace, projectPath },
          editorId,
          hasText: model.local !== "",
        });
      }
    } else if (openPersistedEvent) {
      dispatchDraftIntent(openPersistedEvent);
    }
  }, [
    activeTaskId,
    connected,
    ensureComposer,
    dispatchComposer,
    dispatchDraftIntent,
    draftStore,
    ownedRouteEditorId,
    isCurrentOpenEpoch,
    openPersistedEvent,
    renderedConnectionEpoch,
    routeDraftProject,
  ]);

  const editDraftText = useCallback(
    (editorId: EditorId, text: string) => {
      const key = editorKey(editorId);
      const count = editorAttachmentCount(editorId);
      dispatchDraftIntent({ type: "set-attachment-count", editorId, count });
      ensureComposer(key);
      const model = dispatchComposer(key, { type: "edit", text });
      const hasText = model.local !== "";
      const hasPending = Boolean(
        pendingSeal(model) || model.base?.outboxIds.length,
      );
      dispatchDraftIntent({
        type: "edit-text",
        editorId,
        hasText,
        hasPending,
        successor:
          !hasText && !count && typeof key !== "number"
            ? mintCompositionId()
            : undefined,
      });
      if (
        typeof key !== "number" &&
        draftStore.state.editors[editorId]?.desired.kind !== "editing"
      ) {
        composers.current.delete(key);
        clearTimeout(composerTimers.current.get(key));
        composerTimers.current.delete(key);
        return;
      }
      if (!composers.current.has(key)) return;
      const previousTimer = composerTimers.current.get(key);
      if (previousTimer !== undefined) clearTimeout(previousTimer);
      composerTimers.current.set(
        key,
        setTimeout(() => {
          composerTimers.current.delete(key);
          if (composers.current.has(key))
            dispatchComposer(key, {
              type: "flush",
              trigger: "controlled_edit",
            });
        }, DRAFT_SAVE_DELAY_MS),
      );
    },
    [
      dispatchComposer,
      dispatchDraftIntent,
      editorAttachmentCount,
      editorKey,
      ensureComposer,
    ],
  );

  const flushControlledDraft = useCallback(
    (editorId: EditorId) => {
      if (!draftStore.state.editors[editorId]) return;
      const key = editorKey(editorId);
      const timer = composerTimers.current.get(key);
      if (timer === undefined) return;
      clearTimeout(timer);
      composerTimers.current.delete(key);
      if (composers.current.has(key))
        dispatchComposer(key, { type: "flush", trigger: "blur" });
    },
    [dispatchComposer, draftStore, editorKey],
  );

  const removeDraftAttachment = useCallback(
    (editorId: EditorId, id: string) => {
      const { remote, desired } = getEditor(draftStore.state, editorId);
      if (desired.kind !== "editing")
        throw new Error("Only an editing draft can remove attachments");
      const model = composers.current.get(editorKey(editorId))?.model;
      const hasText = (model?.local ?? "") !== "";
      const hasPending = Boolean(
        pendingSeal(model) || model?.base?.outboxIds.length,
      );
      if (remote.kind === "present") {
        const task = findByTid(remote.tid)!;
        draftImageUploads!.remove(remote.tid, id, task.serverDraftImages);
      }
      const attachmentCount = editorAttachmentCount(editorId, id);
      const successor =
        attachmentCount === 0 &&
        !hasText &&
        (remote.kind === "absent" || remote.kind === "creating")
          ? mintCompositionId()
          : undefined;
      const event = {
        type: "remove-attachment" as const,
        editorId,
        attachmentCount,
        successor,
        hasText,
        hasPending,
      };
      const entry = controlledImageStore?.entries.get(editorId);
      if (entry?.images.some((image) => image.id === id)) {
        dispatchDraftIntent(event);
        if (controlledImageStore!.entries.get(editorId) === entry)
          publishControlledImageEntry(
            entry,
            entry.images.filter((image) => image.id !== id),
            entry.refusals,
          );
        return;
      }
      if (remote.kind !== "present") throw new Error("Attachment has no task");
      dispatchDraftIntent(event);
    },
    [
      controlledImageStore,
      dispatchDraftIntent,
      draftImageUploads,
      draftStore,
      editorAttachmentCount,
      editorKey,
    ],
  );

  const submitDraft = useCallback(
    (editorId: EditorId, images: readonly DraftImage[]) => {
      if (!editorSubmittable(draftStore.state, editorId)) return;
      const editor = getEditor(draftStore.state, editorId);
      if (editor.remote.kind !== "present" || editor.desired.kind !== "editing")
        return;
      const tid = editor.remote.tid;
      const task = findByTid(tid);
      const model = composers.current.get(tid)?.model;
      const staged = controlledImageStore?.entries.get(editorId);
      if (!task || !model || (staged && controlledIntakeCount(staged))) return;
      sendRealTask(task.uuid, model.local, images);
    },
    [controlledImageStore, draftStore, sendRealTask],
  );

  const canActivateSuggestion = useCallback(
    (uuid: string, fill: boolean) => {
      const task = liveStates.get(uuid);
      return (
        task !== undefined &&
        task.tid !== null &&
        getActiveTaskId() === String(task.tid) &&
        isCurrentOpenEpoch(openConnectionEpochRef.current) &&
        canTaskActivateSuggestion(task, fill)
      );
    },
    [isCurrentOpenEpoch],
  );

  const send = useCallback(
    (uuid: string, text: string, images?: readonly DraftImage[]) => {
      return sendRealTask(uuid, text, images);
    },
    [sendRealTask],
  );

  useEffect(() => {
    if (!draftImageUploads) return;
    const reconcile = () => {
      const epoch = openConnectionEpochRef.current;
      if (!isCurrentOpenEpoch(epoch) || tasksListEpochRef.current !== epoch)
        return;
      draftImageUploads.reconcile(
        (tid) => getPublishedTask(tid)?.serverDraftImages,
        epoch,
        (tid, ids) => {
          connRef.current?.removeDraftImages(tid, ids);
        },
        catalogSync.draftImageFloor,
      );
    };
    reconcile();
    const unsubscribeUploads = draftImageUploads.subscribe(reconcile);
    const unsubscribeImages = store.subscribeIndex("draftImages")(reconcile);
    return () => {
      unsubscribeImages();
      unsubscribeUploads();
    };
  }, [
    store,
    tasksListEpoch,
    getPublishedTask,
    isCurrentOpenEpoch,
    catalogSync,
    draftImageUploads,
  ]);

  const interrupt = useCallback((uuid: string) => {
    const tid = liveStates.get(uuid)?.tid ?? null;
    if (tid !== null) connRef.current?.sendInterrupt(tid);
  }, []);

  const returnQueuedSend = useCallback(
    (tid: number) => {
      if (composers.current.has(tid)) dispatchComposer(tid, { type: "end" });
    },
    [dispatchComposer],
  );

  const kill = useCallback(
    (uuid: string, scope: KillScope) => {
      const tid = liveStates.get(uuid)?.tid ?? null;
      if (tid === null) return;
      returnQueuedSend(tid);
      if (scope === "subtree") {
        for (const task of liveStates.values()) {
          if (task.tid === null || !task.pendingSeals.length) continue;
          let parentTid = task.parentTid;
          while (parentTid !== undefined && parentTid !== tid)
            parentTid = findByTid(parentTid)?.parentTid;
          if (parentTid === tid) returnQueuedSend(task.tid);
        }
      }
      connRef.current?.sendKill(tid, scope);
    },
    [returnQueuedSend],
  );

  const setPaused = useCallback((tid: number, paused: boolean) => {
    connRef.current?.setPaused(tid, paused);
  }, []);

  const checkConditionWait = useCallback((tid: number) => {
    connRef.current?.checkConditionWait(tid);
  }, []);

  const closeStdin = useCallback(
    (uuid: string) => {
      const tid = liveStates.get(uuid)?.tid ?? null;
      if (tid === null) return;
      returnQueuedSend(tid);
      connRef.current?.sendCloseStdin(tid);
    },
    [returnQueuedSend],
  );

  const fork = useCallback((tid: number, anchor: string) => {
    const conn = connRef.current;
    if (!conn) return;
    expectedFocusRef.current.add(`fork:${tid}`);
    conn.forkTask(tid, anchor);
  }, []);

  const undo = useCallback(
    (
      tid: number,
      anchor: string,
      dryRun: boolean,
      revertConversation: boolean,
      revertFiles: boolean,
    ) => {
      connRef.current?.undoTask(
        tid,
        anchor,
        dryRun,
        revertConversation,
        revertFiles,
      );
    },
    [],
  );

  const undoPreview = useCallback(
    (tid: number, anchor: string) => {
      const requestId = crypto.randomUUID();
      const t = findByTid(tid);
      if (t?.undoPending?.kind === "applying") return;
      if (t) {
        const boundary = [...t.replacementEvents.values()].find(
          (event): event is HistoryBoundaryEvent =>
            hasHistoryBoundary(event) &&
            event.history_boundary.anchor === anchor,
        );
        const pending = t.undoPending;
        const shown =
          pending?.anchor === anchor
            ? pending.kind === "stale" || pending.kind === "requesting"
              ? pending.shown
              : pending
            : undefined;
        const undoPending: UndoPending = {
          anchor,
          kind: "requesting",
          requestId,
          shown,
          retainsPrompt: boundary?.history_boundary.kind === "agent_turn",
        };
        const updated = {
          ...t,
          undoPending,
        };
        commitTask(t.uuid, updated);
      }
      connRef.current?.undoTask(
        tid,
        anchor,
        true,
        false,
        false,
        undefined,
        requestId,
      );
    },
    [commitTask],
  );

  const undoConfirm = useCallback(
    (tid: number, revertConversation: boolean, revertFiles: boolean) => {
      const t = findByTid(tid);
      if (!t) return;
      const pending = t.undoPending;
      if (
        !pending ||
        pending.kind === "requesting" ||
        pending.kind === "stale" ||
        pending.kind === "applying" ||
        !pending.scope
      )
        return;
      const requestId = crypto.randomUUID();
      connRef.current?.undoTask(
        tid,
        pending.anchor,
        false,
        revertConversation,
        revertFiles,
        pending.scope,
        requestId,
      );
      commitTask(t.uuid, {
        ...t,
        undoPending: {
          kind: "applying",
          anchor: pending.anchor,
          retainsPrompt: pending.retainsPrompt,
          requestId,
        },
      });
    },
    [commitTask],
  );

  const undoDismiss = useCallback(
    (tid: number) => {
      const t = findByTid(tid);
      if (!t?.undoPending || t.undoPending.kind === "applying") return;
      const updated = { ...t, undoPending: null };
      commitTask(t.uuid, updated);
    },
    [commitTask],
  );

  const dismissAttention = useCallback((tid: number) => {
    connRef.current?.dismissAttention(tid);
  }, []);

  const sendNow = useCallback((tid: number, nonce: string) => {
    const correlationId = crypto.randomUUID();
    writeOwnersRef.current.set(correlationId, { kind: "send-now", tid, nonce });
    if (!connRef.current?.sendNow(tid, nonce, correlationId)) {
      writeOwnersRef.current.delete(correlationId);
      return;
    }
    setPendingSendNow((pending) => new Set(pending).add(`${tid}:${nonce}`));
  }, []);

  const unsendMessage = useCallback((tid: number, nonce: string) => {
    const message = findByTid(tid)?.messages.find(
      (m) => m.type === "user" && submissionIdentities(m).includes(nonce),
    );
    const requests = unsendRequestsRef.current.get(tid);
    if (
      !message ||
      requests?.get(nonce)?.pending ||
      !connRef.current?.unsendMessage(tid, nonce)
    )
      return;
    const request = {
      text: canonicalUserTextFromDisplayMessage(message),
      pending: true,
    };
    if (requests) requests.set(nonce, request);
    else unsendRequestsRef.current.set(tid, new Map([[nonce, request]]));
  }, []);

  const backgroundToolCall = useCallback((tid: number, toolUseId: string) => {
    connRef.current?.backgroundToolCall(tid, toolUseId);
  }, []);
  const compactTask = useCallback((tid: number, instructions?: string) => {
    connRef.current?.compactTask(tid, instructions);
  }, []);

  const approveRetry = useCallback(
    (tid: number, toolName: string, input: unknown) => {
      connRef.current?.approveRetry(tid, toolName, input);
    },
    [],
  );

  const resume = useCallback((uuid: string) => {
    const t = liveStates.get(uuid);
    if (!t || t.tid === null || t.archived) return;
    const id = crypto.randomUUID();
    writeOwnersRef.current.set(id, { kind: "resume", tid: t.tid });
    if (!connRef.current?.resumeTask(t.tid, id))
      writeOwnersRef.current.delete(id);
  }, []);

  const promote = useCallback((tid: number) => {
    const t = findByTid(tid);
    if (!t?.detailsLoaded || t.status !== "importable") return;
    const { workspace } = readBrowserRoute();
    if (workspace === null || !t.importWorkspaces?.includes(workspace)) return;
    connRef.current?.promoteTask(tid, workspace);
  }, []);

  const writeMcp = useCallback(
    (
      tid: number,
      send: (connection: Connection, id: string) => boolean,
      server?: string,
    ) =>
      new Promise<string | undefined>((resolve) => {
        if (server !== undefined) {
          const task = findByTid(tid);
          const write = task?.mcpRowWrites.get(server);
          if (!task || (write && write.error === undefined)) {
            resolve("MCP action unavailable");
            return;
          }
          const mcpRowWrites = new Map(task.mcpRowWrites).set(server, {});
          commitTask(task.uuid, { ...task, mcpRowWrites }, "if-present");
        }
        const onResult = (error?: string) => {
          if (server !== undefined) {
            const task = findByTid(tid);
            if (task) {
              const mcpRowWrites = new Map(task.mcpRowWrites);
              if (error === undefined) mcpRowWrites.delete(server);
              else mcpRowWrites.set(server, { error });
              commitTask(task.uuid, { ...task, mcpRowWrites }, "if-present");
            }
          }
          resolve(error);
        };
        const id = crypto.randomUUID();
        writeOwnersRef.current.set(id, { kind: "mcp", tid, onResult });
        const connection = connRef.current;
        if (!connection || !send(connection, id)) {
          writeOwnersRef.current.delete(id);
          onResult("Connection closed");
        }
      }),
    [commitTask],
  );

  const requestMcpStatus = useCallback(
    (tid: number) =>
      writeMcp(tid, (connection, id) => connection.requestMcpStatus(tid, id)),
    [writeMcp],
  );
  const mcpReconnect = useCallback(
    (tid: number, server: string) =>
      writeMcp(
        tid,
        (connection, id) => connection.mcpReconnect(tid, server, id),
        server,
      ),
    [writeMcp],
  );
  const mcpToggle = useCallback(
    (tid: number, server: string, enabled: boolean) =>
      writeMcp(
        tid,
        (connection, id) => connection.mcpToggle(tid, server, enabled, id),
        server,
      ),
    [writeMcp],
  );

  const requestTaskSettings = useCallback((tid: number) => {
    const task = findByTid(tid);
    if (!task?.detailsLoaded || task.status === "importable") return;
    connRef.current?.requestTaskSettings(tid);
    connRef.current?.requestTaskPrompts(tid, "");
  }, []);

  const onExistingOverridesChange = useCallback(
    (tid: number, overrides: TaskOverrides) => {
      const settings = taskSettingsRef.current.get(tid)!;
      const { state, write } = change(
        settings.edit,
        overrides,
        crypto.randomUUID(),
      );
      if (!write) return;
      const conn = connRef.current!;
      writeOwnersRef.current.set(write.id, {
        kind: "panel-settings",
        tid,
        field: "overrides",
      });
      publishComposerReadiness(tid);
      updateTaskSettings(tid, { ...settings, edit: state });
      conn.setTaskOverrides(tid, write.overrides, write.id);
    },
    [publishComposerReadiness, updateTaskSettings],
  );

  const onExistingAgentChange = useCallback(
    (tid: number, agentName: string) => {
      const task = findByTid(tid)!;
      const settings = taskSettingsRef.current.get(tid) ?? {
        edit: existingTaskSettings(
          task.overrides ?? {},
          task.agentName ?? "",
          task.taskType ?? "",
        ),
      };
      const { state, write } = changeAgent(
        settings.edit,
        agentName,
        crypto.randomUUID(),
      );
      if (!write) return;
      const conn = connRef.current!;
      writeOwnersRef.current.set(write.id, {
        kind: "panel-settings",
        tid,
        field: "agent",
      });
      publishComposerReadiness(tid);
      updateTaskSettings(tid, { ...settings, edit: state });
      conn.setAgentName(tid, write.agentName, write.id);
      return write.id;
    },
    [publishComposerReadiness, updateTaskSettings],
  );

  const onExistingTaskTypeChange = useCallback(
    (tid: number, taskType: string) => {
      const settings = taskSettingsRef.current.get(tid)!;
      const { state, write } = changeTaskType(
        settings.edit,
        taskType,
        crypto.randomUUID(),
      );
      if (!write) return;
      const conn = connRef.current!;
      writeOwnersRef.current.set(write.id, {
        kind: "panel-settings",
        tid,
        field: "taskType",
      });
      publishComposerReadiness(tid);
      updateTaskSettings(tid, { ...settings, edit: state });
      conn.setTaskType(tid, write.taskType, write.id);
    },
    [publishComposerReadiness, updateTaskSettings],
  );

  const setTaskTitle = useCallback(
    (tid: number, title: string, onResult: (success: boolean) => void) => {
      for (const owner of writeOwnersRef.current.values()) {
        if (owner.kind === "panel-title" && owner.tid === tid) return;
      }
      const id = crypto.randomUUID();
      writeOwnersRef.current.set(id, { kind: "panel-title", tid, onResult });
      publishComposerReadiness(tid);
      setPendingTitleSaves((pending) => new Set(pending).add(tid));
      connRef.current?.setTaskTitle(tid, title, id);
    },
    [publishComposerReadiness],
  );

  const setArchived = useCallback(
    (tid: number, archived: boolean) => {
      if (
        (catalogSync.checkpoint && !catalogSync.isConfirmed(tid)) ||
        !admits(findByTid(tid), "archive")
      )
        return;
      connRef.current?.setArchived(tid, archived);
    },
    [catalogSync],
  );

  const editPromptDraft = useCallback(
    (tid: number, promptId: string, change: PromptDraftChange) => {
      const task = findByTid(tid);
      if (!task || livePrompt(task, change.field)?.promptId !== promptId)
        throw new Error(`Cannot edit a draft for a stale ${change.field}`);
      commitTask(
        task.uuid,
        withPromptDraft(task, change.field, {
          draft: change.draft,
          pendingDraftEdit: crypto.randomUUID(),
        }),
      );
    },
    [commitTask],
  );

  const savePromptDraft = useCallback(
    (tid: number, promptId: string, change: PromptDraftChange) => {
      const task = findByTid(tid);
      const prompt = task && livePrompt(task, change.field);
      if (
        prompt?.promptId !== promptId ||
        prompt.draft !== change.draft ||
        !prompt.pendingDraftEdit
      )
        return;
      sendPromptDraft(tid, {
        ...change,
        promptId,
        correlation: prompt.pendingDraftEdit,
      } as PromptDraftWrite);
    },
    [sendPromptDraft],
  );

  const editAskUserDraft = useCallback(
    (tid: number, toolUseId: string, draft: AskUserQuestionDraft) => {
      editPromptDraft(tid, toolUseId, { field: "pendingAskUser", draft });
    },
    [editPromptDraft],
  );

  const saveAskUserDraft = useCallback(
    (tid: number, toolUseId: string, draft: AskUserQuestionDraft) => {
      savePromptDraft(tid, toolUseId, { field: "pendingAskUser", draft });
    },
    [savePromptDraft],
  );

  const editAgentDialogDraft = useCallback(
    (tid: number, dialogId: string, draft: AgentDialogDraft) => {
      editPromptDraft(tid, dialogId, { field: "pendingAgentDialog", draft });
    },
    [editPromptDraft],
  );

  const saveAgentDialogDraft = useCallback(
    (tid: number, dialogId: string, draft: AgentDialogDraft) => {
      savePromptDraft(tid, dialogId, { field: "pendingAgentDialog", draft });
    },
    [savePromptDraft],
  );

  const sendAgentDialogResponse = useCallback(
    (response: AgentDialogResponseRequest) => {
      if (!connRef.current?.sendAgentDialogResponse(response)) return;
      const task = findByTid(response.tid);
      const dialog = task?.pendingAgentDialog;
      if (task && dialog?.dialog_id === response.dialog_id)
        commitTask(task.uuid, {
          ...task,
          pendingAgentDialog: { ...dialog, sending: response.outcome },
        });
    },
    [commitTask],
  );

  const sendAgentDialogCancelTimeout = useCallback(
    (tid: number, dialogId: string) => {
      connRef.current?.sendAgentDialogCancelTimeout(tid, dialogId);
    },
    [],
  );

  const sendAskUserResponse = useCallback(
    (
      tid: number,
      toolUseId: string,
      content: string,
      onSettled: () => void,
    ) => {
      const id = crypto.randomUUID();
      writeOwnersRef.current.set(id, { kind: "prompt-answer", tid, onSettled });
      if (!connRef.current?.sendAskUserResponse(tid, toolUseId, content, id)) {
        writeOwnersRef.current.delete(id);
        onSettled();
      }
    },
    [],
  );

  const editPermissionDraft = useCallback(
    (tid: number, toolUseId: string, draft: PermissionPromptDraft) => {
      editPromptDraft(tid, toolUseId, { field: "pendingPermission", draft });
    },
    [editPromptDraft],
  );

  const savePermissionDraft = useCallback(
    (tid: number, toolUseId: string, draft: PermissionPromptDraft) => {
      savePromptDraft(tid, toolUseId, { field: "pendingPermission", draft });
    },
    [savePromptDraft],
  );

  const sendPermissionPromptCancelTimeout = useCallback(
    (tid: number, toolUseId: string) => {
      connRef.current?.sendPermissionPromptCancelTimeout(tid, toolUseId);
    },
    [],
  );

  const sendPermissionPromptResponse = useCallback(
    (
      tid: number,
      toolUseId: string,
      content: string,
      onSettled: () => void,
    ) => {
      const id = crypto.randomUUID();
      writeOwnersRef.current.set(id, { kind: "prompt-answer", tid, onSettled });
      if (
        !connRef.current?.sendPermissionPromptResponse(
          tid,
          toolUseId,
          content,
          id,
        )
      ) {
        writeOwnersRef.current.delete(id);
        onSettled();
      }
    },
    [],
  );

  const editMessage = useCallback(
    (tid: number, uuid: string, content: string) => {
      connRef.current?.editMessage(tid, uuid, content);
    },
    [],
  );

  const editRawEvent = useCallback(
    (tid: number, seq: number, content: string) => {
      connRef.current?.editRawEvent(tid, seq, content);
    },
    [],
  );

  const globalCatalogKey = createProjectKey("", "");
  const routeCatalogKey = routeDraftProject
    ? createProjectKey(
        routeDraftProject.workspace,
        routeDraftProject.projectPath,
      )
    : globalCatalogKey;
  const resolvedEntryPoints = useMemo(
    () => [
      ...(projectEntryPoints.get(routeCatalogKey) ??
        projectEntryPoints.get(globalCatalogKey) ??
        []),
    ],
    [globalCatalogKey, projectEntryPoints, routeCatalogKey],
  );
  const resolvedTypeInfo = useMemo(
    () =>
      projectTypeInfo.get(routeCatalogKey) ??
      projectTypeInfo.get(globalCatalogKey) ??
      [],
    [globalCatalogKey, projectTypeInfo, routeCatalogKey],
  );

  const taskTypesFor = useCallback<TaskManager["taskTypesFor"]>(
    ({ workspace, projectPath }) =>
      projectTypeInfo.get(
        createProjectKey(workspace ?? "", projectPath ?? ""),
      ) ??
      projectTypeInfo.get(globalCatalogKey) ??
      [],
    [globalCatalogKey, projectTypeInfo],
  );

  const policyAgents = draftMetadata.agents;
  const taskTypeInfo = useCallback<TaskManager["taskTypeInfo"]>(
    (task) => {
      const types = projectTypeInfo.get(
        createProjectKey(task.workspace ?? "", task.projectPath ?? ""),
      );
      if (!agentPickerReady(types !== undefined, policyAgents))
        return undefined;
      return types?.find(({ name }) => name === task.taskType);
    },
    [projectTypeInfo, policyAgents],
  );

  const routeProjectNotFound =
    connected &&
    activeTaskId === null &&
    routeDraftProject?.projectPath === "" &&
    routeWorkspaceSettled(workspaces, routeDraftProject.workspace)
      ? {
          workspace: routeDraftProject.workspace,
          projectName: routeDraftProject.projectName,
        }
      : null;

  const projectBrowseOnly =
    activeTaskId === null && (routeDraftProject?.browseOnly ?? false);

  const activeOffer =
    activeTid === null ? undefined : getPublishedTask(activeTid);
  const offerProject = activeOffer?.projectPath;
  const importWorkspaces =
    activeOffer?.detailsLoaded && activeOffer.status === "importable"
      ? activeOffer.importWorkspaces
      : undefined;
  const importWorkspaceLinks = useMemo(() => {
    if (
      activeTid === null ||
      !offerProject ||
      !importWorkspaces?.length ||
      (activeWorkspace !== null && importWorkspaces.includes(activeWorkspace))
    )
      return undefined;
    return importWorkspaces.flatMap((workspace) => {
      const project = findProjectName(workspaces, workspace, offerProject);
      return project === null
        ? []
        : [{ workspace, href: taskPath(workspace, project, activeTid) }];
    });
  }, [activeTid, activeWorkspace, offerProject, importWorkspaces, workspaces]);

  const draftRoute = useMemo<DraftRoute | null>(() => {
    if (
      !routeDraftProject ||
      routeProjectNotFound ||
      selectedBrowseOnly ||
      projectBrowseOnly
    )
      return null;
    const { workspace, projectName, projectPath } = routeDraftProject;
    const editorId = routeEditorId ?? openPersistedEvent?.editorId;
    if (!editorId) {
      if (activeTaskId !== null) return null;
      return {
        kind: "unresolved",
        viewKey: `route:${workspace}\0${projectName}`,
        workspace,
        projectName,
        projectPath,
        remoteTid: null,
      };
    }
    const project = openPersistedEvent?.project ?? draftStructure.project;
    if (project?.workspace !== workspace || project.projectPath !== projectPath)
      return null;
    return {
      kind: "resolved",
      editorId,
      viewKey: editorId,
      workspace,
      projectName,
      projectPath,
      remoteTid: openPersistedEvent?.snapshot.tid ?? draftStructure.remoteTid,
    };
  }, [
    activeTaskId,
    draftStructure,
    openPersistedEvent,
    routeDraftProject,
    routeProjectNotFound,
    routeEditorId,
    selectedBrowseOnly,
    projectBrowseOnly,
  ]);

  const draftComposer = useMemo<DraftComposer | null>(() => {
    if (!draftRoute) return null;

    if (draftRoute.kind === "unresolved") {
      const view: UnresolvedDraftView = {
        ...draftRoute,
        text: "",
        entryPoint: "",
        agent: "",
        lifecycle: "idle",
        disabled: true,
        metadataReady: false,
        submitReady: false,
        composerResetToken: 0,
      };
      return { subscribe: subscribeNothing, getSnapshot: () => view };
    }
    const { editorId, projectName } = draftRoute;
    const subscribeTask =
      draftRoute.remoteTid === null
        ? subscribeNothing
        : store.subscribeTid(draftRoute.remoteTid);
    let previousState: DraftState | undefined;
    let previousComposer: ComposerModel | undefined;
    const key = draftRoute.remoteTid ?? editorId;
    let previousTextAllowed = false;
    let previousManageAllowed = false;
    let previousConfigureAllowed = false;
    let previousSendAllowed = false;
    let previousSubmitBlock: ComposerSendBlock | null | undefined;
    let previousImageInputUnavailable: string | undefined;
    let view: DraftViewSnapshot | null = null;
    return {
      subscribe: (listener) => {
        const unsubscribeDraft = draftStore.subscribe(listener);
        const unsubscribeTask = subscribeTask(listener);
        const listeners = composerListeners.current.get(key) ?? new Set();
        composerListeners.current.set(key, listeners);
        listeners.add(listener);
        return () => {
          unsubscribeDraft();
          unsubscribeTask();
          listeners.delete(listener);
          if (!listeners.size) composerListeners.current.delete(key);
        };
      },
      getSnapshot: () => {
        let state = draftStore.state;
        const composer = composers.current.get(key)?.model;
        const task =
          draftRoute.remoteTid === null
            ? undefined
            : store.getByTid(draftRoute.remoteTid);
        const local = draftRoute.remoteTid === null;
        const imageInputUnavailable = local
          ? undefined
          : task?.imageInputUnavailable;
        const textAllowed = local || admits(task, "draft");
        const manageAllowed = local || admits(task, "manage");
        const configureAllowed = local || admits(task, "configure");
        const submitBlock = task && taskComposerSendBlock(task);
        const sendAllowed = submitBlock === null;
        if (
          state === previousState &&
          composer === previousComposer &&
          textAllowed === previousTextAllowed &&
          manageAllowed === previousManageAllowed &&
          configureAllowed === previousConfigureAllowed &&
          sendAllowed === previousSendAllowed &&
          submitBlock === previousSubmitBlock &&
          imageInputUnavailable === previousImageInputUnavailable
        )
          return view;
        previousState = state;
        previousComposer = composer;
        previousTextAllowed = textAllowed;
        previousManageAllowed = manageAllowed;
        previousConfigureAllowed = configureAllowed;
        previousSendAllowed = sendAllowed;
        previousSubmitBlock = submitBlock;
        previousImageInputUnavailable = imageInputUnavailable;
        // A qualifying route can render before its layout effect opens it.
        if (openPersistedEvent && !state.editors[editorId])
          state = reduceDraft(state, openPersistedEvent).state;
        const editor = state.editors[editorId];
        if (!editor) return (view = null);
        const remoteTid =
          editor.remote.kind === "present" ? editor.remote.tid : null;
        return (view = makeDraftViewSnapshot(
          state,
          editor,
          editorId,
          projectName,
          !connected,
          textAllowed,
          manageAllowed,
          configureAllowed && editorMetadataReady(state, editorId),
          sendAllowed && editorSubmittable(state, editorId),
          composer,
          composerResetEpochRef.current,
          editDraftText,
          flushControlledDraft,
          removeDraftAttachment,
          dispatchDraftIntent,
          submitDraft,
          {
            imageInputUnavailable,
            submitBlock,
            prompts: remoteTid === null ? undefined : taskPrompts[remoteTid],
            requestPrompts: () => {
              if (remoteTid !== null && editor.desired.kind !== "none")
                connRef.current?.requestTaskPrompts(
                  remoteTid,
                  composer?.local ?? "",
                );
            },
          },
        ));
      },
    };
  }, [
    connected,
    dispatchDraftIntent,
    draftRoute,
    draftStore,
    editDraftText,
    flushControlledDraft,
    openPersistedEvent,
    removeDraftAttachment,
    submitDraft,
    store,
    taskPrompts,
  ]);

  const tasksLoaded =
    tasksListEpoch !== null &&
    tasksListEpoch === renderedConnectionEpoch &&
    tasksListEpochRef.current === renderedConnectionEpoch &&
    isCurrentOpenEpoch(renderedConnectionEpoch);

  const createSettingsDraft = useCallback(
    (agent: string) => {
      if (
        settingsCreateRef.current !== null ||
        !tasksLoaded ||
        !settingsEntryPoint?.allowed_agents.includes(agent) ||
        settingsWorkspace === undefined ||
        settingsProjectPath === undefined
      )
        return;
      const correlation = crypto.randomUUID();
      settingsCreateRef.current = { correlation, agent };
      setSettingsCreateError(null);
      setSettingsCreatePending(true);
      connRef.current!.createTask(
        settingsWorkspace,
        settingsProjectPath,
        configureEntryPoint,
        undefined,
        agent,
        correlation,
      );
    },
    [tasksLoaded, settingsEntryPoint, settingsWorkspace, settingsProjectPath],
  );

  return {
    dispatchDraftIntentForTest:
      import.meta.env.MODE === "test" ? dispatchDraftIntent : undefined,
    isCatalogTaskConfirmed,
    readComposerForTest:
      import.meta.env.MODE === "test"
        ? (tid) => composers.current.get(tid)?.model
        : undefined,
    store,
    ordinaryDraftStore,
    paneRetention,
    activeTaskId,
    automaticSelection,
    getActiveTaskId,
    setActiveTaskId,
    retainHistory,
    connected,
    connectionStatus,
    connectionWait,
    signedOut,
    tasksLoaded,
    loadingOtherTasks,
    settingsEntryPoint,
    createSettingsDraft,
    settingsCreatePending,
    settingsCreateError,
    clearSettingsCreateError,
    canActivateSuggestion,
    send,
    recallOutboxItem,
    interrupt,
    kill,
    setPaused,
    checkConditionWait,
    closeStdin,
    resume,
    promote,
    fork,
    undo,
    undoPreview,
    expandHistory,
    loadMoreHistory,
    loadAllHistory,
    locateQuestionEvent,
    questionEventLocation,
    questionEventSearch: location.search,
    consumeQuestionEvent,
    unsendMessage,
    sendNow,
    pendingSendNow,
    backgroundToolCall,
    compactTask,
    approveRetry,
    undoConfirm,
    undoDismiss,
    dismissAttention,
    pendingTitleSaves,
    taskSettings,
    taskPrompts,
    requestTaskSettings,
    requestDiskUsage,
    requestDiskCleanup,
    requestMcpStatus,
    mcpReconnect,
    mcpToggle,
    onExistingAgentChange,
    onExistingTaskTypeChange,
    onExistingOverridesChange,
    setTaskTitle,
    setArchived,
    saveDraft,
    editAskUserDraft,
    saveAskUserDraft,
    sendAgentDialogResponse,
    sendAgentDialogCancelTimeout,
    sendAskUserResponse,
    sendPermissionPromptResponse,
    editPermissionDraft,
    savePermissionDraft,
    editAgentDialogDraft,
    saveAgentDialogDraft,
    sendPermissionPromptCancelTimeout,
    editMessage,
    editRawEvent,
    draftRoute,
    draftComposer,
    showNewTask: hasNewTaskRow(parsed),
    hasNewTaskRow,
    projectBrowseOnly,
    importWorkspaceLinks,
    routeProjectNotFound,
    readInputDraft,
    workspaces,
    entryPoints: resolvedEntryPoints,
    typeInfo: resolvedTypeInfo,
    taskTypesFor,
    taskTypeInfo,
    agents: policyAgents ?? emptyAgents,
    defaultTaskType: draftMetadata.entryPoint ?? "",
    activeWorkspace,
    activeProject,
    notices,
    localNotices,
    agentUsage,
    serverError,
    dismissServerError: () => {
      setServerError(null);
    },
    devMode,
    authEnabled,
    ui,
    customCss,
    heicConversion,
    getHeicConversion,
    exportLoadError: null,
    navigateHome,
    navigateToProject,
    navigateToNewTask,
    getProjectHref,
    getTaskHref,
    getByTid: getPublishedTask,
    refreshWorkspaces: () => {
      setScanState("requested");
      connRef.current?.refreshWorkspaces();
    },
    scanState,
  };
}

function routeWorkspaceSettled(
  workspaces: WorkspaceInfo[],
  workspaceName: string,
): boolean {
  return (
    workspaces.find((ws) => ws.name === workspaceName)?.discovery !== "pending"
  );
}

/** Find the relative project name given workspace name and absolute project path. */
function findProjectName(
  workspaces: WorkspaceInfo[],
  workspace: string,
  projectPath: string,
): string | null {
  const ws = workspaces.find((w) => w.name === workspace);
  if (!ws) return null;
  const proj = ws.projects.find((p) => p.path === projectPath);
  return proj?.name ?? null;
}
