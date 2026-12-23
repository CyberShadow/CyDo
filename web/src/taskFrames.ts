import { fieldsOfClass, type FieldsOf } from "./taskStateFields";
import type { AssistantContentBlock } from "./types";
import type { ItemStartedEvent } from "./protocol";
import { matchesHistoryReceipt } from "./historyReferenceTargets";
import { browserSubmissionMessageId, mintMessageId } from "./messageId";
import type { HistoryReferences } from "./frameDispatch";
import type { AgentUsageMessage } from "./protocol";
import { assertHistoryReplyPhase } from "./historyReplyPhase";
import type {
  AgnosticEvent,
  ControlMessage,
  DraftUpdatedMessage,
  HistoryBoundary,
  HistoryOperations,
  SequencedUserReceipt,
  TaskCreatedMessage,
  TaskCatalogRow,
  TaskDetails,
  TaskReloadMessage,
} from "./protocol";
import {
  beginTaskHistoryReplay,
  historyHeaderOutline,
  excludeReloadDraft,
  graftHistory,
  mergeReloadDrafts,
  reconcileInputDraft,
  resetTaskForReload,
  snapshotUserDrafts,
} from "./historyReplayReset";
import {
  applyPromptControl,
  applyPromptDraftUpdate,
  shownAgentDialog,
} from "./promptControls";
import {
  beginStoredFrame,
  historyUserIdentity,
  invalidateUndoPreviewIn,
  resolveUserRow,
  reduceMessageIn,
  patchHistoryEventIn,
} from "./sessionReducer";
import { recordStoredSubmission } from "./storedSubmissions";
import { browserSubmissionNonce } from "./userText";
import { sharedEmptyArray, WriteBatch } from "./writeBatch";
import {
  makeTaskState,
  type DisplayMessage,
  type HistoryRequestKind,
  type TaskState,
  type UndoPending,
} from "./types";

export function applyAgentUsage(
  usage: Record<string, AgentUsageMessage>,
  message: AgentUsageMessage,
): Record<string, AgentUsageMessage> {
  return { ...usage, [message.agent]: message };
}

export const controlDisposition = {
  tasks_list: "task",
  tasks_resume: "task",
  task_created: "task",
  task_updated: "task",
  task_catalog_updated: "task",
  title_update: "task",
  task_reload: "task",
  task_history_resume: "task",
  task_history_start: "task",
  task_history_end: "task",
  draft_updated: "task",
  draft_images_updated: "task",
  history_operations: "task",
  task_state: "task",
  task_mcp_status: "task",
  task_disk_usage: "task",
  task_status_file: "task",
  task_details: "task",
  undo_preview: "task",
  undo_result: "task",
  agent_dialog: "task",
  ask_user_question: "task",
  ask_user_draft_updated: "task",
  permission_prompt: "task",
  permission_draft_updated: "task",
  agent_dialog_draft_updated: "task",
  permission_prompt_timeout_cancelled: "task",
  task_deleted: "task",
  server_status: "global", // Sets dev mode and checks the frontend build ID.
  catalog_key: "global", // Consumed by the connection, which never dispatches it.
  focus_hint: "navigation", // Changes the active browser route.
  question_event_location: "navigation",
  workspaces_list: "global", // Populates the workspace picker.
  scan_status: "global", // Displays discovery progress.
  task_types_list: "global", // Populates task type metadata.
  project_task_types_list: "global", // Populates project-specific task type metadata.
  agents_list: "global", // Populates the agent picker.
  notices_list: "global", // Updates notices and toasts.
  agent_usage: "global", // Updates the usage display.
  task_settings: "global", // Supplies task settings to the browser.
  task_prompts: "global", // Updates the draft prompt preview.
  task_write_result: "global", // Settles a browser-owned write.
  error: "fail", // The browser displays the error; the harness fails the test.
} satisfies Record<
  ControlMessage["type"],
  "task" | "global" | "navigation" | "fail"
>;

export function assertNever(message: never): never {
  throw new Error(`Unhandled frame: ${JSON.stringify(message)}`);
}

type TaskControlType = {
  [Type in keyof typeof controlDisposition]: (typeof controlDisposition)[Type] extends "task"
    ? Type
    : never;
}[keyof typeof controlDisposition];
export const subscriberOnlyControl = {
  tasks_list: false,
  tasks_resume: false,
  task_created: false,
  task_updated: false,
  task_catalog_updated: false,
  title_update: false,
  task_reload: false,
  task_history_resume: false,
  task_history_start: false,
  task_history_end: false,
  draft_updated: false,
  draft_images_updated: false,
  history_operations: true,
  task_state: true,
  task_mcp_status: true,
  task_disk_usage: false,
  task_status_file: true,
  task_details: false,
  undo_preview: false,
  undo_result: false,
  agent_dialog: true,
  ask_user_question: true,
  ask_user_draft_updated: true,
  permission_prompt: true,
  permission_draft_updated: true,
  agent_dialog_draft_updated: true,
  permission_prompt_timeout_cancelled: true,
  task_deleted: false,
} satisfies Record<TaskControlType, boolean>;

/**
 * Frames that depend on catalog order. While a warm load has not applied the
 * cached rows and tasks_resume, they wait in wire order. The others are
 * history, subscriber state or global metadata, none of which a later row
 * overrides; the message list matches a sent message to its outbox row by ID,
 * so a transcript confirmation may overtake that row.
 */
export const heldDuringWarmLoad = {
  tasks_list: false, // Drives the warm load.
  tasks_resume: false, // Drives the warm load.
  task_created: true,
  task_updated: true,
  task_catalog_updated: true,
  task_details: true, // Newer details than a held task_updated's.
  task_deleted: true,
  title_update: true,
  task_reload: true, // Except the history reloads below.
  draft_updated: true,
  draft_images_updated: true,
  task_write_result: true, // Follows the draft frames of its write.
  task_settings: true, // Discarded until held task_details arrive.
  task_prompts: true, // A held row change invalidates older prompts.
  focus_hint: true, // Needs the row a held task_created introduces.
  question_event_location: true, // Navigates to a task's row.
  undo_preview: false,
  undo_result: false,
  task_history_resume: false,
  task_history_start: false,
  task_history_end: false,
  history_operations: false,
  task_state: false,
  task_mcp_status: false,
  task_disk_usage: false,
  task_status_file: false,
  agent_dialog: false,
  ask_user_question: false,
  ask_user_draft_updated: false,
  permission_prompt: false,
  permission_draft_updated: false,
  agent_dialog_draft_updated: false,
  permission_prompt_timeout_cancelled: false,
  server_status: false,
  catalog_key: false,
  workspaces_list: false,
  scan_status: false,
  task_types_list: false,
  project_task_types_list: false,
  agents_list: false,
  notices_list: false,
  agent_usage: false,
  error: false,
} satisfies Record<ControlMessage["type"], boolean>;

/** A reload that answers a history request is part of the history stream. */
export function isHistoryReload(message: TaskReloadMessage) {
  return (
    message.reason === "history_lineage" ||
    message.reason === "history_unavailable"
  );
}

export function isHeldDuringWarmLoad(message: ControlMessage) {
  if (message.type === "task_reload") return !isHistoryReload(message);
  return heldDuringWarmLoad[message.type];
}

type TaskControl = Extract<
  ControlMessage,
  {
    type: Exclude<
      TaskControlType,
      | "tasks_list"
      | "tasks_resume"
      | "task_created"
      | "task_catalog_updated"
      | "task_updated"
      | "task_deleted"
    >;
  }
>;

export type HistoryBoundaryEvent =
  | (Extract<AgnosticEvent, { type: "item/started" }> & {
      history_boundary: HistoryBoundary;
    })
  | (Extract<AgnosticEvent, { type: "turn/stop" }> & {
      history_boundary: HistoryBoundary;
    });

export function hasHistoryBoundary(
  event: AgnosticEvent,
): event is HistoryBoundaryEvent {
  return (
    (event.type === "item/started" || event.type === "turn/stop") &&
    event.history_boundary !== undefined
  );
}

export function normalizeParentTid(parentTid: number | undefined) {
  return parentTid || undefined;
}

/** Build (or merge) the TaskState a tasks_list/task_updated snapshot entry seeds. */
export function taskStateFromCatalogRow(
  entry: TaskCatalogRow,
  existing: TaskState | undefined,
  existingUuid: string | undefined,
  draftImagesSeq: number,
  reuseExisting = false,
): TaskState {
  const base = existing ?? makeTaskState(entry.tid);
  const alive = entry.alive ?? false;
  const resumable = entry.resumable ?? false;
  const isProcessing = entry.isProcessing ?? false;
  const needsHistory =
    !base.resumable &&
    resumable &&
    base.historyCheckpoint === undefined &&
    base.messages.length === 0 &&
    base.historyLoaded;
  const effectiveCwd =
    entry.effective_cwd === undefined
      ? entry.project_path
      : entry.effective_cwd;
  const images = entry.draft_images ?? sharedEmptyArray;
  const serverDraftImages =
    base.serverDraftImages.seq === draftImagesSeq &&
    base.serverDraftImages.images === images
      ? base.serverDraftImages
      : { images, seq: draftImagesSeq };
  const updated: TaskState = {
    ...base,
    uuid: existingUuid ?? base.uuid,
    detailsLoaded: existing?.detailsLoaded ?? false,
    agent_session_id: entry.agent_session_id ?? "",
    overrides: entry.overrides,
    configuredDriver: entry.driver || undefined,
    agentName: entry.agent_name || undefined,
    entryPoint: entry.entry_point || undefined,
    error: entry.error || undefined,
    draftReturn:
      (entry.error && entry.error !== base.error) || (alive && !base.alive)
        ? undefined
        : base.draftReturn,
    agentBound: entry.agent_bound ?? false,
    imageInputUnavailable: entry.image_input_unavailable,
    paused: entry.paused ?? false,
    canKill: entry.canKill ?? false,
    usageAgent: entry.usage_agent || undefined,
    usageModel: entry.usage_model || undefined,
    liveModel: entry.live_model ?? undefined,
    actionRefusals: entry.action_refusals ?? undefined,
    resourceKind: entry.resource_kind,
    resourceId: entry.resource_id || undefined,
    resourceToolUseId: entry.tool_use_id || undefined,
    resourceMissing: entry.resource_missing ?? false,
    alive,
    resumable,
    isProcessing,
    browseOnly: entry.browse_only ?? false,
    firstSubmissionAccepted: entry.first_submission_accepted ?? false,
    ending: entry.ending ?? false,
    endRequested: entry.end_requested ?? false,
    needsAttention: entry.needsAttention ?? false,
    hasPendingQuestion: entry.hasPendingQuestion ?? false,
    historyLoaded: needsHistory ? false : base.historyLoaded,
    title: entry.title || undefined,
    workspace: entry.workspace ?? "",
    projectPath: entry.project_path ?? "",
    effectiveCwd: effectiveCwd || undefined,
    parentTid: normalizeParentTid(entry.parent_tid),
    childCount: entry.child_count,
    relationType: entry.relation_type || undefined,
    status: entry.status,
    taskType: entry.task_type || undefined,
    archived: entry.archived ?? false,
    archiving: entry.archiving ?? false,
    lastActive: entry.last_active || undefined,
    serverDraftImages,
    serverDraft: entry.draft || undefined,
    draftRev: entry.draft_rev ?? 0,
    outbox: entry.outbox ?? sharedEmptyArray,
  };
  if (
    reuseExisting &&
    existing &&
    updated.uuid === existing.uuid &&
    updated.historyLoaded === existing.historyLoaded &&
    catalogFields.every((field) => {
      const previous = existing[field];
      const next = updated[field];
      return (
        previous === next ||
        (typeof previous === "object" &&
          previous !== null &&
          typeof next === "object" &&
          next !== null &&
          JSON.stringify(previous) === JSON.stringify(next))
      );
    })
  )
    return existing;
  return updated;
}

const catalogDefaults = { ...makeTaskState(), detailsLoaded: false };
const nonCatalogFields = fieldsOfClass(
  "carried",
  "connection",
  "history",
  "snapshot",
  "sync",
  "window",
).filter(
  (field) =>
    field !== "uuid" &&
    field !== "ordinaryDraftPresent" &&
    field !== "composerSendBlock",
);
const catalogFields = fieldsOfClass("catalog");

export function catalogOnlyState(task: TaskState): TaskState {
  if (nonCatalogFields.every((field) => task[field] === catalogDefaults[field]))
    return task;

  const catalog = Object.fromEntries(
    catalogFields.map((field) => [field, task[field]]),
  ) as Pick<TaskState, FieldsOf<"catalog">>;
  return {
    ...catalogDefaults,
    ...catalog,
    uuid: task.uuid,
    ordinaryDraftPresent: task.ordinaryDraftPresent,
    composerSendBlock: task.composerSendBlock,
  };
}

export function applyTaskDetails(
  task: TaskState,
  details: TaskDetails,
): TaskState {
  return {
    ...task,
    detailsLoaded: true,
    inputState: details.input_state ?? "stopped",
    conditionWait: details.condition_wait ?? undefined,
    driver: details.runtime_driver || undefined,
    killScope: details.killScope || undefined,
    creatorTid: details.creator_tid || task.creatorTid,
    createdAt: details.created_at || undefined,
    importWorkspaces: details.import_workspaces ?? undefined,
    importUnavailableReason:
      details.import_unavailable_reason as TaskState["importUnavailableReason"],
  };
}

export function taskStateFromCreated(msg: TaskCreatedMessage): TaskState {
  const task = makeTaskState(
    msg.tid,
    false,
    false,
    undefined,
    false,
    msg.workspace,
    msg.project_path,
    normalizeParentTid(msg.parent_tid),
    msg.relation_type || undefined,
    "pending",
  );
  return { ...task, actionRefusals: msg.action_refusals, detailsLoaded: false };
}

export function appendRecoveredDraft(task: TaskState, text: string): TaskState {
  if (text === "") throw new Error("Cannot enqueue an empty recovered draft");
  const seq = task.recoveredDraftSeq + 1;
  return {
    ...task,
    recoveredDrafts: [...task.recoveredDrafts, { seq, text }],
    recoveredDraftSeq: seq,
  };
}

export function acknowledgeRecoveredDrafts(
  task: TaskState,
  throughSeq: number,
): TaskState {
  return {
    ...task,
    recoveredDrafts: task.recoveredDrafts.filter(
      (draft) => draft.seq > throughSeq,
    ),
  };
}

export function enqueueHistoryRequest(
  task: TaskState,
  kind: HistoryRequestKind,
): TaskState {
  if (
    kind === "resume" &&
    (historyBusy(task) ||
      (task.resume?.phase !== "awaiting" && !task.historyCheckpoint))
  )
    throw new Error(
      "Resume request requires an idle projection with a checkpoint",
    );
  return {
    ...task,
    resume:
      kind !== "resume" &&
      task.historyRequests.length === 0 &&
      task.resume?.phase === "awaiting"
        ? undefined
        : task.resume,
    historyRequests: [...task.historyRequests, kind],
  };
}

export function historyBusy(task: TaskState): boolean {
  return task.historyRequests.length > 0;
}

export function stagesHistoryReplay(task: TaskState): boolean {
  return task.historyRequests[0] === "expand" && isFullHistoryReplay(task);
}

function finishReloadDrafts(task: TaskState): TaskState {
  if (historyBusy(task) || task.historyReloadCycle !== "replayed") return task;
  const recovered = reconcileInputDraft(task);
  return {
    ...(recovered === undefined ? task : appendRecoveredDraft(task, recovered)),
    historyReloadCycle: undefined,
    preReloadDrafts: undefined,
  };
}

export function settleHistoryRequestError(task: TaskState): TaskState {
  const [kind, ...historyRequests] = task.historyRequests;
  assertHistoryReplyPhase("error", {
    outstanding: task.historyRequests.length,
    started: task.historyReplyStarted,
  });
  return finishReloadDrafts({
    ...task,
    historyRequests,
    resume: undefined,
    ...(kind === "replace" || kind === "resume"
      ? {
          historyTotal: undefined,
          historyReceived: undefined,
        }
      : {}),
  });
}

function applyHistoryOperations(
  task: TaskState,
  operations: HistoryOperations | null,
  undoHistoryAppended?: boolean,
): TaskState {
  const updated = { ...task, historyOperations: operations };
  if (
    !undoHistoryAppended &&
    task.historyOperations?.codex_undo_state === operations?.codex_undo_state
  )
    return updated;
  const batch = new WriteBatch();
  const next = invalidateUndoPreviewIn(batch, updated);
  batch.close();
  return next;
}

export function updatesComposer(msg: DraftUpdatedMessage): boolean {
  return msg.op !== "drain" && msg.op !== "sent";
}

function mcpSnapshotFields(task: TaskState, snapshot: TaskState["mcpStatus"]) {
  const writes = task.mcpRowWrites;
  const pending = [...writes].filter(([, write]) => write.error === undefined);
  return {
    mcpStatus: snapshot,
    mcpRowWrites: pending.length === writes.size ? writes : new Map(pending),
  };
}

export function applyTaskControl(task: TaskState, msg: TaskControl): TaskState {
  switch (msg.type) {
    case "task_details":
      return applyTaskDetails(task, msg.details);
    case "title_update":
      return { ...task, title: msg.title || undefined };
    case "draft_images_updated":
      if (msg.draft_images.seq < task.serverDraftImages.seq)
        throw new Error("Draft image sequence went backwards");
      return { ...task, serverDraftImages: msg.draft_images };
    case "draft_updated":
      if (!updatesComposer(msg))
        return { ...task, outbox: msg.outbox ?? task.outbox };
      return {
        ...task,
        serverDraft: msg.text || undefined,
        draftRev: msg.rev,
        draftReturn:
          msg.op === "return"
            ? { reason: msg.reason }
            : msg.op === "seal"
              ? undefined
              : task.draftReturn,
        outbox: msg.outbox ?? task.outbox,
        serverDraftImages: msg.draft_images ?? task.serverDraftImages,
      };
    case "history_operations":
      return applyHistoryOperations(
        task,
        msg.history_operations,
        msg.undo_history_appended,
      );
    case "task_disk_usage":
      if (
        !task.diskUsage?.pending ||
        msg.correlation_id !== task.diskUsage.requestId
      )
        return task;
      return {
        ...task,
        diskUsage: {
          requestId: msg.correlation_id,
          queued: false,
          pending: false,
          view: msg.usage ?? undefined,
          error: msg.error ?? undefined,
        },
      };
    case "task_mcp_status":
      return { ...task, ...mcpSnapshotFields(task, msg.snapshot) };
    case "task_status_file":
      return { ...task, statusFile: msg.status_file };
    case "task_state": {
      const withoutLiveStatus = {
        ...task,
        sessionStatus: null,
        compactOutputChars: null,
      };
      const current =
        msg.session_status === null
          ? withoutLiveStatus
          : reduceTaskEvent(withoutLiveStatus, msg.session_status);
      const ask = applyPromptControl(current, {
        type: "ask_user_question",
        tid: msg.tid,
        ...(msg.ask_user_question ?? { tool_use_id: null }),
      });
      const prompts = applyPromptControl(ask, {
        type: "permission_prompt",
        tid: msg.tid,
        ...(msg.permission_prompt ?? { tool_use_id: null }),
      });
      const working =
        msg.turn_working_ts === null
          ? { ...prompts, turnWorking: false }
          : reduceTaskEvent(prompts, { type: "turn/working" });
      return applyHistoryOperations(
        {
          ...working,
          ...mcpSnapshotFields(working, msg.mcp_status),
          statusFile: msg.status_file,
          pendingAgentDialog: msg.agent_dialog
            ? shownAgentDialog(task.pendingAgentDialog, {
                ...msg.agent_dialog,
                type: "agent_dialog",
                tid: msg.tid,
              })
            : null,
          livePermissionMode: msg.permission_mode ?? undefined,
        },
        msg.history_operations,
      );
    }
    case "undo_preview": {
      if (
        task.undoPending?.kind !== "requesting" ||
        task.undoPending.requestId !== msg.correlation_id
      )
        return task;
      const undoPending: UndoPending = {
        anchor: task.undoPending.anchor,
        kind: msg.count_unit,
        scope: msg.scope,
        messagesRemoved: msg.messages_removed,
        canRevertFiles: msg.can_revert_files,
        filesRequireConversation: msg.files_require_conversation,
        retainsPrompt: task.undoPending.retainsPrompt,
        fileChanges: msg.file_changes
          ? {
              files: msg.file_changes.files_changed ?? undefined,
              insertions: msg.file_changes.insertions ?? undefined,
              deletions: msg.file_changes.deletions ?? undefined,
              failedBackup: msg.file_changes.failed_backup_files ?? 0,
            }
          : undefined,
      };
      return { ...task, undoPending };
    }
    case "undo_result": {
      const applying =
        task.undoPending?.kind === "applying" &&
        task.undoPending.requestId === msg.correlation_id;
      const { output, files_skipped: skipped } = msg;
      if (!applying && !output && !skipped) return task;
      return {
        ...task,
        undoPending: applying ? null : task.undoPending,
        undoResult:
          output || skipped
            ? {
                output,
                skipped: skipped
                  ? {
                      total: skipped.total,
                      failedBackup: skipped.failed_backup ?? undefined,
                    }
                  : undefined,
              }
            : task.undoResult,
      };
    }
    case "agent_dialog":
    case "ask_user_question":
    case "permission_prompt":
    case "permission_prompt_timeout_cancelled":
      return applyPromptControl(task, msg);
    case "ask_user_draft_updated":
    case "permission_draft_updated":
    case "agent_dialog_draft_updated":
      return applyPromptDraftUpdate(task, msg);
    case "task_history_resume": {
      assertHistoryReplyPhase("start", {
        outstanding: task.historyRequests.length,
        started: task.historyReplyStarted,
      });
      const candidate =
        task.resume?.phase === "awaiting" ? task.resume.candidate : undefined;
      const checkpoint = candidate
        ? candidate.history.historyCheckpoint
        : task.historyCheckpoint;
      if (
        task.historyRequests[0] !== "resume" ||
        checkpoint?.epoch !== msg.epoch ||
        checkpoint.generation !== msg.generation ||
        checkpoint.length !== msg.from_length
      )
        throw new Error("Resume header does not match the history checkpoint");
      return {
        ...(candidate ? graftHistory(task, candidate) : task),
        ...historyHeaderOutline(msg),
        historyReplyStarted: true,
        resume: { phase: "applying", historyLength: msg.history_length },
      };
    }
    case "task_history_start": {
      assertHistoryReplyPhase("start", {
        outstanding: task.historyRequests.length,
        started: task.historyReplyStarted,
      });
      return {
        ...beginTaskHistoryReplay(task, msg),
        historyReplyStarted: true,
        historyCheckpoint: undefined,
        // Preview history stays ineligible even if this task is promoted
        // before the bundle ends or before the next socket opens.
        pendingCheckpoint:
          task.status === "importable"
            ? undefined
            : {
                epoch: msg.epoch,
                generation: msg.generation,
                length: msg.history_length,
                window_start: msg.window_start,
              },
      };
    }
    case "task_history_end":
      assertHistoryReplyPhase("end", {
        outstanding: task.historyRequests.length,
        started: task.historyReplyStarted,
      });
      if (task.resume?.phase === "applying") {
        if (task.historyCheckpoint?.length !== task.resume.historyLength)
          throw new Error("Resume ended before reaching its history length");
        return {
          ...task,
          historyLoaded: true,
          historyLength: task.resume.historyLength,
          resume: undefined,
          historyRequests: task.historyRequests.slice(1),
          historyReplyStarted: false,
        };
      }
      return finishReloadDrafts({
        ...task,
        historyCheckpoint: task.pendingCheckpoint,
        pendingCheckpoint: undefined,
        historyLoaded: true,
        everLoaded: true,
        historyTotal: undefined,
        historyReceived: undefined,
        historyRequests: task.historyRequests.slice(1),
        historyReplyStarted: false,
        historyReloadCycle: task.historyReloadCycle ? "replayed" : undefined,
      });
    case "task_reload": {
      const drafts = mergeReloadDrafts(
        task.preReloadDrafts,
        snapshotUserDrafts(task, msg),
      );
      return resetTaskForReload(task, drafts);
    }
    default:
      return assertNever(msg);
  }
}

export function isFullHistoryReplay(task: TaskState): boolean {
  return !task.historyLoaded && task.historyTotal !== undefined;
}

type FrameOrigin = "live" | "historical" | "beforeWindow";

export function frameOrigin(
  task: TaskState | undefined,
  seq: number | undefined,
): FrameOrigin {
  if (task?.historyReplyStarted) return "historical";
  return task && seq !== undefined && seq < task.historyWindowStart
    ? "beforeWindow"
    : "live";
}

export function assertHistorySync(task: TaskState): void {
  const full = isFullHistoryReplay(task);
  const applying = task.resume?.phase === "applying";
  const [head] = task.historyRequests;
  if (task.historyCheckpoint && (!task.everLoaded || task.pendingCheckpoint))
    throw new Error(
      "History checkpoint requires a previously loaded projection",
    );
  if (task.pendingCheckpoint && (!task.historyReplyStarted || !full))
    throw new Error("Pending history checkpoint requires a full replay");
  if (
    task.resume?.phase === "awaiting" &&
    (task.historyLoaded ||
      task.historyCheckpoint ||
      task.historyReplyStarted ||
      (head !== undefined && head !== "resume") ||
      task.messages.length > 0)
  )
    throw new Error("Awaiting resume requires an unloaded projection");
  if (
    applying !== (head === "resume" && task.historyReplyStarted && !full) ||
    (applying && !task.historyCheckpoint)
  )
    throw new Error(
      "Applying resume requires a validated checkpoint and active reply",
    );
  if (task.historyRequests.indexOf("resume", 1) !== -1)
    throw new Error("Resume request must be at the head");
}

function applyCheckpoint(
  batch: WriteBatch,
  task: TaskState,
  seq: number,
  cursor: number | undefined,
  origin: FrameOrigin,
): TaskState {
  if (origin === "beforeWindow") return task;
  const pending = task.pendingCheckpoint;
  if (pending && seq === pending.length - 1) {
    const next = batch.object(task);
    next.pendingCheckpoint = { ...pending, cursor };
    return next;
  }
  const checkpoint = task.historyCheckpoint;
  if (!checkpoint) return task;
  const { length } = checkpoint;
  if (
    seq !== length &&
    !(
      seq === length - 1 &&
      cursor !== undefined &&
      checkpoint.cursor !== undefined &&
      cursor > checkpoint.cursor
    )
  )
    throw new Error(`Invalid history sequence ${seq} at checkpoint ${length}`);
  const next = batch.object(task);
  next.historyCheckpoint = { ...checkpoint, length: seq + 1, cursor };
  return next;
}

export function reduceTaskEventIn(
  batch: WriteBatch,
  task: TaskState,
  msg: AgnosticEvent,
  seq?: number,
  ts?: number,
  refs?: HistoryReferences,
  cursor?: number,
  origin = frameOrigin(task, seq),
): TaskState {
  const fullReplay = isFullHistoryReplay(task);
  if (fullReplay && seq !== undefined) {
    task = batch.object(task);
    task.historyReceived = (task.historyReceived ?? 0) + 1;
  }
  const beforeWindow = origin === "beforeWindow";
  if (seq !== undefined)
    task = applyCheckpoint(batch, task, seq, cursor, origin);
  if (msg.type === "cydo/event_patch") {
    const target = refs?.base;
    if (target == null) throw new Error("Boundary patch requires a base");
    if (beforeWindow || target < task.historyWindowStart) return task;
    return patchHistoryEventIn(batch, task, msg, target, origin === "live");
  }
  const nonce = browserSubmissionNonce(msg);
  if (nonce !== undefined)
    task = recordStoredSubmissionIn(batch, task, nonce, "echo");
  let updated = reduceMessageIn(batch, task, msg, seq, ts, refs, beforeWindow);
  if (beforeWindow) return updated;
  if (
    seq !== undefined &&
    msg.type === "session/init" &&
    (msg.agent !== undefined || msg.agent_name !== undefined)
  ) {
    updated = batch.object(updated);
    updated.historyIdentity = {
      driver: msg.agent ?? updated.historyIdentity?.driver,
      agentName: msg.agent_name ?? updated.historyIdentity?.agentName,
    };
  }
  if (
    seq !== undefined &&
    (hasHistoryBoundary(msg) ||
      (msg.type === "item/started" &&
        msg.item_type === "user_message" &&
        msg.native_uuid_ambiguous))
  )
    updated = patchHistoryEventIn(batch, updated, msg, seq, origin === "live");
  if (
    origin === "live" &&
    (msg.type === "turn/working" ||
      (msg.type === "turn/result" &&
        !("parent_tool_use_id" in msg && msg.parent_tool_use_id) &&
        !("is_sidechain" in msg && msg.is_sidechain)))
  )
    updated = invalidateUndoPreviewIn(batch, updated);
  if (msg.type === "user_message/consumed" && msg.consumed_as === "cancelled") {
    const drafts = excludeReloadDraft(
      updated.preReloadDrafts,
      msg.uuid,
      msg.correlation_id,
    );
    if (drafts !== updated.preReloadDrafts) {
      updated = batch.object(updated);
      updated.preReloadDrafts = drafts;
    }
  }
  return updated;
}

export function reduceTaskEvent(
  task: TaskState,
  msg: AgnosticEvent,
  seq?: number,
  ts?: number,
  refs?: HistoryReferences,
  cursor?: number,
): TaskState {
  const batch = new WriteBatch();
  const updated = reduceTaskEventIn(batch, task, msg, seq, ts, refs, cursor);
  batch.close();
  return updated;
}

/// Extract text content from a user message event (for unconfirmed display).
function extractTextContent(msg: AgnosticEvent): string {
  if (msg.type !== "item/started" || msg.item_type !== "user_message")
    return "";
  return msg.text ?? "";
}

function recordStoredSubmissionIn(
  batch: WriteBatch,
  task: TaskState,
  nonce: string,
  kind: "receipt" | "echo",
): TaskState {
  const submissions = recordStoredSubmission(
    task.storedSubmissions,
    nonce,
    kind,
  );
  if (submissions === task.storedSubmissions) return task;
  const updated = batch.object(task);
  updated.storedSubmissions = submissions;
  return updated;
}

export function reduceUnconfirmedUserMessage(
  prev: TaskState,
  msg: AgnosticEvent,
  browserNonce?: string,
  nativeUuid?: string,
  agentAcked?: boolean,
  seq?: number,
  correlationId?: string,
  base?: number | null,
): TaskState {
  const batch = new WriteBatch();
  const next = reduceUnconfirmedUserMessageIn(
    batch,
    prev,
    msg,
    browserNonce,
    nativeUuid,
    agentAcked,
    seq,
    correlationId,
    base,
  );
  batch.close();
  return next;
}

export function reduceUnconfirmedUserMessageIn(
  batch: WriteBatch,
  prev: TaskState,
  msg: AgnosticEvent,
  browserNonce?: string,
  nativeUuid?: string,
  agentAcked = false,
  seq?: number,
  correlationId?: string,
  base?: number | null,
  origin = frameOrigin(prev, seq),
): TaskState {
  const beforeWindow = origin === "beforeWindow";
  const checkpointed =
    seq === undefined
      ? prev
      : applyCheckpoint(batch, prev, seq, undefined, origin);
  const state = beforeWindow
    ? checkpointed
    : beginStoredFrame(batch, checkpointed, seq);
  if (browserNonce === undefined && !nativeUuid) return state;
  if (base === undefined)
    throw new Error("Missing history base on unconfirmed user event");

  const ackState = agentAcked ? 2 : 3;
  let next =
    browserNonce === undefined
      ? state
      : recordStoredSubmissionIn(batch, state, browserNonce, "receipt");

  if (beforeWindow) return next;
  if (base !== null) {
    const target = resolveUserRow(
      next,
      base,
      (row) =>
        matchesHistoryReceipt(historyUserIdentity(row), {
          nonce: browserNonce,
          nativeUuid,
          correlation: correlationId,
        }),
      "receipt user row",
    );
    if (agentAcked && target?.row.pending && target.row.ackState === 3) {
      next = batch.object(next);
      next.messages = batch.array(next.messages);
      const row = batch.object(target.row);
      next.messages[target.index] = row;
      row.ackState = 2;
      row.rawSource = {
        tid: next.tid!,
        seq: seq!,
        base,
        unconfirmedUserEvent: msg,
        browser_nonce: browserNonce,
        native_uuid: nativeUuid,
        correlation_id: correlationId,
        agent_acked: true,
      } satisfies SequencedUserReceipt;
      row.seq = seq;
    }
    return next;
  }

  const receiptEvent = msg as Partial<ItemStartedEvent>;
  const meta = receiptEvent.meta;
  const content = receiptEvent.content ?? [
    { type: "text" as const, text: extractTextContent(msg) },
  ];

  next = batch.object(next);
  const receipt: DisplayMessage = {
    id:
      browserNonce === undefined
        ? mintMessageId(next, "pending", seq)
        : browserSubmissionMessageId(browserNonce),
    type: "user",
    content: content as AssistantContentBlock[],
    seq,
    originSeq: seq,
    storedUser: true,
    ackState,
    pending: true,
    nonce: browserNonce,
    correlationId,
    nativeSubmissionUuid: nativeUuid,
    cydoMetas: meta,
    isProvisional: true,
  };
  next.messages = batch.array(next.messages);
  next.messages.push(receipt);
  return next;
}
