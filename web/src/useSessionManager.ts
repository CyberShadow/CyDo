import type { AgentDialogResponseRequest } from "./generated/protocol";
import type { KillScope } from "./generated/protocol";
import { serverEndpoints } from "./serverEndpoints";
import { browserSubmissionMessageId } from "./messageId";
import { acknowledgePromptDraft } from "./promptControls";
import {
  canTaskActivateSuggestion,
  ordinaryDraftIndicatorPresent,
} from "./taskProjections";
import type { TaskTypeChangeChoice } from "./protocol";
import type { WorkspaceInfo } from "./generated/protocol";
import { useLayoutExternalStore } from "./useLayoutExternalStore";
import { Channel, TaskStore, type TaskReader } from "./taskStore";
import { workspaceAcceptsTasks } from "./browseOnly";
import type { DraftImageUploads } from "./draftImageUploads";
import type { HistoryReferences } from "./frameDispatch";
import { HistoryChannel } from "./historyChannel";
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
  ContentBlock,
  AskUserQuestionDraft,
  DraftImage,
  DraftUpdatedMessage,
  PermissionPromptDraft,
  Notice,
  TaskCreatedMessage,
  TaskListEntry,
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
  type SuggestionOutcome,
} from "./ordinaryDraftStore";
import type { HistoryRequestKind, TaskState, UndoPending } from "./types";
import { makeTaskState } from "./types";
import {
  applyAgentUsage,
  applyTaskControl,
  updatesComposer,
  hasHistoryBoundary,
  assertHistorySync,
  frameOrigin,
  isFullHistoryReplay,
  historyBusy,
  stagesHistoryReplay,
  reduceTaskEventIn,
  reduceUnconfirmedUserMessageIn,
  acknowledgeRecoveredDrafts as acknowledgeTaskRecoveredDrafts,
  appendRecoveredDraft,
  enqueueHistoryRequest,
  settleHistoryRequestError,
  taskStateFromCreated,
  taskStateFromEntry,
  type HistoryBoundaryEvent,
  insertOptimisticUserInput,
  optimisticRowIndex,
} from "./taskFrames";
import {
  loadingView,
  placeOptimisticAfterHistory,
  seedRetainedTask,
  stashInvalidatedBy,
  stashOf,
  type StashedHistory,
} from "./historyReplayReset";
import { deepFreeze } from "./testing/deepFreeze";
import { WriteBatch } from "./writeBatch";
import {
  displayedSendContent,
  isPendingSend,
  outbox,
  type OutboxEntry,
} from "./outbox";
import {
  canonicalUserTextFromContentAndMeta,
  canonicalUserTextFromDisplayMessage,
  submissionIdentities,
  browserSubmissionNonce,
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
  type DraftFlushTrigger,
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
  readBrowserRoute,
  parseTaskId,
  type TaskHref,
  type TaskRouteFields,
  routeHref,
  taskPath,
} from "./routing";

const IMAGE_OUTBOX_WRITE_ERROR =
  "Could not send: browser storage is full or unavailable. Free storage and send again.";

function buildContentBlocks(text: string, images?: readonly DraftImage[]) {
  return [
    ...(text ? [{ type: "text", text }] : []),
    ...(images ?? []).map(({ id }) => ({ type: "draft_image", id })),
  ];
}

function bindDraftRecovery(tid: number, text: string): string | undefined {
  const recovery = outbox
    .byTid(tid)
    .find((entry) => entry.recoveredDraft !== undefined);
  if (!recovery || recovery.recoveredDraft === text) return recovery?.nonce;
  const entry = {
    ...recovery,
    nonce: crypto.randomUUID(),
    recoveredDraft: text,
  };
  outbox.add(entry);
  return entry.nonce;
}

function stageSubmissionRecovery(
  entry: OutboxEntry,
  draft: string | undefined,
) {
  const attachments = (entry.content as ContentBlock[]).some(
    (block) => block.type === "image" || block.type === "draft_image",
  );
  const recovery: OutboxEntry[] = [];
  if (attachments) recovery.push({ ...entry, cancelledWithAttachments: true });
  if (draft !== undefined) {
    recovery.push({
      tid: entry.tid,
      nonce: attachments ? crypto.randomUUID() : entry.nonce,
      content: [],
      createdAt: entry.createdAt,
      recoveredDraft: draft,
    });
  }
  if (recovery.length > 0) outbox.add(...recovery);
  else outbox.remove(entry.nonce);
}

function assertNeverDraftEffect(effect: never): never {
  throw new Error(`Unexpected draft effect: ${JSON.stringify(effect)}`);
}

export type { ProjectInfo, WorkspaceInfo } from "./generated/protocol";

export type { AgentInfoEntry, EntryPointInfo } from "./draftReconciler";

export type TypeInfo = import("./generated/protocol").TypeInfoEntry;

export type DraftLifecycle =
  | "idle"
  | "creating"
  | "present"
  | "deleting"
  | "submitting";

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
  waiting?: boolean;
  textLocked?: boolean;
}

export interface UnresolvedDraftView extends DraftViewBase {
  kind: "unresolved";
  remoteTid: null;
}

export interface DraftViewSnapshot extends DraftViewBase {
  kind: "resolved";
  imageInputUnavailable?: string;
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
  onRemoveAttachment: (id: string) => void;
  onEntryPointChange: (entryPoint: string) => void;
  onAgentChange: (agent: string) => void;
  onSubmit: (text: string, images: readonly DraftImage[]) => void;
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
  taskSettings: ReadonlyMap<number, TaskPanelSettings>;
  taskPrompts: Readonly<Record<number, TaskPromptsMessage>>;
  requestTaskSettings: (tid: number) => void;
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
  connected: boolean;
  connectionStatus: ConnectionStatus;
  signedOut: boolean;
  tasksLoaded: boolean;
  canActivateSuggestion: (uuid: string, fill: boolean) => boolean;
  send: (uuid: string, text: string, images?: readonly DraftImage[]) => boolean;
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
  acknowledgeRecoveredDrafts: (tid: number, throughSeq: number) => void;
  pendingTitleSaves: ReadonlySet<number>;
  setTaskTitle: (
    tid: number,
    title: string,
    onResult: (success: boolean) => void,
  ) => void;
  setArchived: (tid: number, archived: boolean) => void;
  saveDraft: (tid: number, draft: string, trigger: DraftSaveTrigger) => boolean;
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
  sendAskUserResponse: (
    tid: number,
    toolUseId: string,
    content: string,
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
  sendPermissionPromptCancelTimeout: (tid: number, toolUseId: string) => void;
  sendPermissionPromptResponse: (
    tid: number,
    toolUseId: string,
    content: string,
  ) => void;
  editMessage: (tid: number, uuid: string, content: string) => void;
  sendSuggestionOutcome: (
    tid: number,
    outcome: SuggestionOutcome,
    sentText: string,
  ) => void;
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

type DraftUpdatedReceipt =
  | { readonly kind: "own" }
  | { readonly kind: "ordinary" }
  | { readonly kind: "controlled"; readonly owner: ControlledDraftOwner };

function sameControlledDraftOwner(
  left: ControlledDraftOwner,
  right: ControlledDraftOwner,
) {
  return left.editorId === right.editorId && left.lifetime === right.lifetime;
}

function mintCompositionId(): CompositionId {
  return `composition:${crypto.randomUUID()}`;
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
  composerResetToken: number,
  editText: (editorId: EditorId, text: string) => void,
  removeAttachment: (editorId: EditorId, id: string) => void,
  dispatch: (event: DraftEvent) => void,
  submit: (editorId: EditorId, images: readonly DraftImage[]) => void,
  preview: Pick<
    DraftViewSnapshot,
    "prompts" | "requestPrompts" | "imageInputUnavailable"
  >,
): DraftViewSnapshot {
  const form =
    editor.desired.kind === "none"
      ? { text: "", title: "", ...editor.defaults }
      : editor.desired;
  const lifecycle: DraftLifecycle =
    editor.desired.kind === "submitting"
      ? "submitting"
      : editor.remote.kind === "creating"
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
    text:
      editor.desired.kind === "editing"
        ? (editor.desired.send?.text ?? form.text)
        : form.text,
    entryPoint: entryPoint ?? "",
    agent: agent ?? "",
    agentResolving,
    usesStoppedSelection: !usesDraftSelection(editor.remote),
    lifecycle,
    disabled,
    waiting:
      editor.desired.kind === "editing" && editor.desired.send !== undefined,
    textLocked:
      disabled ||
      !textAllowed ||
      (editor.desired.kind === "editing" && editor.desired.send !== undefined),
    metadataReady,
    submitReady,
    composerResetToken,
    onTextChange: (text) => {
      if (
        disabled ||
        !textAllowed ||
        (editor.desired.kind === "editing" && editor.desired.send)
      )
        return;
      editText(editorId, text);
    },
    onRemoveAttachment: (id) => {
      if (
        disabled ||
        (editor.desired.kind === "editing" && editor.desired.send)
      )
        return;
      removeAttachment(editorId, id);
    },
    onEntryPointChange: (entryPoint) => {
      if (disabled || !metadataReady) return;
      dispatch({ type: "change-entry-point", editorId, entryPoint });
    },
    onAgentChange: (agent) => {
      if (disabled || !metadataReady) return;
      dispatch({ type: "change-agent", editorId, agent });
    },
    onSubmit: (_text, images) => {
      if (disabled || !submitReady) return;
      submit(editorId, images);
    },
  };
}

/** Snapshot entry shape shared by tasks_list and task_updated messages. */
export type TaskSnapshotEntry = TaskListEntry;

export function taskObservationFromEntry(
  entry: Pick<
    TaskSnapshotEntry,
    "tid" | "alive" | "agent_bound" | "isProcessing"
  > &
    Partial<
      Pick<
        TaskSnapshotEntry,
        "draft" | "entry_point" | "agent_name" | "status" | "overrides"
      >
    >,
  hasKnownMessages: boolean,
): TaskObservation {
  const observation: TaskObservation = { tid: entry.tid };
  if (
    Object.prototype.hasOwnProperty.call(entry, "draft") &&
    typeof entry.draft === "string"
  )
    observation.text = entry.draft;
  if (
    Object.prototype.hasOwnProperty.call(entry, "entry_point") &&
    typeof entry.entry_point === "string"
  )
    observation.entryPoint = entry.entry_point;
  if (
    Object.prototype.hasOwnProperty.call(entry, "agent_name") &&
    typeof entry.agent_name === "string"
  )
    observation.agent = entry.agent_name;
  if (entry.status !== undefined) observation.status = entry.status;
  if (entry.overrides !== undefined) observation.overrides = entry.overrides;
  observation.alive = entry.alive;
  observation.agentBound = entry.agent_bound;
  observation.isProcessing = entry.isProcessing;
  observation.hasMessages = hasKnownMessages;
  return observation;
}

export function projectDraftTask(
  task: TaskState | undefined,
  tid: number,
  form: ProjectedDraftForm,
): TaskState {
  if (!task) throw new Error(`Draft projection requires task ${tid}`);
  const title = hasDraftTitle(form.title)
    ? form.title
    : projectedTitle(form.text);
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
  return text.trim().split("\n")[0]?.slice(0, 100) || undefined;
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
    draftRev: live.draftRev,
    outbox: live.outbox,
    publishedReplay: {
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
    task.messages.length !== 0 ||
    task.isProcessing ||
    task.alive ||
    !task.entryPoint
  )
    return null;
  return {
    workspace: task.workspace,
    projectPath: task.projectPath,
    tid: task.tid,
    text: task.serverDraft ?? "",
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

function useTaskPublication() {
  const [store] = useState(() => new TaskStore());
  const operations = useMemo(() => {
    const publishState = (state: TaskState) => {
      const ordered = isFullHistoryReplay(state)
        ? placeOptimisticAfterHistory(state)
        : state;
      return import.meta.env.DEV || import.meta.env.MODE === "test"
        ? deepFreeze(ordered)
        : ordered;
    };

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
          published.draftRev !== draft.draftRev ||
          published.outbox !== draft.outbox ||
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

    const commitTasks = (entries: Map<string, TaskState>) => {
      for (const [uuid, state] of entries) {
        assertHistorySync(state);
        liveStates.set(uuid, state);
        sealTask(uuid);
      }
      store.publish(
        Array.from(entries, ([uuid, state]) => [uuid, publishState(state)]),
        "always",
      );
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

export function useTaskManager(
  addToast: (
    level: "info" | "warning" | "error" | "alert",
    message: string,
  ) => void,
  controlledImageStore?: ControlledImageStore,
  draftImageUploads?: DraftImageUploads,
): TaskManager {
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
    clearTasks,
    publishDirtyTasks,
    getPublishedTask,
  } = useTaskPublication();
  const [ordinaryDraftStore] = useState(() =>
    createOrdinaryDraftStore((uuid, ordinaryDraftPresent) => {
      const task = liveStates.get(uuid);
      if (task && task.ordinaryDraftPresent !== ordinaryDraftPresent)
        commitTask(uuid, { ...task, ordinaryDraftPresent }, "if-present");
    }),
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
    (destination: ReturnType<typeof parseRoute>, replace?: boolean) => {
      const href = routeHref(destination);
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
  const unsendRequestsRef = useRef(new Map<string, string>());
  const historyChannelRef = useRef(new HistoryChannel());
  const stashedHistoryRef = useRef(new Map<number, StashedHistory>());
  const deletedHistoryRequestsRef = useRef(
    new Map<number, { outstanding: number; started: boolean }>(),
  );
  const outboxReplayedEpochRef = useRef<number | null>(null);
  const outboxAttemptedNoncesRef = useRef(new Set<string>());
  const tasksListEpochRef = useRef<number | null>(null);
  const tasksListAcceptedTidsRef = useRef(new Set<number>());
  const tasksListPhaseRef = useRef<"awaiting" | "receiving" | "complete">(
    "awaiting",
  );
  const [draftStore] = useState(createDraftStore);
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
  const saveRuntimeRef = useRef(
    new Map<
      number,
      {
        editorId: EditorId;
        formVersion: number;
        handle: ReturnType<typeof setTimeout>;
      }
    >(),
  );
  const createTokenRef = useRef(0);
  const correlationToEditorRef = useRef(new Map<string, EditorId>());
  const submissionCorrelationToEditorRef = useRef(new Map<string, EditorId>());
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

  const rebuildDraftIndexes = useCallback(
    (state: DraftState) => {
      const previousOwners = controlledOwnerByTidRef.current;
      const nextOwners = new Map<number, ControlledDraftOwner>();
      correlationToEditorRef.current.clear();
      submissionCorrelationToEditorRef.current.clear();
      tombstoneTidToEditorRef.current.clear();
      for (const editorId of Object.keys(state.editors) as EditorId[]) {
        const { remote, desired } = getEditor(state, editorId);
        if (remote.kind === "creating") {
          correlationToEditorRef.current.set(remote.correlationId, editorId);
        }
        if (desired.kind === "submitting") {
          const { attempt } = desired;
          if (attempt.delivery === "atomic-create") {
            correlationToEditorRef.current.set(attempt.correlationId, editorId);
          } else {
            submissionCorrelationToEditorRef.current.set(
              attempt.messageCorrelationId,
              editorId,
            );
          }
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
          const uuid = tidToUuid.get(remote.tid);
          if (uuid) ordinaryDraftStore.retire(uuid);
        }
        if (remote.kind === "deleting") {
          tombstoneTidToEditorRef.current.set(remote.tid, editorId);
        }
      }
      controlledOwnerByTidRef.current = nextOwners;
    },
    [ordinaryDraftStore],
  );

  const removeTaskIdentity = useCallback(
    (tid: number) => {
      const uuid = tidToUuid.get(tid);
      if (uuid === undefined) return;
      removeTask(uuid);
      ordinaryDraftStore.retire(uuid);
      tidToUuid.delete(tid);
    },
    [ordinaryDraftStore, removeTask],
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
    ) =>
      draftImageUploads?.view(tid, list, new Set()) ?? {
        persisted: list.images,
        pending: [],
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
      const updated = projectDraftTask(task, tid, form);
      if (updated !== task) commitTask(updated.uuid, updated);
    },
    [commitTask],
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
      const resume = candidate?.history.historyCheckpoint;
      const budget =
        maxEvents ??
        historyRequestBudget(
          candidate ? { ...task, ...candidate.history } : task,
        ) ??
        config.initial_events;
      const requested = enqueueHistoryRequest(
        { ...task, historyWindowRequest: budget },
        resume ? "resume" : kind,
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
    [],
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

  const flushOutbox = useCallback(
    (tid: number, inHand?: OutboxEntry) => {
      const entries = outbox.byTid(tid);
      const pending = entries.filter(isPendingSend);
      if (inHand && !entries.some(({ nonce }) => nonce === inHand.nonce))
        pending.push(inHand);
      const eligible = pending.filter(
        (entry) => !outboxAttemptedNoncesRef.current.has(entry.nonce),
      );
      if (
        !eligible.length ||
        !historyConfigRef.current ||
        !requestTaskHistory(tid)
      )
        return;

      for (const entry of eligible) {
        if (
          !connRef.current?.sendMessage(
            tid,
            entry.content as ContentBlock[],
            entry.nonce,
          )
        )
          break;
        outboxAttemptedNoncesRef.current.add(entry.nonce);
      }
    },
    [requestTaskHistory],
  );

  const sendMessageAttempt = useCallback(
    (
      tid: number,
      content: ContentBlock[],
      nonce: string,
      options?: { attachmentNames?: string[] },
    ) => {
      const createdAt = Date.now();
      const stored = outbox.add({
        tid,
        nonce,
        content,
        createdAt,
        ...options,
      });
      if (!stored && content.some((block) => block.type === "draft_image")) {
        return;
      }
      flushOutbox(tid, { tid, nonce, content, createdAt, ...options });
      return { stored };
    },
    [flushOutbox],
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
      | { kind: "recovered-draft"; tid: number; recoveryNonce: string }
      | { kind: "resume"; tid: number }
      | {
          kind: "draft";
          editorId: EditorId;
          tid: number;
          recoveryNonce?: string;
        }
      | {
          kind: "panel-settings";
          tid: number;
          field: "overrides" | "agent" | "taskType";
        }
      | {
          kind: "panel-title";
          tid: number;
          onResult: (success: boolean) => void;
        }
    >(),
  );
  const saveDraft = useCallback(
    (tid: number, draft: string, trigger: DraftSaveTrigger) => {
      const recoveryNonce = bindDraftRecovery(tid, draft);
      const task = findByTid(tid);
      if (!task?.capabilities?.draft) return false;
      let sent: boolean | undefined;
      if (recoveryNonce !== undefined) {
        const id = crypto.randomUUID();
        writeOwnersRef.current.set(id, {
          kind: "recovered-draft",
          tid,
          recoveryNonce,
        });
        sent = connRef.current?.saveDraft(tid, draft, trigger, id);
      } else {
        sent = connRef.current?.saveDraft(tid, draft, trigger);
      }
      if (task.status === "pending" && task.messages.length === 0) {
        const title = draft.trim().split("\n")[0]?.slice(0, 100) || undefined;
        if (title !== task.title) commitTask(task.uuid, { ...task, title });
      }
      return sent ?? false;
    },
    [commitTask],
  );

  const showServerError = useCallback((message: string, tid?: number) => {
    console.error("Server error:", message, "tid:", tid);
    setServerError({ message, tid });
  }, []);

  const mergeRecoveredDraft = useCallback(
    (task: TaskState, text: string): string | undefined => {
      const current =
        ordinaryDraftStore.read(task.uuid) ?? task.serverDraft ?? "";
      const draft = text
        ? current
          ? `${current}\n\n${text}`
          : text
        : undefined;
      ordinaryDraftStore.ensure(task.uuid, draft ?? current);
      return draft;
    },
    [ordinaryDraftStore],
  );

  const sendRealTask = useCallback(
    (uuid: string, text: string, images?: readonly DraftImage[]) => {
      const task = liveStates.get(uuid);
      if (!task || task.tid === null) {
        throw new Error(`Cannot send to missing real task ${uuid}`);
      }
      const { tid } = task;
      const content = buildContentBlocks(text, images);
      const displayContent = displayedSendContent(content);
      const nonce = crypto.randomUUID();
      const sent = sendMessageAttempt(tid, content, nonce, {
        attachmentNames: images?.map(({ name }) => name),
      });
      if (!sent) {
        const draft = mergeRecoveredDraft(task, text);
        if (draft !== undefined) {
          ordinaryDraftStore.write(uuid, draft);
          ordinaryDraftStore.save(uuid, (text) =>
            saveDraft(tid, text, "recovery"),
          );
        }
        showServerError(IMAGE_OUTBOX_WRITE_ERROR, tid);
        return false;
      }
      const current = liveStates.get(uuid)!;
      const updated = insertOptimisticUserInput(
        {
          ...current,
          isProcessing: true,
          suggestionTraceId: undefined,
        },
        {
          id: browserSubmissionMessageId(nonce),
          nonce,
          content: displayContent,
          outboxWriteFailed: !sent.stored,
        },
      );
      commitTask(uuid, updated);
      return true;
    },
    [
      sendMessageAttempt,
      mergeRecoveredDraft,
      ordinaryDraftStore,
      saveDraft,
      showServerError,
      commitTask,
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
              effect.content
                ? buildContentBlocks(effect.content.text, effect.content.images)
                : undefined,
              effect.agent,
              effect.correlationId,
            );
            break;
          }

          case "ensure-draft-save": {
            const existing = saveRuntimeRef.current.get(effect.tid);
            if (
              existing &&
              existing.editorId === effect.editorId &&
              existing.formVersion === effect.formVersion
            )
              break;
            if (existing) clearTimeout(existing.handle);
            const handle = setTimeout(() => {
              const current = saveRuntimeRef.current.get(effect.tid);
              if (
                !current ||
                current.editorId !== effect.editorId ||
                current.formVersion !== effect.formVersion ||
                current.handle !== handle
              )
                return;
              saveRuntimeRef.current.delete(effect.tid);
              const result = applyDraftEvent({
                type: "save-timer-due",
                editorId: effect.editorId,
                tid: effect.tid,
                formVersion: effect.formVersion,
              });
              executeDraftEffectsRef.current(result.effects);
            }, effect.delayMs);
            saveRuntimeRef.current.set(effect.tid, {
              editorId: effect.editorId,
              formVersion: effect.formVersion,
              handle,
            });
            break;
          }

          case "cancel-draft-save": {
            const existing = saveRuntimeRef.current.get(effect.tid);
            if (
              existing &&
              existing.editorId === effect.editorId &&
              existing.formVersion === effect.formVersion
            ) {
              clearTimeout(existing.handle);
              saveRuntimeRef.current.delete(effect.tid);
            }
            break;
          }

          case "write-field": {
            const { tid, field, value, id, editorId } = effect;
            const recoveryNonce =
              field === "text" ? bindDraftRecovery(tid, value) : undefined;
            writeOwnersRef.current.set(id, {
              kind: "draft",
              editorId,
              tid,
              recoveryNonce,
            });
            const conn = connRef.current;
            switch (field) {
              case "text":
                conn?.saveDraft(tid, value, effect.trigger, id);
                break;
              case "title":
                conn?.setTaskTitle(tid, value, id);
                break;
            }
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
            saveDraft(effect.tid, "", "controlled_clear");
            const list = findByTid(effect.tid)?.serverDraftImages;
            if (list) {
              for (const { id } of taskAttachmentView(effect.tid, list)
                .persisted)
                draftImageUploads!.remove(effect.tid, id, list);
            }
            break;
          }

          case "restore-started-draft": {
            const task = findByTid(effect.tid);
            if (task) {
              ordinaryDraftStore.ensure(task.uuid, effect.text);
              ordinaryDraftStore.write(task.uuid, effect.text);
              ordinaryDraftStore.save(task.uuid, (draft) =>
                saveDraft(effect.tid, draft, "restore_started_draft"),
              );
            }
            break;
          }

          case "project-draft":
            projectDraft(effect.tid, effect.form);
            break;

          case "delete-task": {
            const uuid = tidToUuid.get(effect.tid);
            if (uuid !== undefined) unpublishTask(uuid);
            const editor = getEditor(draftStore.state, effect.editorId);
            returnFromDeletedDraft(editor.project, effect.tid);
            connRef.current?.deleteTask(effect.tid);
            break;
          }

          case "send-first-message": {
            requestTaskHistory(effect.tid);
            const { text, images } = effect.content;
            const sent = sendMessageAttempt(
              effect.tid,
              buildContentBlocks(text, images),
              effect.messageCorrelationId,
              { attachmentNames: images.map(({ name }) => name) },
            );
            if (!sent) {
              executeDraftEffectsRef.current(
                applyDraftEvent({
                  type: "submission-rejected",
                  editorId: effect.editorId,
                  tid: effect.tid,
                  reason: IMAGE_OUTBOX_WRITE_ERROR,
                }).effects,
              );
            }
            break;
          }

          default:
            assertNeverDraftEffect(effect);
        }
      }
    },
    [
      applyDraftEvent,
      draftImageUploads,
      taskAttachmentView,
      draftStore,
      returnFromDeletedDraft,
      ordinaryDraftStore,
      projectDraft,
      saveDraft,
      showServerError,
      sendMessageAttempt,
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
      capabilities: TaskCreatedMessage["capabilities"],
      desired: Exclude<
        ReturnType<typeof getEditor>["desired"],
        { kind: "none" }
      >,
    ) => {
      if (desired.entryPoint === null)
        throw new Error("Created draft requires an entry point");
      const submitting = desired.kind === "submitting";
      const title = submitting
        ? undefined
        : hasDraftTitle(desired.title)
          ? desired.title
          : projectedTitle(desired.text);
      const base = makeTaskState(
        tid,
        false,
        false,
        title,
        submitting,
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
        agentName,
        capabilities,
        everLoaded: submitting,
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
      const submittingEditorId = nonce
        ? (submissionCorrelationToEditorRef.current.get(nonce) ??
          correlationToEditorRef.current.get(nonce))
        : undefined;
      const effects = editorId
        ? applyDraftEvent(
            editorId === submittingEditorId
              ? { type: "submission-accepted", editorId, tid }
              : {
                  type: "task-observed",
                  editorId,
                  observation: { tid, hasMessages: true },
                },
          ).effects
        : [];
      const uuid = tidToUuid.get(tid);
      if (!uuid) {
        executeDraftEffectsRef.current(effects);
        return;
      }
      const prev = liveStates.get(uuid) ?? {
        ...makeTaskState(tid, true),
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
        msg.type === "cydo/boundary_patch" ? [] : observeTaskMessage(tid);
      const uuid = tidToUuid.get(tid);
      if (!uuid) {
        executeDraftEffectsRef.current(effects);
        return;
      }
      const prev = liveStates.get(uuid) ?? {
        ...makeTaskState(tid, true),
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
        msg.consumed_as === "cancelled"
      ) {
        if (msg.correlation_id) {
          recoveredDraft = unsendRequestsRef.current.get(msg.correlation_id);
          if (recoveredDraft !== undefined)
            unsendRequestsRef.current.delete(msg.correlation_id);
        }
      }
      if (recoveredDraft !== undefined) {
        // An image-only confirmation can arrive after its bubble is gone.
        const next =
          recoveredDraft.trim() === ""
            ? { ...updated }
            : appendRecoveredDraft(updated, recoveredDraft);
        if (!stagesHistoryReplay(updated)) commitTask(uuid, next);
        else markDirty(dirty, uuid, next);
      } else markDirty(dirty, uuid, updated);
      executeDraftEffectsRef.current(effects);
    },
    [observeTaskMessage, commitTask],
  );

  const handleDraftUpdatedMessage = useCallback(
    (msg: DraftUpdatedMessage, receipt: DraftUpdatedReceipt) => {
      const { tid, text } = msg;
      const task = findByTid(tid);
      if (!task) return;
      const updated = applyTaskControl(task, msg);
      liveStates.set(task.uuid, updated);

      let result: ReturnType<typeof applyDraftEvent> | undefined;
      if (
        updatesComposer(msg) &&
        !tombstoneTidToEditorRef.current.has(tid) &&
        receipt.kind !== "own"
      ) {
        const owner = controlledOwnerByTidRef.current.get(tid);
        if (
          owner &&
          (receipt.kind === "ordinary" ||
            sameControlledDraftOwner(owner, receipt.owner))
        ) {
          result = applyDraftEvent({
            type: "task-observed",
            editorId: owner.editorId,
            observation: { tid, text },
          });
        } else if (receipt.kind === "ordinary") {
          ordinaryDraftStore.applyRemote(task.uuid, {
            old_draft: task.serverDraft ?? "",
            new_draft: text,
          });
        }
      }

      commitTask(
        task.uuid,
        {
          ...updated,
          ordinaryDraftPresent: ordinaryDraftStore.presence(task.uuid),
        },
        "if-present",
      );
      if (result) executeDraftEffects(result.effects);
    },
    [applyDraftEvent, executeDraftEffects, ordinaryDraftStore, commitTask],
  );

  const [taskPrompts, setTaskPrompts] = useState<
    Record<number, TaskPromptsMessage>
  >({});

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
    (entry: TaskSnapshotEntry) => {
      const existing = findByTid(entry.tid);
      const observation = taskObservationFromEntry(
        entry,
        (existing?.messages.length ?? 0) > 0,
      );
      const tombstoneEditorId = tombstoneTidToEditorRef.current.get(entry.tid);
      const effects: DraftEffect[] = [];
      if (tombstoneEditorId) {
        const released = releaseTombstonedActivity(
          tombstoneEditorId,
          observation,
        );
        if (!released) return null;
        effects.push(...released);
      }
      const stash =
        entry.status === "importable"
          ? undefined
          : stashedHistoryRef.current.get(entry.tid);
      stashedHistoryRef.current.delete(entry.tid);
      const updated = taskStateFromEntry(
        entry,
        stash ? undefined : existing,
        stash?.carried.uuid ?? tidToUuid.get(entry.tid),
      );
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
        invalidateTaskPrompts((tid) => tid === entry.tid);
      }
      const settings = taskSettingsRef.current.get(entry.tid);
      if (settings) {
        const edit = observeTaskType(
          observeAgent(
            observe(settings.edit, updated.overrides ?? {}),
            updated.agentName ?? "",
          ),
          updated.taskType ?? "",
        );
        if (defaultsChanged || edit !== settings.edit)
          updateTaskSettings(entry.tid, {
            ...settings,
            defaults: defaultsChanged ? undefined : settings.defaults,
            loadingIdentity: defaultsChanged
              ? loadingIdentity
              : settings.loadingIdentity,
            edit,
          });
      }
      bindTaskUuid(entry.tid, updated.uuid);
      const owner = controlledOwnerByTidRef.current.get(entry.tid);
      if (owner) {
        ordinaryDraftStore.retire(updated.uuid, false);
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
        ordinaryDraftPresent: ordinaryDraftStore.presence(updated.uuid),
      };
      return {
        updated: stash ? (ensureHistory(seeded, "") ?? seeded) : seeded,
        effects,
      };
    },
    [
      applyDraftEvent,
      bindTaskUuid,
      ensureHistory,
      ordinaryDraftStore,
      releaseTombstonedActivity,
      invalidateTaskPrompts,
      updateTaskSettings,
    ],
  );

  const recoverSubmission = useCallback(
    (
      editorId: EditorId,
      tid?: number,
      receipt?: Extract<ControlMessage, { type: "cydo/submission_rejected" }>,
      reason?: string,
    ) => {
      const { desired, remote, observed } = getEditor(
        draftStore.state,
        editorId,
      );
      if (desired.kind !== "submitting") {
        if (remote.kind === "creating" && tid === undefined)
          executeDraftEffects(
            applyDraftEvent({
              type: "submission-rejected",
              editorId,
              reason,
              errorField: receipt?.error_field,
            }).effects,
          );
        return false;
      }
      const boundTid = remote.kind === "present" ? remote.tid : undefined;
      if (tid !== boundTid)
        throw new Error("Submission rejection has the wrong task ID");
      const { attempt } = desired;
      if (remote.kind === "present") {
        const nonce =
          attempt.delivery === "atomic-create"
            ? attempt.correlationId
            : attempt.messageCorrelationId;
        const existing = outbox
          .byTid(remote.tid)
          .find((entry) => entry.nonce === nonce && isPendingSend(entry));
        if (receipt?.kind === "task_unavailable") {
          if (existing) outbox.remove(nonce);
        } else {
          const draft =
            observed.text !== desired.text ? desired.text : undefined;
          if (existing || desired.images.length > 0 || draft !== undefined) {
            stageSubmissionRecovery(
              existing ?? {
                tid: remote.tid,
                nonce,
                content: buildContentBlocks(desired.text, desired.images),
                createdAt: Date.now(),
              },
              draft,
            );
          }
        }
      }
      executeDraftEffects(
        applyDraftEvent({
          type: "submission-rejected",
          editorId,
          tid,
          reason,
          errorField: receipt?.error_field,
        }).effects,
      );
      return desired;
    },
    [applyDraftEvent, draftStore, executeDraftEffects],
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
        case "task_write_result": {
          const owner = writeOwnersRef.current.get(msg.correlation_id);
          if (!owner || owner.tid !== msg.tid)
            throw new Error(`Unknown task write result: ${msg.correlation_id}`);
          writeOwnersRef.current.delete(msg.correlation_id);
          if (
            msg.error === undefined &&
            "recoveryNonce" in owner &&
            owner.recoveryNonce !== undefined
          )
            outbox.acknowledgeDraft(msg.tid, owner.recoveryNonce);
          switch (owner.kind) {
            case "prompt-draft": {
              const task = findByTid(msg.tid);
              if (task && msg.error === undefined) {
                const updated = acknowledgePromptDraft(
                  task,
                  msg.correlation_id,
                );
                if (updated !== task)
                  commitTask(task.uuid, updated, "if-present");
              }
              break;
            }
            case "resume":
              if (msg.error !== undefined) showServerError(msg.error, msg.tid);
              break;
            case "recovered-draft":
              break;
            case "draft":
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
              break;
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
              break;
            }
            case "panel-title":
              setPendingTitleSaves((pending) => {
                const next = new Set(pending);
                next.delete(owner.tid);
                return next;
              });
              owner.onResult(msg.error === undefined);
              if (msg.error !== undefined) showServerError(msg.error, msg.tid);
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
                entryPoint: msg.default_task_type || "",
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
          const workspace = msg.workspace || "";
          const projectPath = msg.project_path || "";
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
                msg.capabilities,
                desired,
              );
            }
            if (
              desired.kind === "submitting" &&
              desired.attempt.delivery === "atomic-create"
            ) {
              const task = findByTid(tid)!;
              commitTask(task.uuid, enqueueHistoryRequest(task, "replace"));
            }
            executeDraftEffects(result.effects);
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
          const t = taskStateFromCreated(msg);
          bindTaskUuid(tid, t.uuid);
          commitTask(t.uuid, t);
          break;
        }
        case "tasks_list": {
          const ingestStart = performance.now();
          const epoch = openConnectionEpochRef.current;
          if (!isCurrentOpenEpoch(epoch))
            throw new Error("Tasks list arrived outside an open connection");
          if (typeof msg.complete !== "boolean" || !Array.isArray(msg.tasks))
            throw new Error("Invalid tasks list packet");
          if (tasksListPhaseRef.current === "complete")
            throw new Error("Tasks list arrived after completion");

          const packetTids = new Set<number>();
          for (const rawEntry of msg.tasks as unknown[]) {
            if (typeof rawEntry !== "object" || rawEntry === null)
              throw new Error("Invalid tasks list entry");
            const entry = rawEntry as Partial<TaskListEntry>;
            const tid = entry.tid;
            const childCount = entry.child_count;
            if (
              typeof tid !== "number" ||
              !Number.isSafeInteger(tid) ||
              tid <= 0 ||
              typeof childCount !== "number" ||
              !Number.isSafeInteger(childCount) ||
              childCount < 0 ||
              typeof entry.alive !== "boolean" ||
              typeof entry.resumable !== "boolean" ||
              typeof entry.browse_only !== "boolean" ||
              typeof entry.agent_bound !== "boolean" ||
              typeof entry.isProcessing !== "boolean"
            )
              throw new Error("Invalid tasks list entry");
            if (
              packetTids.has(tid) ||
              tasksListAcceptedTidsRef.current.has(tid)
            )
              throw new Error("Tasks list contains a duplicate tid");
            packetTids.add(tid);
          }
          for (const tid of packetTids)
            tasksListAcceptedTidsRef.current.add(tid);

          const updates = new Map<string, TaskState>();
          const effects: DraftEffect[] = [];
          for (const entry of msg.tasks) {
            const result = applyTaskSnapshotEntry(entry);
            if (!result) continue;
            updates.set(result.updated.uuid, result.updated);
            effects.push(...result.effects);
          }
          commitTasks(updates);
          executeDraftEffects(effects);
          if (msg.complete) {
            stashedHistoryRef.current.clear();
            tasksListPhaseRef.current = "complete";
            tasksListEpochRef.current = epoch;
            setTasksListEpoch(epoch);
          } else {
            tasksListPhaseRef.current = "receiving";
          }
          performance.measure("cydo:tasks-list:ingest", { start: ingestStart });
          if (msg.complete) performance.mark("cydo:tasks-list:complete");
          break;
        }
        case "task_settings": {
          const task = findByTid(msg.tid);
          if (
            task?.agentName !== msg.agent_name ||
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
        case "task_updated": {
          const { tid, status, error } = msg.task;
          const previousStatus = findByTid(tid)?.status;
          const result = applyTaskSnapshotEntry(msg.task);
          if (!result) break;
          const { updated, effects } = result;
          commitTask(updated.uuid, updated);
          executeDraftEffects(effects);
          const owner = controlledOwnerByTidRef.current.get(tid);
          if (!owner) break;
          const { desired } = getEditor(draftStore.state, owner.editorId);
          if (
            desired.kind === "submitting" &&
            status === "failed" &&
            previousStatus !== "failed"
          ) {
            recoverSubmission(owner.editorId, tid, undefined, error);
          }
          break;
        }
        case "cydo/submission_duplicate": {
          const task = findByTid(msg.tid);
          if (!task) break;
          const updated = applyTaskControl(task, msg);
          if (updated !== task) commitTask(task.uuid, updated);
          break;
        }
        case "cydo/submission_rejected": {
          // Only the live submission receipt recovers a draft. History
          // diagnostics are display events and never settle the outbox.
          const { correlation_id, tid, kind, reason, attachment } = msg;
          const task = tid === undefined ? undefined : findByTid(tid);
          const updated = task && applyTaskControl(task, msg);
          if (task && updated && updated !== task)
            commitTask(task.uuid, updated);
          const attachmentError = (name?: string) =>
            `Could not send ${
              attachment === undefined
                ? "images"
                : (name ?? `image ${attachment + 1}`)
            }: ${reason}`;
          const editorId =
            submissionCorrelationToEditorRef.current.get(correlation_id) ??
            correlationToEditorRef.current.get(correlation_id);
          if (editorId) {
            const { desired } = getEditor(draftStore.state, editorId);
            const images =
              desired.kind === "submitting" ? desired.images : undefined;
            const display =
              kind === "attachment_rejected"
                ? attachmentError(
                    attachment === undefined
                      ? undefined
                      : images?.[attachment]?.name,
                  )
                : reason;
            const recovered = recoverSubmission(
              editorId,
              tid,
              msg,
              kind === "native_undo_refused" || kind === "session_ended"
                ? undefined
                : display,
            );
            if (recovered && kind === "session_ended")
              addToastRef.current("error", reason);
            break;
          }
          if (tid === undefined) break;
          const entry = outbox
            .byTid(tid)
            .find(
              (entry) => entry.nonce === correlation_id && isPendingSend(entry),
            );
          if (!entry) {
            const optimistic =
              task?.messages[optimisticRowIndex(task, correlation_id)];
            if (!optimistic) break;
            if (
              optimistic.outboxWriteFailed &&
              updated &&
              kind !== "task_unavailable"
            ) {
              const text = canonicalUserTextFromDisplayMessage(optimistic);
              if (text.trim())
                commitTask(updated.uuid, appendRecoveredDraft(updated, text));
            }
          } else if (task && kind !== "task_unavailable") {
            const text = canonicalUserTextFromContentAndMeta(
              entry.content as ContentBlock[],
            );
            const draft = mergeRecoveredDraft(task, text);
            stageSubmissionRecovery(entry, draft);
            if (draft !== undefined) {
              ordinaryDraftStore.write(task.uuid, draft);
              ordinaryDraftStore.save(task.uuid, (text) =>
                saveDraft(tid, text, "recovery"),
              );
            }
          } else {
            outbox.remove(correlation_id);
          }
          if (!task) break;
          if (kind === "session_ended") {
            addToastRef.current("error", reason);
            break;
          }
          if (kind === "attachment_rejected") {
            showServerError(
              attachmentError(
                attachment === undefined
                  ? undefined
                  : entry?.attachmentNames?.[attachment],
              ),
              tid,
            );
            break;
          }
          const hasDiagnostic =
            task.messages.some(
              (message) =>
                message.diagnostic?.subject === "Failed to submit message" &&
                canonicalUserTextFromDisplayMessage(message) === reason,
            ) ||
            [...task.blocks.values()].some(
              (block) =>
                block.type === "diagnostic" &&
                block.subject === "Failed to submit message" &&
                block.text === reason,
            );
          if (!hasDiagnostic) showServerError(reason, tid);
          break;
        }
        case "focus_hint": {
          const fromTid = msg.from_tid;
          const toTid = msg.to_tid;
          const expectedKey = `${fromTid}:${toTid}`;
          if (expectedFocusRef.current.delete(expectedKey)) break;
          if (
            tombstoneTidToEditorRef.current.has(fromTid) ||
            tombstoneTidToEditorRef.current.has(toTid)
          )
            break;
          const currentId = getActiveTaskId();
          const currentTid = currentId !== null ? parseInt(currentId, 10) : NaN;
          const matches =
            fromTid === 0
              ? currentId === null || isNaN(currentTid)
              : currentId === String(fromTid);
          const knownSource = fromTid === 0 || tidToUuid.has(fromTid);
          if (matches && knownSource && tidToUuid.has(toTid)) {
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
          const reset = applyTaskControl(t, msg);

          // Re-request history if this is the active task — the useEffect
          // won't re-fire because activeTaskId hasn't changed.
          let final = reset;
          if (
            String(tid) === getActiveTaskId() ||
            outbox.byTid(tid).some(isPendingSend)
          ) {
            const workspace =
              t.status === "importable"
                ? (readBrowserRoute().workspace ?? "")
                : "";
            final = requestHistory(reset, "replace", workspace) ?? reset;
          }

          commitTask(t.uuid, final, "if-present");
          if (final !== reset) flushOutbox(tid);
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
          commitTask(t0.uuid, t, "if-present");
          break;
        }
        case "task_prompts":
          setTaskPrompts((previous) => ({ ...previous, [msg.tid]: msg }));
          break;
        case "title_update": {
          const { tid, title } = msg;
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
        case "suggestion_trace": {
          const { tid } = msg;
          const t = findByTid(tid);
          if (!t) break;
          const updated = applyTaskControl(t, msg);
          commitTask(t.uuid, updated, "if-present");
          break;
        }
        case "task_deleted": {
          const { tid } = msg;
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
          draftImageUploads?.forgetTask(tid);
          if (
            tasksListPhaseRef.current !== "receiving" ||
            task ||
            editorId ||
            outbox.hasTask(tid)
          )
            outbox.removeForTask(tid);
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
            commitTask(task.uuid, applyTaskControl(task, msg), "if-present");
          executeDraftEffects(statusEffects);
          if (msg.turn_working_ts !== null)
            executeDraftEffects(observeTaskMessage(tid));
          break;
        }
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
          const { tid, output } = msg;
          const t = findByTid(tid);
          if (!t) break;
          const updated = applyTaskControl(t, msg);
          if (updated !== t) commitTask(t.uuid, updated);
          if (output) {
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
        case "draft_images_updated":
        case "agent_dialog":
        case "ask_user_question":
        case "ask_user_draft_updated":
        case "permission_draft_updated":
        case "permission_prompt_timeout_cancelled":
        case "permission_prompt": {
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
      currentDraftRouteProjectName,
      navigate,
      rememberRouteProject,
      returnFromDeletedDraft,
      taskRoute,
      executeDraftEffects,
      materializeDraftTask,
      draftStore,
      removeTaskIdentity,
      draftImageUploads,
      updateTaskSettings,
      invalidatePanelCatalog,
      applyTaskSnapshotEntry,
      ensureHistory,
      requestHistory,
      flushOutbox,
      recoverSubmission,
      mergeRecoveredDraft,
      ordinaryDraftStore,
      saveDraft,
      showServerError,
      isCurrentOpenEpoch,
      commitTask,
      commitTasks,
    ],
  );

  useEffect(() => {
    const localBuildId = readLocalBuildId();
    const conn = new Connection(localBuildId);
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
          receipt: DraftUpdatedReceipt;
        }
      | {
          kind: "control";
          msg: Exclude<ControlMessage, DraftUpdatedMessage>;
        };
    type BufferedMsg = BufferedPayload & { epoch: number };
    let buffer: BufferedMsg[] = [];
    let flushId: number | null = null;
    let flushTimerId: ReturnType<typeof setTimeout> | null = null;

    const flush = () => {
      flushId = null;
      if (flushTimerId !== null) {
        clearTimeout(flushTimerId);
        flushTimerId = null;
      }
      const batch = buffer;
      buffer = [];
      const dirty = new Set<string>();
      const historyTids = new Set<number>();
      for (const item of batch) {
        if (!isCurrentOpenEpoch(item.epoch)) continue;
        if ("tid" in item && deletedHistoryRequestsRef.current.has(item.tid))
          continue;
        if (item.kind === "draftUpdated")
          handleDraftUpdatedMessage(item.msg, item.receipt);
        else if (item.kind === "control") {
          const { msg } = item;
          handleControlMessage(dirty, msg);
          if ("tid" in msg && msg.tid !== undefined) historyTids.add(msg.tid);
          if (msg.type === "tasks_list")
            for (const entry of msg.tasks) historyTids.add(entry.tid);
          else if (msg.type === "task_updated") historyTids.add(msg.task.tid);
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
      publishDirtyTasks(dirty);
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
      if (document.hidden && buffer.length > 0) {
        cancelPendingFlush();
        flush();
      }
    };
    document.addEventListener("visibilitychange", onVisibilityChange);

    const flushPendingDraftSaves = (trigger: DraftFlushTrigger) => {
      for (const runtime of saveRuntimeRef.current.values()) {
        const result = applyDraftEvent({
          type: "flush",
          editorId: runtime.editorId,
          trigger,
        });
        executeDraftEffects(result.effects);
      }
    };
    const onPageHide = () => {
      flushPendingDraftSaves("controlled_pagehide");
    };
    if (typeof window !== "undefined")
      window.addEventListener("pagehide", onPageHide);

    const cancelDraftTimers = () => {
      for (const runtime of createRuntimeRef.current.values())
        clearTimeout(runtime.handle);
      for (const runtime of saveRuntimeRef.current.values())
        clearTimeout(runtime.handle);
      createRuntimeRef.current.clear();
      saveRuntimeRef.current.clear();
    };

    conn.onSessionEnded = () => {
      setSignedOut(true);
    };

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

    conn.onStatusChange = (status) => {
      setConnectionStatus(status);
      if (status === "disconnected") {
        connectionEpochRef.current++;
        openConnectionEpochRef.current = null;
        cancelPendingFlush();
        deletedHistoryRequestsRef.current.clear();
        writeOwnersRef.current.clear();
        setPendingTitleSaves(new Set());
        taskSettingsRef.current = new Map();
        setTaskSettings(taskSettingsRef.current);
        setWorkspacesReceived(false);
        historyConfigRef.current = undefined;
        for (const task of liveStates.values()) {
          if (task.tid === null) continue;
          const stash = stashOf(task);
          if (stash) stashedHistoryRef.current.set(task.tid, stash);
        }
        // Buffered frames are dropped with the closed epoch, but their stash
        // invalidations still apply because the reconnect stash crosses epochs.
        for (const item of buffer) {
          if (item.kind !== "control") continue;
          const tid = stashInvalidatedBy(item.msg);
          if (tid !== undefined) stashedHistoryRef.current.delete(tid);
        }
        buffer = [];
        clearTasks();
        tidToUuid.clear();
        ordinaryDraftStore.clear();
        historyChannelRef.current = new HistoryChannel();
        outboxReplayedEpochRef.current = null;
        tasksListEpochRef.current = null;
        tasksListAcceptedTidsRef.current.clear();
        tasksListPhaseRef.current = "awaiting";
        cancelDraftTimers();
        composerResetEpochRef.current++;
        applyDraftEvent({ type: "connection-reset" });
        expectedFocusRef.current.clear();
        routeProjectCacheRef.current = null;
        requestedProjectTypesRef.current.clear();
        workspacesRef.current = [];
        setWorkspaces([]);
        setTaskPrompts({});
        setProjectTypeInfo(new Map());
        setTasksListEpoch(null);
        setAgentUsage({});
      } else {
        clearReloadAttempt();
        setLocalNotices((prev) => {
          if (!("protocol_mismatch" in prev)) return prev;
          const { protocol_mismatch: _, ...rest } = prev;
          return rest;
        });
        historyChannelRef.current = new HistoryChannel();
        openConnectionEpochRef.current = connectionEpochRef.current;
        outboxAttemptedNoncesRef.current.clear();
        tasksListAcceptedTidsRef.current.clear();
        tasksListPhaseRef.current = "awaiting";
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

    const acceptOutboxSend = (tid: number, nonce: string) => {
      outbox.acceptSend(tid, nonce);
    };

    conn.onTaskMessage = (tid, msg, seq, ts, refs, cursor) => {
      const nonce = browserSubmissionNonce(msg);
      if (
        nonce !== undefined &&
        isCurrentOpenEpoch(openConnectionEpochRef.current)
      )
        acceptOutboxSend(tid, nonce);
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
      // Settle delivery immediately while keeping history replay batched.
      if (
        browserNonce !== undefined &&
        isCurrentOpenEpoch(openConnectionEpochRef.current)
      )
        acceptOutboxSend(tid, browserNonce);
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
    conn.onControlMessage = (msg, ownDraftEcho) => {
      if (!isCurrentOpenEpoch(openConnectionEpochRef.current)) return;
      if (msg.type === "task_created" && msg.correlation_id) {
        const editorId = correlationToEditorRef.current.get(msg.correlation_id);
        const editor = editorId
          ? getEditor(draftStore.state, editorId)
          : undefined;
        if (
          editor?.remote.kind === "creating" &&
          editor.desired.kind === "submitting" &&
          editor.desired.attempt.delivery === "atomic-create"
        )
          historyChannelRef.current.expect(msg.tid, "");
      }
      historyChannelRef.current.receive(msg);
      if (msg.type === "cydo/submission_duplicate") {
        acceptOutboxSend(msg.tid, msg.browser_nonce);
        enqueue({ kind: "control", msg }, true);
        return;
      }
      if (msg.type === "draft_updated") {
        const owner = controlledOwnerByTidRef.current.get(msg.tid);
        enqueue({
          kind: "draftUpdated",
          msg,
          receipt: ownDraftEcho
            ? { kind: "own" }
            : owner
              ? { kind: "controlled", owner: { ...owner } }
              : { kind: "ordinary" },
        });
        return;
      }
      enqueue(
        { kind: "control", msg },
        msg.type === "task_write_result" ||
          msg.type === "cydo/submission_rejected" ||
          msg.type === "draft_images_updated" ||
          (msg.type === "task_deleted" && outbox.byTid(msg.tid).length > 0),
      );
    };
    conn.onClientError = (message) => {
      addToastRef.current("error", message);
    };
    conn.connect();
    return () => {
      cancelPendingFlush();
      document.removeEventListener("visibilitychange", onVisibilityChange);
      if (typeof window !== "undefined")
        window.removeEventListener("pagehide", onPageHide);
      flushPendingDraftSaves("controlled_teardown");
      cancelDraftTimers();
      if (controlledImageStore) resetControlledImageStore(controlledImageStore);
      draftImageUploads?.dispose();
      stashedHistoryRef.current.clear();
      clearTasks();
      ordinaryDraftStore.clear();
      tidToUuid.clear();
      conn.disconnect();
    };
  }, [
    clearTasks,
    controlledImageStore,
    draftImageUploads,
    handleTaskMessage,
    handleDraftUpdatedMessage,
    handleControlMessage,
    handleUnconfirmedUserMessage,
    isCurrentOpenEpoch,
    publishDirtyTasks,
    ordinaryDraftStore,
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
    editorId: routeEditorId,
    tombstoned,
  } = draftStructure;
  const projectEntryPoints = draftMetadata.catalogs;

  // Track the task and ownership inputs to the redirect and history guards.
  const activeRouteKey = useLayoutExternalStore(
    activeTid === null ? subscribeNothing : store.subscribeTid(activeTid),
    () => {
      if (activeTid === null) return "null";
      const held = routeEditorId !== undefined || tombstoned;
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
              task.importWorkspaces,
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
      navigate({ workspace: ws, project: proj, tid: String(tid) }, true);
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
    activeHistoryTid === null ? undefined : findByTid(activeHistoryTid);
  const activeHistoryUuid = activeHistoryTask?.uuid;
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
    if (controlledOwnerByTidRef.current.has(tid)) return;
    const t = findByTid(tid);
    if (!t) return;
    const requested = ensureHistory(t, activeHistoryWorkspace);
    if (!requested) return;
    if (requested !== t) commitTask(t.uuid, requested, "if-present");
    flushOutbox(tid);
  }, [
    connected,
    activeHistoryTid,
    activeHistoryWorkspace,
    activeHistoryUuid,
    routeEditorId,
    tombstoned,
    ui.history,
    commitTask,
    ensureHistory,
    flushOutbox,
  ]);

  // Replay outbox entries after tasks_list arrives and WS is connected.
  // The backend deduplicates by nonce, so replaying is safe.
  useEffect(() => {
    const epoch = renderedConnectionEpoch;
    if (
      !connected ||
      tasksListEpoch !== epoch ||
      tasksListEpochRef.current !== epoch ||
      !isCurrentOpenEpoch(epoch)
    )
      return;
    if (outboxReplayedEpochRef.current === epoch) return;
    outboxReplayedEpochRef.current = epoch;
    const taskIsMissing = (tid: number) => !tidToUuid.has(tid);
    outbox.forgetAcceptedDraftImages(taskIsMissing);
    draftImageUploads?.forgetMissingTasks(taskIsMissing);
    const entries = outbox.all();
    let dropped = 0;
    const flushed = new Set<number>();
    for (const entry of entries) {
      if (!tidToUuid.has(entry.tid)) {
        outbox.remove(entry.nonce);
        dropped++;
        continue;
      }
      if (entry.recoveredDraft !== undefined) {
        const task = findByTid(entry.tid)!;
        ordinaryDraftStore.ensure(task.uuid, entry.recoveredDraft);
        ordinaryDraftStore.write(task.uuid, entry.recoveredDraft);
        ordinaryDraftStore.save(task.uuid, (draft) =>
          saveDraft(entry.tid, draft, "recovery_replay"),
        );
        continue;
      }
      if (isPendingSend(entry) && !flushed.has(entry.tid)) {
        flushed.add(entry.tid);
        flushOutbox(entry.tid);
      }
    }
    if (dropped > 0) {
      console.warn(
        `[outbox] dropped ${dropped} unsent message(s): task no longer exists`,
      );
    }
  }, [
    connected,
    tasksListEpoch,
    renderedConnectionEpoch,
    isCurrentOpenEpoch,
    draftImageUploads,
    ordinaryDraftStore,
    saveDraft,
    flushOutbox,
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
        !routeDraftProject?.projectPath ||
        !workspaceAcceptsTasks(routeDraftProject.workspace) ||
        routeEditorId !== undefined ||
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
      recoveredText: outbox
        .byTid(snapshot.tid)
        .find((entry) => entry.recoveredDraft !== undefined)?.recoveredDraft,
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
        dispatchDraftIntent({
          type: "attach-new-task",
          project: { workspace, projectPath },
          editorId: mintCompositionId(),
        });
      }
    } else if (openPersistedEvent) {
      dispatchDraftIntent(openPersistedEvent);
    }
  }, [
    activeTaskId,
    connected,
    dispatchDraftIntent,
    draftStore,
    routeEditorId,
    isCurrentOpenEpoch,
    openPersistedEvent,
    renderedConnectionEpoch,
    routeDraftProject,
  ]);

  const editDraftText = useCallback(
    (editorId: EditorId, text: string) => {
      const count = editorAttachmentCount(editorId);
      dispatchDraftIntent({ type: "set-attachment-count", editorId, count });
      const editor = getEditor(draftStore.state, editorId);
      const blank = text.trim() === "";
      let successor: CompositionId | undefined;
      if (
        blank &&
        count === 0 &&
        editor.desired.kind === "editing" &&
        editor.desired.text !== "" &&
        editor.remote.kind !== "present"
      ) {
        successor = mintCompositionId();
      }
      dispatchDraftIntent({ type: "edit-text", editorId, text, successor });
    },
    [dispatchDraftIntent, draftStore, editorAttachmentCount],
  );

  const removeDraftAttachment = useCallback(
    (editorId: EditorId, id: string) => {
      const { remote, desired } = getEditor(draftStore.state, editorId);
      if (desired.kind !== "editing" || desired.send)
        throw new Error("Only an editing draft can remove attachments");
      if (remote.kind === "present") {
        const task = findByTid(remote.tid)!;
        draftImageUploads!.remove(remote.tid, id, task.serverDraftImages);
      }
      const attachmentCount = editorAttachmentCount(editorId, id);
      const successor =
        attachmentCount === 0 &&
        desired.text.trim() === "" &&
        (remote.kind === "absent" || remote.kind === "creating")
          ? mintCompositionId()
          : undefined;
      const event = {
        type: "remove-attachment" as const,
        editorId,
        attachmentCount,
        successor,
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
    ],
  );

  const submitDraft = useCallback(
    (editorId: EditorId, images: readonly DraftImage[]) => {
      if (!editorSubmittable(draftStore.state, editorId)) return;
      dispatchDraftIntent({
        type: "submit",
        editorId,
        images,
        messageCorrelationId: crypto.randomUUID(),
      });
    },
    [dispatchDraftIntent, draftStore],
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
    draftImageUploads,
  ]);

  const interrupt = useCallback((uuid: string) => {
    const tid = liveStates.get(uuid)?.tid ?? null;
    if (tid !== null) connRef.current?.sendInterrupt(tid);
  }, []);

  const kill = useCallback((uuid: string, scope: KillScope) => {
    const tid = liveStates.get(uuid)?.tid ?? null;
    if (tid !== null) connRef.current?.sendKill(tid, scope);
  }, []);

  const setPaused = useCallback((tid: number, paused: boolean) => {
    connRef.current?.setPaused(tid, paused);
  }, []);

  const checkConditionWait = useCallback((tid: number) => {
    connRef.current?.checkConditionWait(tid);
  }, []);

  const closeStdin = useCallback((uuid: string) => {
    const tid = liveStates.get(uuid)?.tid ?? null;
    if (tid !== null) connRef.current?.sendCloseStdin(tid);
  }, []);

  const fork = useCallback((tid: number, anchor: string) => {
    connRef.current?.forkTask(tid, anchor);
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

  const unsendMessage = useCallback((tid: number, nonce: string) => {
    const message = findByTid(tid)?.messages.find(
      (m) => m.type === "user" && submissionIdentities(m).includes(nonce),
    );
    if (!message) return;
    unsendRequestsRef.current.set(
      nonce,
      canonicalUserTextFromDisplayMessage(message),
    );
    connRef.current?.unsendMessage(tid, nonce);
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

  const acknowledgeRecoveredDrafts = useCallback(
    (tid: number, throughSeq: number) => {
      const task = findByTid(tid);
      if (!task?.recoveredDrafts.some(({ seq }) => seq <= throughSeq)) return;
      commitTask(
        task.uuid,
        acknowledgeTaskRecoveredDrafts(task, throughSeq),
        "if-present",
      );
    },
    [commitTask],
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
    if (!t || t.status !== "importable") return;
    const { workspace } = readBrowserRoute();
    if (workspace === null || !t.importWorkspaces?.includes(workspace)) return;
    connRef.current?.promoteTask(tid, workspace);
  }, []);

  const requestTaskSettings = useCallback((tid: number) => {
    const task = findByTid(tid);
    if (!task || task.status === "importable") return;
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
      updateTaskSettings(tid, { ...settings, edit: state });
      conn.setTaskOverrides(tid, write.overrides, write.id);
    },
    [updateTaskSettings],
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
      updateTaskSettings(tid, { ...settings, edit: state });
      conn.setAgentName(tid, write.agentName, write.id);
    },
    [updateTaskSettings],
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
      updateTaskSettings(tid, { ...settings, edit: state });
      conn.setTaskType(tid, write.taskType, write.id);
    },
    [updateTaskSettings],
  );

  const setTaskTitle = useCallback(
    (tid: number, title: string, onResult: (success: boolean) => void) => {
      for (const owner of writeOwnersRef.current.values()) {
        if (owner.kind === "panel-title" && owner.tid === tid) return;
      }
      const id = crypto.randomUUID();
      writeOwnersRef.current.set(id, { kind: "panel-title", tid, onResult });
      setPendingTitleSaves((pending) => new Set(pending).add(tid));
      connRef.current?.setTaskTitle(tid, title, id);
    },
    [],
  );

  const setArchived = useCallback((tid: number, archived: boolean) => {
    if (findByTid(tid)?.paused) return;
    connRef.current?.setArchived(tid, archived);
  }, []);

  const editAskUserDraft = useCallback(
    (tid: number, toolUseId: string, draft: AskUserQuestionDraft) => {
      const task = findByTid(tid);
      if (task?.pendingAskUser?.toolUseId !== toolUseId)
        throw new Error("Cannot edit a draft for a stale AskUserQuestion");
      commitTask(task.uuid, {
        ...task,
        pendingAskUser: {
          ...task.pendingAskUser,
          draft,
          pendingDraftEdit: crypto.randomUUID(),
        },
      });
    },
    [commitTask],
  );

  const saveAskUserDraft = useCallback(
    (tid: number, toolUseId: string, draft: AskUserQuestionDraft) => {
      const prompt = findByTid(tid)?.pendingAskUser;
      if (
        prompt?.toolUseId !== toolUseId ||
        prompt.draft !== draft ||
        !prompt.pendingDraftEdit
      )
        return;
      const id = prompt.pendingDraftEdit;
      writeOwnersRef.current.set(id, { kind: "prompt-draft", tid });
      if (!connRef.current?.setAskUserDraft(tid, toolUseId, draft, id))
        writeOwnersRef.current.delete(id);
    },
    [],
  );

  const sendAgentDialogResponse = useCallback(
    (response: AgentDialogResponseRequest) => {
      if (!connRef.current?.sendAgentDialogResponse(response)) return;
      const task = findByTid(response.tid);
      if (task?.pendingAgentDialog?.dialog_id === response.dialog_id)
        commitTask(task.uuid, { ...task, pendingAgentDialog: null });
    },
    [commitTask],
  );

  const sendAskUserResponse = useCallback(
    (tid: number, toolUseId: string, content: string) => {
      connRef.current?.sendAskUserResponse(tid, toolUseId, content);
      const t = findByTid(tid);
      if (t?.pendingAskUser?.toolUseId === toolUseId) {
        const updated = { ...t, pendingAskUser: null, isProcessing: true };
        commitTask(t.uuid, updated);
      }
    },
    [commitTask],
  );

  const editPermissionDraft = useCallback(
    (tid: number, toolUseId: string, draft: PermissionPromptDraft) => {
      const task = findByTid(tid);
      if (task?.pendingPermission?.toolUseId !== toolUseId)
        throw new Error("Cannot edit a draft for a stale permission prompt");
      commitTask(task.uuid, {
        ...task,
        pendingPermission: {
          ...task.pendingPermission,
          draft,
          pendingDraftEdit: crypto.randomUUID(),
        },
      });
    },
    [commitTask],
  );

  const savePermissionDraft = useCallback(
    (tid: number, toolUseId: string, draft: PermissionPromptDraft) => {
      const prompt = findByTid(tid)?.pendingPermission;
      if (
        prompt?.toolUseId !== toolUseId ||
        prompt.draft !== draft ||
        !prompt.pendingDraftEdit
      )
        return;
      const id = prompt.pendingDraftEdit;
      writeOwnersRef.current.set(id, { kind: "prompt-draft", tid });
      if (!connRef.current?.setPermissionDraft(tid, toolUseId, draft, id))
        writeOwnersRef.current.delete(id);
    },
    [],
  );

  const sendPermissionPromptCancelTimeout = useCallback(
    (tid: number, toolUseId: string) => {
      connRef.current?.sendPermissionPromptCancelTimeout(tid, toolUseId);
    },
    [],
  );

  const sendPermissionPromptResponse = useCallback(
    (tid: number, toolUseId: string, content: string) => {
      connRef.current?.sendPermissionPromptResponse(tid, toolUseId, content);
      const t = findByTid(tid);
      if (t?.pendingPermission?.toolUseId === toolUseId) {
        const updated = {
          ...t,
          pendingPermission: null,
          submittedPermission: t.pendingPermission,
          isProcessing: true,
        };
        commitTask(t.uuid, updated);
      }
    },
    [commitTask],
  );

  const editMessage = useCallback(
    (tid: number, uuid: string, content: string) => {
      connRef.current?.editMessage(tid, uuid, content);
    },
    [],
  );

  const sendSuggestionOutcome = useCallback(
    (tid: number, outcome: SuggestionOutcome, sentText: string) => {
      connRef.current?.sendSuggestionOutcome(tid, outcome, sentText);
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
    activeOffer?.status === "importable"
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
    let previousTextAllowed = false;
    let previousManageAllowed = false;
    let previousConfigureAllowed = false;
    let previousSendAllowed = false;
    let previousImageInputUnavailable: string | undefined;
    let view: DraftViewSnapshot | null = null;
    return {
      subscribe: (listener) => {
        const unsubscribeDraft = draftStore.subscribe(listener);
        const unsubscribeTask = subscribeTask(listener);
        return () => {
          unsubscribeDraft();
          unsubscribeTask();
        };
      },
      getSnapshot: () => {
        let state = draftStore.state;
        const task =
          draftRoute.remoteTid === null
            ? undefined
            : store.getByTid(draftRoute.remoteTid);
        const caps = task?.capabilities;
        const local = draftRoute.remoteTid === null;
        const imageInputUnavailable = local
          ? undefined
          : task?.imageInputUnavailable;
        const textAllowed = local || !!caps?.draft;
        const manageAllowed = local || !!caps?.manage;
        const configureAllowed = local || !!caps?.configure;
        const sendAllowed = local || !!caps?.send;
        if (
          state === previousState &&
          textAllowed === previousTextAllowed &&
          manageAllowed === previousManageAllowed &&
          configureAllowed === previousConfigureAllowed &&
          sendAllowed === previousSendAllowed &&
          imageInputUnavailable === previousImageInputUnavailable
        )
          return view;
        previousState = state;
        previousTextAllowed = textAllowed;
        previousManageAllowed = manageAllowed;
        previousConfigureAllowed = configureAllowed;
        previousSendAllowed = sendAllowed;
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
          composerResetEpochRef.current,
          editDraftText,
          removeDraftAttachment,
          dispatchDraftIntent,
          submitDraft,
          {
            imageInputUnavailable,
            prompts: remoteTid === null ? undefined : taskPrompts[remoteTid],
            requestPrompts: () => {
              if (remoteTid !== null && editor.desired.kind !== "none")
                connRef.current?.requestTaskPrompts(
                  remoteTid,
                  editor.desired.text,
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

  return {
    dispatchDraftIntentForTest:
      import.meta.env.MODE === "test" ? dispatchDraftIntent : undefined,
    store,
    ordinaryDraftStore,
    activeTaskId,
    automaticSelection,
    getActiveTaskId,
    setActiveTaskId,
    connected,
    connectionStatus,
    signedOut,
    tasksLoaded,
    canActivateSuggestion,
    send,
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
    unsendMessage,
    backgroundToolCall,
    compactTask,
    approveRetry,
    undoConfirm,
    undoDismiss,
    dismissAttention,
    acknowledgeRecoveredDrafts,
    pendingTitleSaves,
    taskSettings,
    taskPrompts,
    requestTaskSettings,
    onExistingAgentChange,
    onExistingTaskTypeChange,
    onExistingOverridesChange,
    setTaskTitle,
    setArchived,
    saveDraft,
    editAskUserDraft,
    saveAskUserDraft,
    sendAgentDialogResponse,
    sendAskUserResponse,
    sendPermissionPromptResponse,
    editPermissionDraft,
    savePermissionDraft,
    sendPermissionPromptCancelTimeout,
    editMessage,
    sendSuggestionOutcome,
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
