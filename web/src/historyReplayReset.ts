import { permissionAwaitingAgent } from "./permissionHandoff";
import type { TaskHistoryStartMessage, TaskReloadMessage } from "./protocol";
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
    !message.isCompactSummary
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

function resetTaskTimeline(
  task: TaskState,
  lifecycle: TaskResetLifecycle,
): TaskState {
  return {
    ...task,
    messages: task.messages.filter(isOutboxOwnedUserInput),
    streamingMessageCount: 0,
    lastStderrRowId: undefined,
    replacementEvents: new Map(),
    sessionInfo: null,
    sessionStatus: null,
    compactOutputChars: null,
    turnWorking: false,
    totalCost: undefined,
    msgIdCounter: task.msgIdCounter,
    historyLoaded: false,
    historyTotal: undefined,
    historyReceived: undefined,
    storedSubmissions: undefined,
    historyOperations: null,
    error: undefined,
    undoPending: undefined,
    suggestionTraceId: undefined,
    serverDraft: undefined,
    pendingAskUser: undefined,
    pendingPermission: undefined,
    submittedPermission: undefined,
    trackedFiles: new Map(),
    trackedEditPathsByToolUseId: new Map(),
    blocks: new Map(),
    itemIdMap: new Map(),
    itemEnrichments: new Map(),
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
    outlinePrefix: message.outline,
    historyLength: message.history_length,
    historyUserBeforeWindow: message.user_before_window,
  };
}
