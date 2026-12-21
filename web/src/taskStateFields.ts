import type { TaskState } from "./types";

export type FieldClass =
  | "history"
  | "window"
  | "carried"
  | "snapshot"
  | "catalog"
  | "sync"
  | "connection";

export const taskStateFieldClasses = {
  uuid: "carried",
  detailsLoaded: "connection",
  conditionWait: "connection",
  imageInputUnavailable: "catalog",
  capabilities: "catalog",
  configuredDriver: "catalog",
  messageIdEpoch: "carried",
  historyRowLineage: "carried",
  pauseUnavailable: "connection",
  paused: "catalog",
  resourceId: "catalog",
  resourceKind: "catalog",
  resourceMissing: "catalog",
  resourceToolUseId: "catalog",
  usageAgent: "catalog",
  usageModel: "catalog",
  tid: "catalog",
  status: "catalog",
  messages: "history",
  streamingMessageCount: "history",
  lastStderrRowId: "history",
  replacementEvents: "history",
  sessionInfo: "history",
  model: "history",
  sessionStatus: "snapshot",
  diskCleanup: "connection",
  diskUsage: "connection",
  mcpStatus: "snapshot",
  mcpRowWrites: "connection",
  livePermissionMode: "snapshot",
  compactOutputChars: "snapshot",
  turnWorking: "snapshot",
  isProcessing: "catalog",
  ending: "catalog",
  endRequested: "catalog",
  canKill: "catalog",
  killScope: "connection",
  needsAttention: "catalog",
  hasPendingQuestion: "catalog",
  totalCost: "history",
  contextUsage: "history",
  alive: "catalog",
  resumable: "catalog",
  inputState: "connection",
  browseOnly: "catalog",
  importWorkspaces: "connection",
  importUnavailableReason: "connection",
  agentBound: "catalog",
  firstSubmissionAccepted: "catalog",
  msgIdCounter: "carried",
  title: "catalog",
  historyLoaded: "sync",
  everLoaded: "carried",
  historyTotal: "sync",
  historyReceived: "sync",
  historyIdentity: "history",
  historyWindowStart: "window",
  outlinePrefix: "window",
  storedSubmissions: "history",
  // Outbox-owned rows within messages also belong to the current connection.
  historyLength: "window",
  historyCheckpoint: "window",
  pendingCheckpoint: "sync",
  resume: "sync",
  historyUserBeforeWindow: "window",
  historyWindowRequest: "carried",
  historyRequests: "sync",
  historyReplyStarted: "sync",
  historyReloadCycle: "sync",
  preReloadDrafts: "sync",
  recoveredDrafts: "connection",
  recoveredDraftSeq: "connection",
  workspace: "catalog",
  projectPath: "catalog",
  effectiveCwd: "catalog",
  agent_session_id: "catalog",
  parentTid: "catalog",
  childCount: "catalog",
  relationType: "catalog",
  creatorTid: "connection",
  historyOperations: "snapshot",
  statusFile: "snapshot",
  taskType: "catalog",
  entryPoint: "catalog",
  // Stored init values override these detail defaults at a validated graft.
  agentName: "catalog",
  driver: "connection",
  archived: "catalog",
  archiving: "catalog",
  error: "catalog",
  createdAt: "connection",
  lastActive: "catalog",
  undoPending: "connection",
  undoResult: "connection",
  serverDraft: "catalog",
  draftRev: "catalog",
  outbox: "catalog",
  pendingSeals: "connection",
  composerSendBlocked: "connection",
  ordinaryDraftPresent: "connection",
  publishedReplay: "connection",
  serverDraftImages: "catalog",
  overrides: "catalog",
  pendingAgentDialog: "snapshot",
  pendingAskUser: "snapshot",
  pendingPermission: "snapshot",
  trackedFiles: "history",
  trackedEditPathsByToolUseId: "history",
  blocks: "history",
  itemIdMap: "history",
  itemEnrichments: "history",
} as const satisfies { readonly [K in keyof TaskState]-?: FieldClass };

type Classes = typeof taskStateFieldClasses;
export type FieldsOf<C extends FieldClass> = {
  [K in keyof Classes]: Classes[K] extends C ? K : never;
}[keyof Classes];

export function fieldsOfClass<C extends FieldClass>(
  ...classes: C[]
): FieldsOf<C>[] {
  return (Object.keys(taskStateFieldClasses) as (keyof Classes)[]).filter(
    (field): field is FieldsOf<C> =>
      classes.some((category) => category === taskStateFieldClasses[field]),
  );
}
