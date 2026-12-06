import type { HistoryReferences } from "./frameDispatch";
import { assertHistoryReplyPhase } from "./historyReplyPhase";
import type {
  AgnosticEvent,
  AssistantContentBlock,
  ControlMessage,
  HistoryBoundary,
  TaskCreatedMessage,
  TaskListEntry,
} from "./protocol";
import {
  beginTaskHistoryReplay,
  excludeReloadDraft,
  mergeReloadDrafts,
  reconcileInputDraft,
  resetTaskForReload,
  snapshotUserDrafts,
} from "./historyReplayReset";
import { applyPromptControl, applyPromptDraftUpdate } from "./promptControls";
import {
  invalidateUndoPreviewIn,
  reduceMessageIn,
  rejectOrdinarySubmission,
  replaceHistoryBoundaryIn,
} from "./sessionReducer";
import { WriteBatch } from "./writeBatch";
import {
  makeTaskState,
  type CydoMeta,
  type HistoryRequestKind,
  type TaskState,
  type UndoPending,
} from "./types";

export const controlDisposition = {
  tasks_list: "task",
  task_created: "task",
  task_updated: "task",
  title_update: "task",
  task_reload: "task",
  task_history_start: "task",
  task_history_end: "task",
  suggestions_update: "task",
  draft_updated: "task",
  draft_images_updated: "task",
  history_operations: "task",
  undo_preview: "task",
  undo_result: "task",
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
  const usageProfile = entry.usage_profile || undefined;
  const importWorkspaces = entry.import_workspaces ?? undefined;
  const browseOnly =
    (entry.status || existing?.status) === "importable"
      ? !importWorkspaces?.length
      : entry.browse_only;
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
      entry.status || "pending",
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
      entry.canKill ?? entry.alive,
      entry.killScope ?? undefined,
      entry.driver || undefined,
    );
    return {
      ...base,
      browseOnly,
      importWorkspaces,
      importUnavailableReason: entry.import_unavailable_reason,
      agentBound: entry.agent_bound,
      firstSubmissionAccepted: entry.first_submission_accepted ?? false,
      endRequested: entry.end_requested ?? false,
      usageProfile,
      effectiveCwd: entry.effective_cwd || undefined,
      uuid: existingUuid ?? base.uuid,
      overrides: entry.overrides,
      childCount: entry.child_count,
      creatorTid: entry.creator_tid || undefined,
      serverDraftImages: entry.draft_images ?? base.serverDraftImages,
      serverDraft: hasDraft ? entry.draft || undefined : base.serverDraft,
      error: entry.error || undefined,
    };
  }
  // If a task becomes resumable but has no messages loaded,
  // reset historyLoaded so JSONL history gets requested
  // (e.g. forked tasks with pre-existing JSONL).
  const needsHistory =
    entry.resumable && existing.messages.length === 0 && existing.historyLoaded;
  return {
    ...existing,
    alive: entry.alive,
    resumable: entry.resumable,
    browseOnly,
    importWorkspaces,
    importUnavailableReason: entry.import_unavailable_reason,
    agentBound: entry.agent_bound,
    firstSubmissionAccepted: entry.first_submission_accepted ?? false,
    isProcessing: entry.isProcessing || false,
    ending: entry.ending || false,
    endRequested: entry.end_requested ?? false,
    canKill: entry.canKill ?? entry.alive,
    killScope: entry.killScope ?? undefined,
    needsAttention: entry.needsAttention || false,
    hasPendingQuestion: entry.hasPendingQuestion || false,
    historyLoaded: needsHistory ? false : existing.historyLoaded,
    title: entry.title || existing.title,
    overrides: entry.overrides,
    workspace: workspace || existing.workspace,
    projectPath: projectPath || existing.projectPath,
    effectiveCwd: entry.effective_cwd || undefined,
    parentTid: entry.parent_tid || existing.parentTid,
    childCount: entry.child_count,
    relationType: entry.relation_type || existing.relationType,
    creatorTid: entry.creator_tid || existing.creatorTid,
    status: entry.status || existing.status,
    taskType: entry.task_type || existing.taskType,
    entryPoint: entry.entry_point || existing.entryPoint,
    agentName: entry.agent_name || existing.agentName,
    driver: entry.driver || existing.driver,
    usageProfile,
    suggestions:
      entry.isProcessing && !existing.isProcessing
        ? undefined
        : existing.suggestions,
    archived: entry.archived || false,
    archiving: entry.archiving || false,
    error: entry.error || undefined,
    createdAt: entry.created_at || existing.createdAt,
    lastActive: entry.last_active || existing.lastActive,
    serverDraftImages: entry.draft_images ?? existing.serverDraftImages,
    serverDraft: hasDraft ? entry.draft || undefined : existing.serverDraft,
  };
}

export function taskStateFromCreated(msg: TaskCreatedMessage): TaskState {
  return makeTaskState(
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
  return { ...task, historyRequests: [...task.historyRequests, kind] };
}

export function historyBusy(task: TaskState): boolean {
  return task.historyRequests.length > 0;
}

export function stagesHistoryReplay(task: TaskState): boolean {
  return task.historyRequests[0] === "expand" && isReplaying(task);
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
    ...(kind === "replace"
      ? {
          historyLoaded: true,
          historyTotal: undefined,
          historyReceived: undefined,
        }
      : {}),
  });
}

export function applyTaskControl(task: TaskState, msg: TaskControl): TaskState {
  switch (msg.type) {
    case "title_update":
      return { ...task, title: msg.title };
    case "suggestions_update":
      return {
        ...task,
        suggestions: { items: msg.suggestions, traceId: msg.trace_id },
      };
    case "draft_images_updated":
      if (msg.draft_images.seq < task.serverDraftImages.seq)
        throw new Error("Draft image sequence went backwards");
      return { ...task, serverDraftImages: msg.draft_images };
    case "draft_updated":
      return { ...task, serverDraft: msg.new_draft || undefined };
    case "history_operations": {
      const updated = { ...task, historyOperations: msg.history_operations };
      if (
        !msg.undo_history_appended &&
        task.historyOperations?.codex_undo_state ===
          msg.history_operations.codex_undo_state
      )
        return updated;
      const batch = new WriteBatch();
      const next = invalidateUndoPreviewIn(batch, updated);
      batch.close();
      return next;
    }
    case "cydo/submission_duplicate":
      return (
        settleBrowserRow(task, msg.browser_nonce, msg.correlation_id, 3) ?? task
      );
    case "cydo/submission_rejected":
      return rejectOrdinarySubmission(task, msg.correlation_id);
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
        fileChanges: msg.file_changes && {
          files: msg.file_changes.files_changed,
          insertions: msg.file_changes.insertions,
          deletions: msg.file_changes.deletions,
        },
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
    case "ask_user_question":
    case "permission_prompt":
    case "permission_prompt_timeout_cancelled":
      return applyPromptControl(task, msg);
    case "ask_user_draft_updated":
    case "permission_draft_updated":
      return applyPromptDraftUpdate(task, msg);
    case "task_history_start":
      assertHistoryReplyPhase("start", {
        outstanding: task.historyRequests.length,
        started: task.historyReplyStarted,
      });
      return {
        ...beginTaskHistoryReplay(task, msg),
        historyReplyStarted: true,
      };
    case "task_history_end":
      assertHistoryReplyPhase("end", {
        outstanding: task.historyRequests.length,
        started: task.historyReplyStarted,
      });
      return finishReloadDrafts({
        ...task,
        historyLoaded: true,
        everLoaded: true,
        historyTotal: undefined,
        historyReceived: undefined,
        historyRequests: task.historyRequests.slice(1),
        historyReplyStarted: false,
        historyReloadCycle: task.historyReloadCycle ? "replayed" : undefined,
        sessionStatus: task.isProcessing ? task.sessionStatus : null,
        compactOutputChars: task.isProcessing ? task.compactOutputChars : null,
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

export function isReplaying(task: TaskState): boolean {
  return !task.historyLoaded && task.historyTotal !== undefined;
}

function isLiveBeforeHistoryWindow(task: TaskState, seq: number | undefined) {
  return (
    seq !== undefined && !isReplaying(task) && seq < task.historyWindowStart
  );
}

export function reduceTaskEventIn(
  batch: WriteBatch,
  task: TaskState,
  msg: AgnosticEvent,
  seq?: number,
  ts?: number,
  refs?: HistoryReferences,
): TaskState {
  const beforeWindow = isLiveBeforeHistoryWindow(task, seq);
  let updated = reduceMessageIn(batch, task, msg, seq, ts, refs, beforeWindow);
  if (beforeWindow) return updated;
  if (
    seq !== undefined &&
    (hasHistoryBoundary(msg) ||
      (msg.type === "item/started" &&
        msg.item_type === "user_message" &&
        msg.native_uuid_ambiguous))
  )
    updated = replaceHistoryBoundaryIn(batch, updated, msg, seq);
  if (
    msg.type === "turn/working" ||
    (msg.type === "turn/result" &&
      !("parent_tool_use_id" in msg && msg.parent_tool_use_id) &&
      !("is_sidechain" in msg && msg.is_sidechain))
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
  if (isReplaying(updated)) {
    updated = batch.object(updated);
    updated.historyReceived = (updated.historyReceived ?? 0) + 1;
  } else if (msg.type === "turn/result" || msg.type === "process/exit") {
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
): TaskState {
  const batch = new WriteBatch();
  const updated = reduceTaskEventIn(batch, task, msg, seq, ts, refs);
  batch.close();
  return updated;
}

/// Extract text content from a user message event (for unconfirmed display).
function extractTextContent(msg: AgnosticEvent): string {
  if (msg.type !== "item/started" || msg.item_type !== "user_message")
    return "";
  return msg.text ?? "";
}

function settleBrowserRow(
  task: TaskState,
  browserNonce: string,
  correlationId: string | undefined,
  ackState: 2 | 3,
  nativeUuid?: string,
): TaskState | undefined {
  const index = task.messages.findIndex(
    (row) =>
      row.type === "user" &&
      row.parentToolUseId == null &&
      row.nonce === browserNonce &&
      (row.ackState === 4 || (row.ackState === 3 && ackState === 2)),
  );
  if (index < 0) return undefined;
  const messages = task.messages.slice();
  const existing =
    correlationId &&
    messages.some(
      (row, i) =>
        i !== index &&
        row.type === "user" &&
        row.parentToolUseId == null &&
        !row.isProvisional &&
        row.ackState === undefined &&
        row.correlationId === correlationId,
    );
  if (existing) messages.splice(index, 1);
  else {
    const row = messages[index]!;
    messages[index] = {
      ...row,
      ackState,
      pending: true,
      isProvisional: true,
      nativeSubmissionUuid: nativeUuid ?? row.nativeSubmissionUuid,
      correlationId: correlationId ?? row.correlationId,
    };
  }
  return { ...task, messages };
}

export function reduceUnconfirmedUserMessage(
  prev: TaskState,
  msg: AgnosticEvent,
  browserNonce?: string,
  nativeUuid?: string,
  agentAcked = false,
  seq?: number,
  correlationId?: string,
): TaskState {
  // An identity-less receipt has no provisional row for its echo to settle.
  if (!browserNonce && !nativeUuid) return prev;
  const ackState = agentAcked ? 2 : 3;
  const next = { ...prev, lastStderrRowId: undefined };
  const messages = prev.messages;
  if (browserNonce) {
    const settled = settleBrowserRow(
      next,
      browserNonce,
      correlationId,
      ackState,
      nativeUuid,
    );
    if (settled) return settled;
  }
  if (
    messages.some(
      (row) =>
        row.type === "user" &&
        row.parentToolUseId == null &&
        ((browserNonce !== undefined && row.nonce === browserNonce) ||
          (nativeUuid !== undefined &&
            (row.uuid === nativeUuid ||
              row.nativeSubmissionUuid === nativeUuid)) ||
          (correlationId !== undefined && row.correlationId === correlationId)),
    )
  )
    return next;

  if (isLiveBeforeHistoryWindow(prev, seq)) return prev;

  const meta = (msg as Record<string, unknown>).meta as CydoMeta | undefined;
  const content = ((msg as Record<string, unknown>).content as
    | AssistantContentBlock[]
    | undefined) ?? [{ type: "text" as const, text: extractTextContent(msg) }];

  const msgIdCounter = prev.msgIdCounter + 1;
  return {
    ...next,
    msgIdCounter,
    messages: [
      ...messages,
      {
        id: `pending-${msgIdCounter}`,
        type: "user" as const,
        content,
        ackState,
        pending: true,
        nonce: browserNonce,
        correlationId,
        nativeSubmissionUuid: nativeUuid,
        cydoMeta: meta,
        isProvisional: true,
      },
    ],
  };
}
