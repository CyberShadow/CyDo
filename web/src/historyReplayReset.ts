import { fieldsOfClass, type FieldsOf } from "./taskStateFields";
import { permissionAwaitingAgent } from "./permissionHandoff";
import type {
  ControlMessage,
  TaskHistoryStartMessage,
  TaskReloadMessage,
} from "./protocol";
import { historyBoundaryOf } from "./historyBoundary";
import type { DisplayMessage, PreReloadDraft, TaskState } from "./types";
import {
  canonicalUserTextFromDisplayMessage,
  submissionIdentities,
} from "./userText";

function isRecoverableUserInput(message: DisplayMessage): boolean {
  return (
    message.type === "user" &&
    message.parentToolUseId == null &&
    !message.isSidechain &&
    !message.isSynthetic &&
    !message.isMeta &&
    message.localCommandRecovery?.role !== "output" &&
    !message.isCompactSummary &&
    !message.nativeOrigin
  );
}

export function isOutboxOwnedUserInput(message: DisplayMessage): boolean {
  return (
    message.type === "user" &&
    message.ackState === 4 &&
    message.nonce !== undefined
  );
}

export function loadingView(task: TaskState) {
  return {
    permission: permissionAwaitingAgent(task),
    optimistic: [...(task.optimisticNonces ?? [])],
    hasMessages: task.messages.length > 0,
  };
}

export function placeOptimisticAfterHistory(task: TaskState): TaskState {
  const firstOptimistic = task.messages.findIndex(isOutboxOwnedUserInput);
  if (
    firstOptimistic < 0 ||
    !task.messages.some(
      (row, index) => index > firstOptimistic && !isOutboxOwnedUserInput(row),
    )
  )
    return task;
  return {
    ...task,
    messages: [
      ...task.messages.filter((row) => !isOutboxOwnedUserInput(row)),
      ...task.messages.filter(isOutboxOwnedUserInput),
    ],
  };
}

/** Exclude an explicitly removed user message by its snapshot identity. */
export function excludeReloadDraft(
  drafts: PreReloadDraft[] | undefined,
  excludedNativeUuid: string | null | undefined,
  excludedNonce?: string,
): PreReloadDraft[] | undefined {
  if (!drafts || (!excludedNativeUuid && !excludedNonce)) return drafts;
  const remaining = drafts.filter(
    (draft) =>
      !draft.identities.some(
        (id) => id === excludedNativeUuid || id === excludedNonce,
      ),
  );
  return remaining.length > 0 ? remaining : undefined;
}

export function mergeReloadDrafts(
  carried: PreReloadDraft[] | undefined,
  fresh: PreReloadDraft[] | undefined,
): PreReloadDraft[] | undefined {
  if (!carried || !fresh) return carried ?? fresh;

  const drafts = new Map<number, PreReloadDraft>();
  const byIdentity = new Map<string, number>();
  for (const [index, draft] of [...carried, ...fresh].entries()) {
    const matches = new Set<number>();
    for (const identity of draft.identities) {
      const match = byIdentity.get(identity);
      if (match !== undefined) matches.add(match);
    }
    const position = matches.size ? Math.min(...matches) : index;
    const identities = new Set(draft.identities);
    let selected = draft;
    for (const match of matches) {
      const previous = drafts.get(match)!;
      if (previous.removedByUndo && !selected.removedByUndo)
        selected = previous;
      for (const identity of previous.identities) identities.add(identity);
      if (match !== position) drafts.delete(match);
    }
    drafts.set(position, { ...selected, identities: [...identities] });
    for (const identity of identities) byIdentity.set(identity, position);
  }
  return [...drafts.values()];
}

function recoversDraftsByCorrelation(driver: TaskState["driver"]): boolean {
  return driver === "codex" || driver === "copilot" || driver === "pi";
}

function correlationReloadIdentities(message: DisplayMessage): string[] {
  return message.correlationId ? [`correlation:${message.correlationId}`] : [];
}

export function snapshotUserDrafts(
  task: TaskState,
  reload: Pick<TaskReloadMessage, "reason" | "undo_anchor"> = {
    reason: "exit",
  },
): PreReloadDraft[] | undefined {
  if (reload.reason === "edit") return undefined;
  const anchor = reload.undo_anchor;
  const anchorIndex = anchor
    ? task.messages.findIndex(
        (message) =>
          historyBoundaryOf(message, task.replacementEvents)?.anchor === anchor,
      )
    : -1;
  if (
    anchor &&
    anchorIndex < 0 &&
    task.historyLoaded &&
    task.historyReloadCycle !== "awaiting" &&
    task.historyWindowStart === 0
  )
    throw new Error(`Missing undo anchor ${anchor} in full history`);

  const removed: DisplayMessage[] = [];
  const unconfirmed: DisplayMessage[] = [];
  for (const [index, message] of task.messages.entries()) {
    if (!isRecoverableUserInput(message) || isOutboxOwnedUserInput(message))
      continue;
    if (anchor && index >= anchorIndex) {
      removed.push(message);
    } else if (
      message.pending ||
      message.echoPending ||
      message.isProvisional ||
      message.ackState !== undefined
    ) {
      unconfirmed.push(message);
    }
  }
  const drafts = [
    ...removed.map(
      (message): PreReloadDraft => ({
        text:
          message.localCommandRecovery?.command ??
          canonicalUserTextFromDisplayMessage(message),
        identities: [
          ...submissionIdentities(message),
          ...correlationReloadIdentities(message),
        ],
        removedByUndo: true,
      }),
    ),
    ...unconfirmed.flatMap((message): PreReloadDraft[] => {
      const identities =
        task.driver === "claude"
          ? submissionIdentities(message)
          : recoversDraftsByCorrelation(task.driver)
            ? correlationReloadIdentities(message)
            : [];
      // Ordinary reload can recover only sends with a settling identity.
      if (identities.length === 0) return [];
      return [
        { text: canonicalUserTextFromDisplayMessage(message), identities },
      ];
    }),
  ].filter((draft) => draft.text.trim() !== "");
  return drafts.length > 0 ? drafts : undefined;
}

export function reconcileInputDraft(task: TaskState): string | undefined {
  const drafts = task.preReloadDrafts;
  if (!drafts?.length) return undefined;

  const replayedIdentities = new Set<string>();
  if (!drafts.every((draft) => draft.removedByUndo)) {
    for (const message of task.messages) {
      if (!isRecoverableUserInput(message) || isOutboxOwnedUserInput(message))
        continue;
      if (task.driver === "claude") {
        for (const identity of submissionIdentities(message))
          replayedIdentities.add(identity);
      } else if (
        recoversDraftsByCorrelation(task.driver) &&
        message.correlationId
      ) {
        for (const identity of correlationReloadIdentities(message))
          replayedIdentities.add(identity);
      }
    }
  }

  const remaining = drafts.filter((draft) => {
    if (draft.removedByUndo) return true;
    if (task.driver === "claude" && draft.identities.length === 0)
      throw new Error("Claude reload draft is missing its submission identity");
    return !draft.identities.some((identity) =>
      replayedIdentities.has(identity),
    );
  });
  if (remaining.length === 0) return undefined;
  return remaining.map((draft) => draft.text).join("\n\n");
}

type TaskResetLifecycle = Pick<
  TaskState,
  | "alive"
  | "isProcessing"
  | "ending"
  | "canKill"
  | "killScope"
  | "needsAttention"
  | "hasPendingQuestion"
>;

type HistoryFields<C extends "history" | "window" | "carried"> = {
  [K in FieldsOf<C>]-?: TaskState[K];
};

export type HistoryProjection = HistoryFields<"history" | "window">;

function splitOutboxRows(messages: TaskState["messages"]) {
  const outboxRows: DisplayMessage[] = [];
  const historyRows: DisplayMessage[] = [];
  for (const row of messages) {
    (isOutboxOwnedUserInput(row) ? outboxRows : historyRows).push(row);
  }
  return {
    historyRows: outboxRows.length ? historyRows : messages,
    outboxRows,
  };
}

function emptyHistoryProjection(task: TaskState): HistoryFields<"history"> {
  return {
    messages: splitOutboxRows(task.messages).outboxRows,
    streamingMessageCount: 0,
    lastStderrRowId: undefined,
    replacementEvents: new Map(),
    sessionInfo: null,
    historyIdentity: undefined,
    totalCost: undefined,
    storedSubmissions: undefined,
    trackedFiles: new Map(),
    trackedEditPathsByToolUseId: new Map(),
    blocks: new Map(),
    itemIdMap: new Map(),
    itemEnrichments: new Map(),
  };
}

export interface StashedHistory {
  history: HistoryProjection & {
    historyCheckpoint: NonNullable<TaskState["historyCheckpoint"]>;
  };
  carried: HistoryFields<"carried">;
}

const historyFields = fieldsOfClass("history", "window");
const carriedFields = fieldsOfClass("carried");

export function stashHistory(task: TaskState): StashedHistory {
  const { historyCheckpoint } = task;
  if (!historyCheckpoint)
    throw new Error("Cannot stash history without a checkpoint");
  const { historyRows } = splitOutboxRows(task.messages);
  const history = Object.fromEntries(
    historyFields.map((field) => [field, task[field]]),
  ) as HistoryProjection;
  return {
    history: { ...history, messages: historyRows, historyCheckpoint },
    carried: carryHistoryState(task),
  };
}

function carryHistoryState(task: TaskState) {
  return Object.fromEntries(
    carriedFields.map((field) => [field, task[field]]),
  ) as HistoryFields<"carried">;
}

export function stashInvalidatedBy(msg: ControlMessage): number | undefined {
  return msg.type === "task_reload" || msg.type === "task_deleted"
    ? msg.tid
    : undefined;
}

export function stashOf(task: TaskState): StashedHistory | undefined {
  // Import preview history is resolved in the requested workspace.
  if (task.status === "importable") return undefined;
  if (task.resume?.phase === "awaiting") {
    return {
      ...task.resume.candidate,
      carried: carryHistoryState(task),
    };
  }
  return task.historyCheckpoint ? stashHistory(task) : undefined;
}

export function seedRetainedTask(
  seeded: TaskState,
  candidate: StashedHistory,
): TaskState {
  return {
    ...seeded,
    ...candidate.carried,
    messages: [],
    resume: { phase: "awaiting", candidate },
  };
}

export function graftHistory(
  task: TaskState,
  candidate: StashedHistory,
): TaskState {
  if (!task.messages.every(isOutboxOwnedUserInput))
    throw new Error("Cannot graft history over a loaded transcript");
  return {
    ...task,
    ...candidate.history,
    driver: candidate.history.historyIdentity?.driver ?? task.driver,
    agentName: candidate.history.historyIdentity?.agentName ?? task.agentName,
    messages: task.messages.length
      ? [...candidate.history.messages, ...task.messages]
      : candidate.history.messages,
    historyLoaded: true,
  };
}

function resetTaskTimeline(
  task: TaskState,
  lifecycle: TaskResetLifecycle,
): TaskState {
  return {
    ...task,
    ...emptyHistoryProjection(task),
    sessionStatus: null,
    compactOutputChars: null,
    livePermissionMode: undefined,
    turnWorking: false,
    historyOperations: null,
    pendingAgentDialog: undefined,
    pendingAskUser: undefined,
    pendingPermission: undefined,
    historyCheckpoint: undefined,
    pendingCheckpoint: undefined,
    resume: undefined,
    historyLoaded: false,
    submittedPermission: undefined,
    historyTotal: undefined,
    historyReceived: undefined,
    error: undefined,
    undoPending: undefined,
    suggestionTraceId: undefined,
    serverDraft: undefined,
    ...lifecycle,
  };
}

/**
 * task_history_start marks the beginning of a full replay bundle for one task.
 * The replay must rebuild timeline state from scratch so repeated bundles do
 * not duplicate transcript messages, blocks, or tracked artifacts.
 */
export function resetTaskForHistoryReplay(
  task: TaskState,
  total: number,
): TaskState {
  const reset = resetTaskTimeline(task, {
    alive: task.alive,
    isProcessing: task.isProcessing,
    ending: task.ending,
    canKill: task.canKill,
    killScope: task.killScope,
    needsAttention: task.needsAttention,
    hasPendingQuestion: task.hasPendingQuestion,
  });

  return {
    ...reset,
    historyTotal: total,
    // The full replay snapshot compares capabilities against the same socket’s last state.
    historyOperations: task.historyOperations,
    historyReceived: 0,
    preReloadDrafts: task.preReloadDrafts,
    error: task.error,
    undoPending: task.undoPending,
    undoResult: task.undoResult,
    suggestionTraceId: task.suggestionTraceId,
    serverDraft: task.serverDraft,
    pendingAskUser: task.pendingAskUser,
    pendingPermission: task.pendingPermission,
    submittedPermission: task.submittedPermission,
  };
}

export function resetTaskForReload(
  task: TaskState,
  preReloadDrafts: PreReloadDraft[] | undefined,
): TaskState {
  // An undo arriving before an exit replay can lose the suffix cleared here.
  // Recovery in that order is deferred to the server-side submission ledger.
  return {
    ...resetTaskTimeline(task, {
      alive: false,
      isProcessing: false,
      ending: false,
      canKill: false,
      killScope: undefined,
      needsAttention: false,
      hasPendingQuestion: false,
    }),
    // A rewritten history can assign an old sequence to a different event.
    messageIdEpoch: task.messageIdEpoch + 1,
    historyRowLineage: undefined,
    pendingAskUser: task.pendingAskUser?.pendingDraftEdit
      ? task.pendingAskUser
      : undefined,
    pendingPermission: task.pendingPermission?.pendingDraftEdit
      ? task.pendingPermission
      : undefined,
    preReloadDrafts,
    undoPending:
      task.undoPending?.kind === "applying" ? task.undoPending : undefined,
    historyReloadCycle: "awaiting",
  };
}

export function historyHeaderOutline(
  message: Pick<TaskHistoryStartMessage, "outline">,
) {
  return { outlinePrefix: message.outline };
}

export function beginTaskHistoryReplay(
  task: TaskState,
  message: TaskHistoryStartMessage,
): TaskState {
  const { epoch, generation } = message;
  const previous = task.historyRowLineage;
  const replaced =
    previous !== undefined &&
    (previous.epoch !== epoch || previous.generation !== generation);
  return {
    ...resetTaskForHistoryReplay(task, message.total),
    historyRowLineage: { epoch, generation },
    messageIdEpoch: task.messageIdEpoch + (replaced ? 1 : 0),
    historyWindowStart: message.window_start,
    ...historyHeaderOutline(message),
    historyLength: message.history_length,
    historyUserBeforeWindow: message.user_before_window,
  };
}
