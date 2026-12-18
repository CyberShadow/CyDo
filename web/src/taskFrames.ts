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
  TaskCreatedMessage,
  TaskListEntry,
} from "./protocol";
import {
  beginTaskHistoryReplay,
  historyHeaderOutline,
  excludeReloadDraft,
  graftHistory,
  isOutboxOwnedUserInput,
  mergeReloadDrafts,
  placeOptimisticAfterHistory,
  reconcileInputDraft,
  resetTaskForReload,
  snapshotUserDrafts,
} from "./historyReplayReset";
import { applyPromptControl, applyPromptDraftUpdate } from "./promptControls";
import {
  beginStoredFrame,
  historyUserIdentity,
  invalidateUndoPreviewIn,
  resolveUserRow,
  reduceMessageIn,
  replaceHistoryBoundaryIn,
} from "./sessionReducer";
import {
  hasStoredSubmission,
  recordStoredSubmission,
} from "./storedSubmissions";
import { browserSubmissionNonce } from "./userText";
import { WriteBatch } from "./writeBatch";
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
  task_created: "task",
  task_updated: "task",
  title_update: "task",
  task_reload: "task",
  task_history_resume: "task",
  task_history_start: "task",
  task_history_end: "task",
  suggestion_trace: "task",
  draft_updated: "task",
  draft_images_updated: "task",
  history_operations: "task",
  task_state: "task",
  undo_preview: "task",
  undo_result: "task",
  agent_dialog: "task",
  ask_user_question: "task",
  ask_user_draft_updated: "task",
  permission_prompt: "task",
  permission_draft_updated: "task",
  permission_prompt_timeout_cancelled: "task",
  task_deleted: "task",
  "cydo/submission_rejected": "task",
  "cydo/submission_duplicate": "task",
  server_status: "global", // Sets dev mode and checks the frontend build ID.
  focus_hint: "navigation", // Changes the active browser route.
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
type TaskControl = Extract<
  ControlMessage,
  {
    type: Exclude<
      TaskControlType,
      "tasks_list" | "task_created" | "task_updated" | "task_deleted"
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
export function taskStateFromEntry(
  entry: TaskListEntry,
  existing: TaskState | undefined,
  existingUuid: string | undefined,
): TaskState {
  const workspace = entry.workspace || "";
  const projectPath = entry.project_path || "";
  const hasDraft = Object.prototype.hasOwnProperty.call(entry, "draft");
  const usageAgent = entry.usage_agent || undefined;
  const usageModel = entry.usage_model || undefined;
  const paused = entry.paused;
  const conditionWait = entry.condition_wait ?? undefined;
  const pauseUnavailable = entry.pause_unavailable ?? undefined;
  const imageInputUnavailable = entry.image_input_unavailable ?? undefined;
  const importWorkspaces = entry.import_workspaces ?? undefined;
  const browseOnly =
    entry.status === "importable"
      ? !importWorkspaces?.length
      : entry.browse_only;
  const resource = {
    resourceKind: entry.resource_kind,
    resourceId: entry.resource_id || undefined,
    resourceToolUseId: entry.tool_use_id || undefined,
    resourceMissing: entry.resource_missing || false,
  };
  if (!existing || !existingUuid) {
    const base = makeTaskState(
      entry.tid,
      entry.alive,
      entry.resumable,
      entry.title,
      false,
      workspace,
      projectPath,
      entry.parent_tid || undefined,
      entry.relation_type || undefined,
      entry.status,
      entry.isProcessing || false,
      entry.ending || false,
      entry.needsAttention || false,
      entry.hasPendingQuestion || false,
      entry.task_type || undefined,
      entry.archived || false,
      entry.created_at || undefined,
      entry.last_active || undefined,
      entry.agent_name || undefined,
      entry.entry_point || undefined,
      entry.archiving || false,
      entry.canKill,

      entry.killScope ?? undefined,
    );
    return {
      ...base,

      driver: entry.runtime_driver ?? undefined,

      configuredDriver: entry.driver ?? undefined,
      paused,
      pauseUnavailable,
      imageInputUnavailable,
      conditionWait,
      inputState: entry.input_state,
      browseOnly,
      importWorkspaces,
      importUnavailableReason: entry.import_unavailable_reason,
      agentBound: entry.agent_bound,
      firstSubmissionAccepted: entry.first_submission_accepted ?? false,
      endRequested: entry.end_requested,
      capabilities: entry.capabilities,
      ...resource,
      usageAgent,
      effectiveCwd: entry.effective_cwd || undefined,
      agent_session_id: entry.agent_session_id,
      usageModel,
      uuid: existingUuid ?? base.uuid,
      overrides: entry.overrides,
      childCount: entry.child_count,
      creatorTid: entry.creator_tid || undefined,
      serverDraftImages: entry.draft_images,
      serverDraft: hasDraft ? entry.draft || undefined : base.serverDraft,
      draftRev: entry.draft_rev,
      outbox: entry.outbox,
      error: entry.error || undefined,
    };
  }
  // If a task becomes resumable but has no messages loaded,
  // reset historyLoaded so JSONL history gets requested
  // (e.g. forked tasks with pre-existing JSONL).
  const needsHistory =
    !existing.resumable &&
    entry.resumable &&
    existing.historyCheckpoint === undefined &&
    existing.messages.length === 0 &&
    existing.historyLoaded;
  return {
    ...existing,
    ...resource,
    capabilities: entry.capabilities,
    paused,
    pauseUnavailable,
    imageInputUnavailable,
    conditionWait,
    inputState: entry.input_state,
    alive: entry.alive,
    resumable: entry.resumable,
    browseOnly,
    importWorkspaces,
    importUnavailableReason: entry.import_unavailable_reason,
    agentBound: entry.agent_bound,
    firstSubmissionAccepted: entry.first_submission_accepted ?? false,
    isProcessing: entry.isProcessing || false,
    ending: entry.ending || false,
    endRequested: entry.end_requested,
    canKill: entry.canKill,

    killScope: entry.killScope ?? undefined,
    needsAttention: entry.needsAttention || false,
    hasPendingQuestion: entry.hasPendingQuestion || false,
    historyLoaded: needsHistory ? false : existing.historyLoaded,
    title: entry.title || existing.title,
    overrides: entry.overrides,
    workspace: workspace || existing.workspace,
    projectPath: projectPath || existing.projectPath,
    effectiveCwd: entry.effective_cwd || undefined,
    agent_session_id: entry.agent_session_id,
    parentTid: entry.parent_tid || existing.parentTid,
    childCount: entry.child_count,
    relationType: entry.relation_type || existing.relationType,
    creatorTid: entry.creator_tid || existing.creatorTid,
    status: entry.status,
    taskType: entry.task_type || existing.taskType,
    entryPoint: entry.entry_point || existing.entryPoint,
    agentName: entry.agent_name || existing.agentName,

    driver: entry.runtime_driver ?? undefined,

    configuredDriver: entry.driver ?? undefined,
    usageAgent,
    usageModel,
    suggestionTraceId:
      entry.isProcessing && !existing.isProcessing
        ? undefined
        : existing.suggestionTraceId,
    archived: entry.archived || false,
    archiving: entry.archiving || false,
    error: entry.error || undefined,
    createdAt: entry.created_at || existing.createdAt,
    lastActive: entry.last_active || existing.lastActive,
    serverDraftImages: entry.draft_images,
    serverDraft: hasDraft ? entry.draft || undefined : existing.serverDraft,
    draftRev: entry.draft_rev,
    outbox: entry.outbox,
  };
}

export function taskStateFromCreated(msg: TaskCreatedMessage): TaskState {
  const task = makeTaskState(
    msg.tid,
    false,
    false,
    undefined,
    false,
    msg.workspace || "",
    msg.project_path || "",
    normalizeParentTid(msg.parent_tid),
    msg.relation_type || undefined,
    "pending",
  );
  return { ...task, capabilities: msg.capabilities };
}

export function appendRecoveredDraft(task: TaskState, text: string): TaskState {
  if (text.trim() === "")
    throw new Error("Cannot enqueue a blank recovered draft");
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
    (task.resume?.phase !== "awaiting" || task.historyRequests.length !== 0)
  )
    throw new Error("Resume request requires an awaiting candidate");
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
          historyLoaded: true,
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

export function applyTaskControl(task: TaskState, msg: TaskControl): TaskState {
  switch (msg.type) {
    case "title_update":
      return { ...task, title: msg.title };
    case "suggestion_trace":
      return {
        ...task,
        suggestionTraceId: msg.trace_id,
      };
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
        outbox: msg.outbox ?? task.outbox,
        serverDraftImages: msg.draft_images ?? task.serverDraftImages,
      };
    case "history_operations":
      return applyHistoryOperations(
        task,
        msg.history_operations,
        msg.undo_history_appended,
      );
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
          pendingAgentDialog: msg.agent_dialog
            ? { ...msg.agent_dialog, type: "agent_dialog", tid: msg.tid }
            : null,
          suggestionTraceId: msg.suggestion_trace_id ?? undefined,
          livePermissionMode: msg.permission_mode ?? undefined,
          submittedPermission:
            msg.permission_prompt?.tool_use_id ===
            task.submittedPermission?.toolUseId
              ? undefined
              : task.submittedPermission,
        },
        msg.history_operations,
      );
    }
    case "cydo/submission_duplicate":
      return removeOptimisticRow(task, msg.browser_nonce);
    case "cydo/submission_rejected": {
      const nonce = msg.correlation_id;
      if (hasStoredSubmission(task.storedSubmissions, nonce))
        throw new Error(
          `Submission rejection matches stored user row for nonce ${nonce}`,
        );
      return removeOptimisticRow(task, nonce);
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
        retainsPrompt: task.undoPending.retainsPrompt,
        fileChanges: msg.file_changes
          ? {
              files: msg.file_changes.files_changed ?? undefined,
              insertions: msg.file_changes.insertions,
              deletions: msg.file_changes.deletions,
            }
          : undefined,
      };
      return { ...task, undoPending };
    }
    case "undo_result": {
      const applying =
        task.undoPending?.kind === "applying" &&
        task.undoPending.requestId === msg.correlation_id;
      if (!applying && !msg.output) return task;
      return {
        ...task,
        undoPending: applying ? null : task.undoPending,
        undoResult: msg.output || task.undoResult,
      };
    }
    case "agent_dialog":
    case "ask_user_question":
    case "permission_prompt":
    case "permission_prompt_timeout_cancelled":
      return applyPromptControl(task, msg);
    case "ask_user_draft_updated":
    case "permission_draft_updated":
      return applyPromptDraftUpdate(task, msg);
    case "task_history_resume": {
      assertHistoryReplyPhase("start", {
        outstanding: task.historyRequests.length,
        started: task.historyReplyStarted,
      });
      const candidate =
        task.resume?.phase === "awaiting" ? task.resume.candidate : undefined;
      const checkpoint = candidate?.history.historyCheckpoint;
      if (
        task.historyRequests[0] !== "resume" ||
        !candidate ||
        checkpoint?.epoch !== msg.epoch ||
        checkpoint.generation !== msg.generation ||
        checkpoint.length !== msg.from_length
      )
        throw new Error("Resume header does not match the history checkpoint");
      return {
        ...graftHistory(task, candidate),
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
          ...placeOptimisticAfterHistory(task),
          historyLength: task.resume.historyLength,
          resume: undefined,
          historyRequests: task.historyRequests.slice(1),
          historyReplyStarted: false,
        };
      }
      return finishReloadDrafts({
        ...placeOptimisticAfterHistory(task),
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
  if (task.historyCheckpoint && (!task.historyLoaded || task.pendingCheckpoint))
    throw new Error("History checkpoint requires a loaded projection");
  if (task.pendingCheckpoint && (!task.historyReplyStarted || !full))
    throw new Error("Pending history checkpoint requires a full replay");
  if (
    task.resume?.phase === "awaiting" &&
    (task.historyLoaded ||
      task.historyCheckpoint ||
      task.historyReplyStarted ||
      (head !== undefined && head !== "resume") ||
      !task.messages.every(isOutboxOwnedUserInput))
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
  if (msg.type === "cydo/boundary_patch") {
    const target = refs?.base;
    if (target == null) throw new Error("Boundary patch requires a base");
    if (beforeWindow || target < task.historyWindowStart) return task;
    return replaceHistoryBoundaryIn(
      batch,
      task,
      msg,
      target,
      origin === "live",
    );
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
    updated = replaceHistoryBoundaryIn(
      batch,
      updated,
      msg,
      seq,
      origin === "live",
    );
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
  if (
    origin === "live" &&
    (msg.type === "turn/result" || msg.type === "process/exit")
  ) {
    updated = batch.object(updated);
    updated.isProcessing = false;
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

export function insertOptimisticUserInput(
  task: TaskState,
  {
    id,
    nonce,
    content,
    outboxWriteFailed,
  }: {
    id: string;
    nonce: string;
    content: DisplayMessage["content"];
    outboxWriteFailed?: boolean;
  },
  index = task.messages.length,
): TaskState {
  const messages = task.messages.slice();
  messages.splice(index, 0, {
    id,
    nonce,
    content,
    type: "user",
    ackState: 4,
    pending: true,
    isProvisional: true,
    ...(outboxWriteFailed ? { outboxWriteFailed } : {}),
  });
  return {
    ...task,
    messages,
    optimisticNonces: new Set(task.optimisticNonces).add(nonce),
  };
}

export function optimisticRowIndex(task: TaskState, nonce: string): number {
  if (!task.optimisticNonces?.has(nonce)) return -1;
  // Local sends append their rows, so search only as far back as that send.
  for (let index = task.messages.length - 1; index >= 0; index--) {
    const row = task.messages[index]!;
    if (isOutboxOwnedUserInput(row) && row.nonce === nonce) return index;
  }
  throw new Error(`Missing optimistic row for nonce ${nonce}`);
}

function removeOptimisticRowIn(
  batch: WriteBatch,
  task: TaskState,
  nonce: string,
): TaskState {
  const index = optimisticRowIndex(task, nonce);
  if (index < 0) return task;
  const nonces = new Set(task.optimisticNonces);
  nonces.delete(nonce);
  const next = batch.object(task);
  next.optimisticNonces = nonces;
  next.messages = batch.array(task.messages);
  next.messages.splice(index, 1);
  return next;
}

function removeOptimisticRow(task: TaskState, nonce: string): TaskState {
  const batch = new WriteBatch();
  const next = removeOptimisticRowIn(batch, task, nonce);
  batch.close();
  return next;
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
  const next = removeOptimisticRowIn(batch, task, nonce);
  if (submissions === next.storedSubmissions) return next;
  const updated = batch.object(next);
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
    resolveUserRow(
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
    cydoMeta: meta,
    isProvisional: true,
  };
  next.messages = batch.array(next.messages);
  next.messages.push(receipt);
  return next;
}
