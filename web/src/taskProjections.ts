import { settingsTask } from "./settingsTarget";
import { historyBusy, stagesHistoryReplay } from "./taskFrames";
import { historyRefreshing } from "./historyReplayReset";
import { computeStatusClass } from "./taskStatus";
import {
  groupNestedChildren,
  noChildren,
  type TimelineChildren,
} from "./lib/timeline";
import type { DisplayMessage, TaskState } from "./types";

export type TaskProjector<Value> = (task: TaskState, previous?: Value) => Value;

export interface TaskLinkStatus {
  tone: string;
  label: string;
}

const statusLabels: Record<string, string> = {
  paused: "Paused",
  sleeping: "Sleeping",
  processing: "Running",
  waiting: "Waiting",
  alive: "Active",
  ending: "Ending",
  failed: "Failed",
  resumable: "Stopped",
  importable: "Importable",
  completed: "Done",
  draft: "Draft",
};

function startingDraft(task: TaskState): boolean {
  return (
    task.status === "pending" &&
    !task.firstSubmissionAccepted &&
    (task.alive || task.outbox.length > 0 || task.pendingSeals.length > 0)
  );
}

function taskStatusClass(task: TaskState, starting = false) {
  return computeStatusClass({
    paused: task.paused,
    alive: task.alive,
    isProcessing: task.isProcessing,
    ending: task.ending,
    endRequested: task.endRequested,
    resumable: task.resumable,
    status: task.status,
    hasMessages: task.messages.length > 0,
    startingDraft: starting,
  });
}

export function taskLinkStatus(task: TaskState): TaskLinkStatus | undefined {
  if (task.hasPendingQuestion) return { tone: "asking", label: "Asking" };
  if (task.needsAttention) return { tone: "alive", label: "Needs attention" };
  const tone = taskStatusClass(task);
  if (!tone) return undefined;
  const label = statusLabels[tone];
  if (!label) throw new Error(`Unexpected task status class: ${tone}`);
  return { tone, label };
}

export function linkView(task: TaskState) {
  const status = taskLinkStatus(task);
  return {
    title: task.title,
    taskType: task.taskType,
    tone: status?.tone ?? "",
    label: status?.label ?? "",
    tint: task.hasPendingQuestion
      ? " asking"
      : task.needsAttention
        ? " attention"
        : "",
    workspace: task.workspace,
    projectPath: task.projectPath,
    status: task.status === "importable" ? task.status : undefined,
  };
}

export function ordinaryDraftIndicatorPresent(task: TaskState) {
  return (
    task.tid !== null &&
    taskStatusClass(task, startingDraft(task)) !== "draft" &&
    (task.ordinaryDraftPresent ?? (task.serverDraft ?? "") !== "")
  );
}

function hasOrdinaryDraft(task: TaskState) {
  if (!task.publishedReplay) return ordinaryDraftIndicatorPresent(task);
  const { draftIndicatorPresent } = task.publishedReplay;
  if (typeof draftIndicatorPresent !== "boolean")
    throw new Error("Published replay requires draft indicator presence");
  return draftIndicatorPresent;
}

export function taskSummary(task: TaskState) {
  return {
    agent_session_id: task.agent_session_id,
    uuid: task.uuid,
    tid: task.tid,
    title: task.title,
    status: task.status,
    alive: task.alive,
    paused: task.paused,
    canKill: task.canKill,
    resumable: task.resumable,
    isProcessing: task.isProcessing,
    ending: task.ending,
    endRequested: task.endRequested,
    needsAttention: task.needsAttention,
    hasPendingQuestion: task.hasPendingQuestion,
    archived: task.archived,
    archiving: task.archiving,
    taskType: task.taskType,
    workspace: task.workspace,
    projectPath: task.projectPath,
    parentTid: task.parentTid,
    childCount: task.childCount,
    relationType: task.relationType,
    lastActive: task.lastActive,
    createdAt: task.createdAt,
    serverDraft: task.serverDraft,
    hasOrdinaryDraft: hasOrdinaryDraft(task),
    startingDraft: startingDraft(task),
    usageAgent: task.usageAgent,
    creatorTid: task.creatorTid,
    hasMessages: task.messages.length > 0,
  };
}

export type TaskSummary = ReturnType<typeof taskSummary>;

// Catalog icons retain the status classification of the full task snapshot,
// where the presence of loaded messages is not a status input.
export function catalogStatusClass(
  task: Parameters<typeof computeStatusClass>[0],
) {
  return computeStatusClass({ ...task, hasMessages: undefined });
}

// The label shown for a task: its title, or for an untitled pending draft the
// start of its prompt.
export function taskDisplayTitle(
  task: Pick<TaskState, "title" | "status" | "serverDraft"> & {
    hasMessages: boolean;
  },
) {
  return (
    task.title ||
    (task.status === "pending" && !task.hasMessages && task.serverDraft
      ? task.serverDraft.replace(/\s+/g, " ").trim().slice(0, 100)
      : undefined)
  );
}

export function sidebarRow(task: TaskState) {
  return {
    title: taskDisplayTitle({
      title: task.title,
      status: task.status,
      serverDraft: task.serverDraft,
      hasMessages: task.messages.length > 0,
    }),
    statusClass: taskStatusClass(task, startingDraft(task)),
    taskType: task.taskType,
    workspace: task.workspace,
    projectPath: task.projectPath,
    resourceKind: task.resourceKind,
    hasPendingQuestion: task.hasPendingQuestion,
    archiving: task.archiving,
    hasOrdinaryDraft: hasOrdinaryDraft(task),
    canManage: admits(task, "archive"),
  };
}

export function isFoldEligible(
  status: TaskState["status"],
  statusClass?: string,
) {
  return (
    status === "completed" ||
    status === "failed" ||
    (status === "pending" && statusClass !== "starting")
  );
}

function sidebarKey(task: TaskState) {
  if (task.tid === null) return undefined;
  const includeFoldDetails = task.archived || isFoldEligible(task.status);
  return {
    tid: task.tid,
    parentTid: task.parentTid,
    relationType: task.relationType,
    resourceKind: task.resourceKind,
    archived: task.archived,
    status: task.status,
    workspace: task.workspace,
    projectPath: task.projectPath,
    childCount: task.childCount,
    lastActive: task.lastActive,
    hasOrdinaryDraft: hasOrdinaryDraft(task),
    statusClass: includeFoldDetails
      ? taskStatusClass(task, startingDraft(task))
      : undefined,
    hasPendingQuestion: includeFoldDetails
      ? task.hasPendingQuestion
      : undefined,
  };
}

export const taskUuid = (task: TaskState) => task.uuid;

export function paneIdentity(task: TaskState) {
  return {
    tid: task.tid,
    workspace: task.workspace,
    projectPath: task.projectPath,
    taskType: task.taskType,
    agentName: task.agentName || task.sessionInfo?.agent_name,
    creatorTid: task.creatorTid,
  };
}

export function draftBannerMetadata(task: TaskState) {
  return {
    error: task.error,
    canManage: admits(task, "manage"),
    status: task.status,
    alive: task.alive,
    resourceKind: task.resourceKind,
    agentName: task.agentName,
    agentBound: task.agentBound,
    firstSubmissionAccepted: task.firstSubmissionAccepted,
    creatorTid: task.creatorTid,
    driver: task.configuredDriver,
    taskType: task.taskType,
    workspace: task.workspace,
    projectPath: task.projectPath,
    serverDraftImages: task.serverDraftImages,
    canKill: task.detailsLoaded && task.canKill,
    killScope: task.killScope,
    archived: task.archived,
    archiving: task.archiving,
    paused: task.paused,
  };
}

export const taskUsageModel = (task: TaskState) => task.usageModel;
export const taskUsageAgent = (task: TaskState) => task.usageAgent;
export const taskNeedsAttention = (task: TaskState) =>
  task.needsAttention && admits(task, "manage");
export const taskTitle = (task: TaskState) => task.title;

export const taskIndexKeys = {
  draftImages: (task: TaskState) => ({
    serverDraftImages: task.serverDraftImages,
  }),
  sidebar: sidebarKey,
  catalog: taskSummary,
  settings: settingsTask,
  panes: (task: TaskState) => ({
    uuid: task.uuid,
    tid: task.tid,
    browseOnly: task.browseOnly,
    resourceKind: task.resourceKind,
    resourceMissing: task.resourceMissing,
    parentTid: task.parentTid,
    pendingEmpty:
      task.status === "pending" &&
      task.messages.length === 0 &&
      !task.isProcessing &&
      !task.alive &&
      task.outbox.length === 0 &&
      task.pendingSeals.length === 0,
    everLoaded: task.everLoaded,
    historyLoaded: task.historyLoaded,
  }),
  kill: (task: TaskState) => ({
    tid: task.tid,
    parentTid: task.parentTid,
    alive: task.alive,
    paused: task.paused,
    canKill: task.canKill,
  }),
  lineage: (task: TaskState) => ({
    tid: task.tid,
    parentTid: task.parentTid,
    relationType: task.relationType,
    resourceKind: task.resourceKind,
    resourceId: task.resourceId,
    resourceToolUseId: task.resourceToolUseId,
    status: task.status,
  }),
  attention: (task: TaskState) => ({
    tid: task.tid,
    projectPath: task.projectPath,
    needsAttention: task.needsAttention,
    hasPendingQuestion: task.hasPendingQuestion,
  }),
};

type LineageKey = ReturnType<typeof taskIndexKeys.lineage>;
type LineageSnapshot = ReadonlyMap<string, LineageKey>;
const lineageLookups = new WeakMap<
  LineageSnapshot,
  {
    byTid: ReadonlyMap<number, LineageKey>;
    predecessors: ReadonlySet<number>;
    toolUseChildren: ReadonlyMap<number, ReadonlyMap<string, number>>;
  }
>();

export function lineageLookup(snapshot: LineageSnapshot) {
  const cached = lineageLookups.get(snapshot);
  if (cached) return cached;

  const byTid = new Map<number, LineageKey>();
  const predecessors = new Set<number>();
  const toolUseChildren = new Map<number, Map<string, number>>();
  for (const entry of snapshot.values()) {
    if (entry.tid !== null) byTid.set(entry.tid, entry);
    if (
      entry.tid !== null &&
      entry.parentTid &&
      (entry.resourceKind === "claude_subagent" ||
        entry.resourceKind === "agy_subagent" ||
        entry.resourceKind === "copilot_subagent") &&
      entry.resourceToolUseId
    ) {
      let children = toolUseChildren.get(entry.parentTid);
      if (!children) {
        children = new Map();
        toolUseChildren.set(entry.parentTid, children);
      }
      children.set(entry.resourceToolUseId, entry.tid);
    }
    if (entry.relationType === "continuation" && entry.parentTid) {
      predecessors.add(entry.parentTid);
    }
  }
  const lookup = { byTid, predecessors, toolUseChildren };
  lineageLookups.set(snapshot, lookup);
  return lookup;
}

export type AttentionKey = ReturnType<typeof taskIndexKeys.attention>;

export function attentionTids(tasks: Iterable<AttentionKey>): Set<number> {
  const tids = new Set<number>();
  for (const task of tasks) {
    if (task.needsAttention && task.tid !== null) tids.add(task.tid);
  }
  return tids;
}

export function refusal(
  task: TaskState,
  action: keyof NonNullable<TaskState["actionRefusals"]>,
): string | undefined {
  return task.actionRefusals?.[action] ?? undefined;
}

export function admits(
  task: Pick<TaskState, "actionRefusals"> | undefined,
  action: keyof NonNullable<TaskState["actionRefusals"]>,
): boolean {
  return (
    task?.actionRefusals !== undefined && task.actionRefusals[action] == null
  );
}

function canCompose(task: TaskState): boolean {
  return (
    admits(task, "draft") &&
    (!task.resourceKind || admits(task, "send")) &&
    !task.browseOnly &&
    task.status !== "importable" &&
    (task.alive ||
      task.resumable ||
      (!task.error &&
        (task.detailsLoaded ||
          (task.status === "pending" && !task.firstSubmissionAccepted))))
  );
}

export function canTaskActivateSuggestion(
  task: TaskState,
  fill = false,
): boolean {
  return (
    canCompose(task) &&
    (!historyRefreshing(task) || stagesHistoryReplay(task)) &&
    (fill || admits(task, "send")) &&
    (task.paused ? fill : !task.isProcessing) &&
    !task.ending &&
    !(
      admits(task, "respond") &&
      (task.pendingAgentDialog || task.pendingAskUser || task.pendingPermission)
    )
  );
}

export function sessionChrome(task: TaskState) {
  return {
    canCompose: canCompose(task),
    detailsLoaded: task.detailsLoaded,
    browseOnly: task.browseOnly,
    agentBound: task.agentBound,
    firstSubmissionAccepted: task.firstSubmissionAccepted,
    agentName: task.agentName,
    alive: task.alive,
    archived: task.archived,
    archiving: task.archiving,
    canKill: task.detailsLoaded && task.canKill,
    canConfigure: task.detailsLoaded && admits(task, "configure"),
    canEditOverrides: admits(task, "overrides"),
    canArchive: admits(task, "archive"),
    canManage: admits(task, "manage"),
    canResume: admits(task, "resume"),
    canStop: admits(task, "stop"),
    canRequestMcp: admits(task, "mcp_status"),
    canReconnectMcp: admits(task, "mcp_reconnect"),
    canToggleMcp: admits(task, "mcp_toggle"),
    virtualStop:
      task.resourceKind === "copilot_subagent" && admits(task, "stop"),
    hasConditionWait: task.conditionWait !== undefined,
    hasStatusFile: task.statusFile != null,
    createdAt: task.createdAt,
    driver: task.configuredDriver,
    endRequested: task.endRequested,
    ending: task.ending,
    entryPoint: task.entryPoint,
    historyLoaded: task.historyLoaded,
    historyBusy: historyBusy(task),
    historyReceived: task.historyReceived,
    historyTotal: task.historyTotal,
    isProcessing: task.isProcessing,
    killScope: task.killScope,
    paused: task.paused,
    pauseUnavailable: refusal(task, "pause"),
    lastActive: task.lastActive,
    overrides: task.overrides,
    liveModel: task.liveModel,
    projectPath: task.projectPath,
    effectiveCwd: task.effectiveCwd,
    resumable: task.resumable,
    sessionInfo: task.sessionInfo,
    model: task.model,
    diskCleanup: task.diskCleanup,
    diskUsage: task.diskUsage,
    diskUsageEligible: task.firstSubmissionAccepted && !task.resourceKind,
    canRequestCleanup: admits(task, "disk_cleanup"),
    mcpStatus: task.mcpStatus,
    mcpRowWrites: task.mcpRowWrites,
    agent_session_id: task.agent_session_id,
    livePermissionMode: task.livePermissionMode,
    status: task.status,
    taskType: task.taskType,
    tid: task.tid,
    title: task.title,
    totalCost: task.totalCost,
    contextUsage: task.contextUsage,
    trackedFiles: task.trackedFiles,
    undoResult: task.undoResult,
    undoApplying: task.undoPending?.kind === "applying",
    workspace: task.workspace,
    hasMessages: task.messages.length > 0,
    hasRetainedMessages:
      historyRefreshing(task) &&
      task.historyTotal === undefined &&
      task.messages.length > 0,
  };
}

export function outlineFrame(task: TaskState) {
  return {
    historyLoaded: task.historyLoaded,
    outlinePrefix: task.outlinePrefix,
    historyWindowStart: task.historyWindowStart,
    historyBusy: historyBusy(task),
    historyLength: task.historyLength,
    messageIdEpoch: task.messageIdEpoch,
    messages: task.messages,
    blocks: task.blocks,
  };
}

export function transcriptFrame(task: TaskState) {
  const refreshing = historyRefreshing(task);
  return {
    browseOnly: task.browseOnly,
    alive: task.alive,
    paused: task.paused,
    compactOutputChars: task.compactOutputChars,
    conditionWait: task.conditionWait,
    driver: task.driver,
    ending: task.ending,
    endRequested: task.endRequested,
    historyOperations: task.historyOperations,
    statusFile: task.statusFile,
    historyReceived: task.historyReceived,
    historyTotal: task.historyTotal,
    historyUserBeforeWindow: task.historyUserBeforeWindow,
    historyWindowStart: task.historyWindowStart,
    isProcessing: task.isProcessing,
    itemEnrichments: task.itemEnrichments,
    messages: task.messages,
    replacementEvents: task.replacementEvents,
    sessionStatus: task.sessionStatus,
    turnWorking: task.turnWorking,
    undoPending: task.undoPending,
    status: task.status,
    historyBusy: historyBusy(task),
    historyRefreshing: refreshing,
    supportsToolCallBackgrounding:
      !refreshing && admits(task, "background_tool_call"),
    canFork: !refreshing && admits(task, "fork"),
    canUndo: !refreshing && admits(task, "undo"),
    canEditMessage: !refreshing && admits(task, "edit_message"),
    canEditRawEvent: !refreshing && admits(task, "edit_raw_event"),
    canSendNow: !refreshing && admits(task, "send_now"),
    canUnsend: !refreshing && admits(task, "unsend"),
    approveRetryRefusal: refusal(task, "approve_retry"),
    browseOnlyApproveRetry:
      task.browseOnly &&
      task.alive &&
      task.inputState !== "stopped" &&
      !task.ending &&
      !task.paused &&
      task.resourceKind === undefined &&
      admits(task, "respond"),
  };
}

export function composer(task: TaskState) {
  const refreshing = historyRefreshing(task);
  const ask = admits(task, "respond") ? task.pendingAskUser : undefined;
  const permission = admits(task, "respond")
    ? task.pendingPermission
    : undefined;
  return {
    canCompose: canCompose(task),
    imageInputUnavailable: task.imageInputUnavailable,
    detailsLoaded: task.detailsLoaded,
    actionRefusals: task.actionRefusals,
    suggestionSendAllowed:
      task.publishedReplay?.suggestionSendAllowed ??
      canTaskActivateSuggestion(task),
    canInterrupt: admits(task, "interrupt"),
    canManage: admits(task, "manage"),
    canPromote: admits(task, "promote"),
    resourceKind: task.resourceKind,
    parentTid: task.parentTid,
    alive: task.alive,
    driver: task.driver,
    ending: task.ending,
    error: task.error,
    browseOnly: task.browseOnly,
    importWorkspaces: task.importWorkspaces,
    importUnavailableReason: task.importUnavailableReason,

    isProcessing: task.isProcessing,
    resumable: task.resumable,
    serverDraft: task.serverDraft,
    serverDraftImages: task.serverDraftImages,
    pendingSeals: task.pendingSeals,
    composerSendBlocked:
      refreshing || !admits(task, "send") || task.composerSendBlocked,
    status: task.status,
    uuid: task.uuid,
    agentDialog: admits(task, "respond") ? task.pendingAgentDialog : undefined,
    askToolUseId: ask?.toolUseId,
    askQuestions: ask?.questions,
    permissionToolUseId: permission?.toolUseId,
    permissionToolName: permission?.toolName,
    permissionToolServer: permission?.tool_server,
    permissionInput: permission?.input,
    permissionReason: permission?.reason,
    permissionExpiresAt: permission?.expiresAt,
    permissionAllowForSession: permission?.allowForSession,
    permissionDenyReason: permission?.denyReason,
  };
}

export const askDraft = (task: TaskState) => ({
  draft: task.pendingAskUser?.draft,
});
export const permissionDraft = (task: TaskState) => ({
  draft: task.pendingPermission?.draft,
});

export function fileViewerData(task: TaskState) {
  return {
    trackedFiles: task.trackedFiles,
    blocks: task.blocks,
    itemIdMap: task.itemIdMap,
  };
}

export interface TimelineNesting {
  messages: readonly DisplayMessage[];
  childrenByParent: TimelineChildren;
}

export function timelineNesting(
  task: TaskState,
  previous?: TimelineNesting,
): TimelineNesting {
  if (previous?.messages === task.messages) return previous;
  return {
    messages: task.messages,
    childrenByParent: groupNestedChildren(
      task.messages,
      previous?.childrenByParent ?? noChildren,
    ),
  };
}
