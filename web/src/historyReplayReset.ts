import type { DisplayMessage, PreReloadDraft, TaskState } from "./types";
import {
  canonicalUserTextFromDisplayMessage,
  submissionIdentities,
} from "./userText";

function isRecoverableUserInput(message: DisplayMessage): boolean {
  return (
    message.type === "user" &&
    message.parentToolUseId == null &&
    !message.isSidechain
  );
}

function isOutboxOwnedUserInput(message: DisplayMessage): boolean {
  return message.type === "user" && message.ackState === 4 && !!message.nonce;
}

/** Remove only a draft tied to the exact native user UUID removed from JSONL. */
export function excludeReloadDraftUuid(
  drafts: PreReloadDraft[] | undefined,
  excludedNativeUuid: string | null | undefined,
): PreReloadDraft[] | undefined {
  if (!drafts || !excludedNativeUuid) return drafts;
  const remaining = drafts.filter(
    (draft) => !draft.identities.includes(excludedNativeUuid),
  );
  return remaining.length > 0 ? remaining : undefined;
}

export function snapshotUserDrafts(
  task: TaskState,
  excludedNativeUuid?: string | null,
): PreReloadDraft[] | undefined {
  const drafts = task.messages
    .filter(
      (message) =>
        isRecoverableUserInput(message) && !isOutboxOwnedUserInput(message),
    )
    .flatMap((message) => {
      const identities = submissionIdentities(message);
      // A confirmed UUID-less Claude transcript item comes from a legacy
      // row that replay will read again. Local sends must still have identity.
      if (
        task.driver === "claude" &&
        identities.length === 0 &&
        message.rawSource !== undefined &&
        message.ackState === undefined &&
        !message.pending &&
        !message.isProvisional &&
        !message.echoPending
      ) {
        return [];
      }
      return [
        { text: canonicalUserTextFromDisplayMessage(message), identities },
      ];
    })
    .filter((draft) => draft.text.length > 0);
  return excludeReloadDraftUuid(
    drafts.length > 0 ? drafts : undefined,
    excludedNativeUuid,
  );
}

export function reconcileInputDraft(task: TaskState): string | undefined {
  if (!task.preReloadDrafts || task.preReloadDrafts.length === 0) {
    return undefined;
  }

  if (task.driver === "claude") {
    const replayedIdentities = new Set(
      task.messages
        .filter(isRecoverableUserInput)
        .flatMap(submissionIdentities),
    );
    const remaining = task.preReloadDrafts.filter((draft) => {
      if (draft.identities.length === 0) {
        throw new Error(
          "Claude reload draft is missing its submission identity",
        );
      }
      return !draft.identities.some((uuid) => replayedIdentities.has(uuid));
    });
    return remaining.length > 0
      ? remaining.map((draft) => draft.text).join("\n\n")
      : undefined;
  }

  // Copilot first exposes identity at echo, and Codex replay omits the client
  // send ID. Keep recovering those drafts by their text multiplicity.
  const finalCounts = new Map<string, number>();
  for (const message of task.messages) {
    if (!isRecoverableUserInput(message)) continue;
    const text = canonicalUserTextFromDisplayMessage(message);
    if (text.length === 0) continue;
    finalCounts.set(text, (finalCounts.get(text) ?? 0) + 1);
  }
  const remaining: string[] = [];
  for (const draft of task.preReloadDrafts) {
    const count = finalCounts.get(draft.text) ?? 0;
    if (count > 0) finalCounts.set(draft.text, count - 1);
    else remaining.push(draft.text);
  }
  return remaining.length > 0 ? remaining.join("\n\n") : undefined;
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
    messages: [],
    pendingContext: new Map(),
    nextContextOrder: 0,
    streamingMessageCount: 0,
    replacementEvents: new Map(),
    sessionInfo: null,
    sessionStatus: null,
    compactOutputChars: null,
    turnWorking: false,
    totalCost: undefined,
    msgIdCounter: 0,
    historyLoaded: false,
    historyTotal: undefined,
    historyReceived: undefined,
    inputDraft: undefined,
    historyOperations: null,
    error: undefined,
    undoPending: undefined,
    suggestions: undefined,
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
  const pendingUserMessages = task.messages.filter(isOutboxOwnedUserInput);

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
    messages: pendingUserMessages,
    msgIdCounter: Math.max(reset.msgIdCounter, task.msgIdCounter),
    historyTotal: total,
    historyReceived: 0,
    pendingHistoryReplies: task.pendingHistoryReplies,
    preReloadDrafts: task.preReloadDrafts,
    inputDraft: task.inputDraft,
    error: task.error,
    undoPending: task.undoPending,
    undoResult: task.undoResult,
    suggestions: task.suggestions,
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
    preReloadDrafts,
  };
}

/**
 * A task_reload has already reset the old lineage before it asks for history.
 * Keep live events received between that reset and task_history_start: the
 * replay response is a snapshot and cannot contain those newer events.
 */
export function beginTaskHistoryReplay(
  task: TaskState,
  total: number,
): TaskState {
  if (task.pendingHistoryReplies === 0)
    return resetTaskForHistoryReplay(task, total);

  return {
    ...task,
    historyLoaded: false,
    historyTotal: total,
    historyReceived: 0,
  };
}
