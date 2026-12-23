import type { PendingSeal } from "./composerModel";
import type { OutboxEntry } from "./protocol";
import type { TaskStatus } from "./protocol";
import type { CydoMeta } from "./protocol";
import type {
  AgentDialogMessage,
  AgentDialogResult,
  AskData,
  HistoryOutlineEntry,
  McpServerStatus,
  McpStatusSnapshot,
  TaskStatusFile,
  TaskLiveModel,
} from "./generated/protocol";
import type { StoredSubmissions } from "./storedSubmissions";
// Shared display types for the UI.
//
// These are the frontend's internal representations — distinct from the
// wire-protocol types in protocol.ts.

import type {
  DraftImageList,
  AskUserQuestionDraft,
  PermissionPromptDraft,
  AskQuestion,
  ModelUsageInfo,
  ItemDenier,
  ItemStartedEvent,
  ItemPermissionStage,
  TaskDiagnosticEvent,
  AgentNoticeEvent,
  AgentContextEvent,
  TurnEndReason,
  ResultMessage,
  SessionContextUsageEvent,
  TaskOverrides,
  TaskActionRefusals,
  DiskUsageView,
  TaskResourceKind,
  SystemTaskStartedMessage,
  SystemTaskNotificationMessage,
  TaskInputState,
  ConditionWaitView,
  UndoCountUnit,
  ImportUnavailableReason,
  TaskHistoryStartMessage,
} from "./protocol";
import type { CarrierWait } from "./generated/protocol";
import type { PatchChunk, PatchHunk } from "./lib/patches";
import { sharedEmptyArray, sharedEmptyMap } from "./writeBatch";

export type { HistoryBoundary } from "./protocol";

export type { CydoMeta } from "./protocol";

export interface AssistantContentBlock {
  type: string;
  text?: string;
  id?: string;
  name?: string;
  tool_server?: string;
  tool_source?: string;
  input?: unknown;
  caller?: { type: string; tool_id?: string };
  extras?: Record<string, unknown>;
  [key: string]: unknown;
}

export interface DisplayMessage {
  id: string;
  type:
    | "user"
    | "diagnostic"
    | "assistant"
    | "tool_result"
    | "system"
    | "result"
    | "summary"
    | "rate_limit"
    | "compact_boundary";
  /** System message subtype — routes to the correct view component. */
  subtype?:
    | "init"
    | "metadata"
    | "status"
    | "compact_boundary"
    | "task_lifecycle"
    | "task_waiting"
    | "control_response"
    | "stop_hook_summary"
    | "stderr"
    | "parse_error";
  content: AssistantContentBlock[];
  model?: string;
  /** 4 = in CyDo's outbox. 3 = written to the harness, awaiting acknowledgement.
   *  2 = acknowledged by the harness, awaiting entry into the LLM's context.
   *  Absent when settled (in the LLM's context). */
  ackState?: 2 | 3 | 4;
  /** Nonce correlating the message to a send, including on receipts with ackState ≥ 2. */
  nonce?: string;
  outboxRow?: {
    label?: "Starting…" | "Queued" | "Sending…";
    images: OutboxEntry["images"];
    recallable: boolean;
  };
  nativeSubmissionUuid?: string;
  correlationId?: string;
  pending?: boolean;
  /** Local user placeholder awaiting its canonical raw-backed replay. */
  isProvisional?: boolean;
  /** Native UUID named by a confirmation received before the canonical replay. */
  expectedNativeUuid?: string;
  /** The agent's queue removed this message without consuming it. */
  removed?: boolean;
  /** Ordered block IDs for assistant messages — references blocks in TaskState.blocks. */
  blockIds?: string[];
  /** True while the assistant turn is still streaming; false after turn/stop. */
  streaming?: boolean;
  /** On a "Task started" row: the task's latest state. */
  taskState?: { status: string; error?: string; terminalNotified?: true };
  taskLifecycle?: SystemTaskStartedMessage | SystemTaskNotificationMessage;
  // Additional metadata for richer display
  isSidechain?: boolean;
  /** The agent withdrew this response (turn/retracted); kept on display. */
  retracted?: boolean;
  isSynthetic?: boolean;
  nativeOrigin?: ItemStartedEvent["native_origin"];
  localCommandRecovery?: ItemStartedEvent["local_command_recovery"];
  isMeta?: boolean;
  /** Agent-reported kinds of a meta message, shown as badges. */
  metaKinds?: string[];
  isSteering?: boolean;
  isCompactSummary?: boolean;
  parentToolUseId?: string | null;
  usage?: { input_tokens: number; output_tokens: number };
  // Result message fields
  resultData?: {
    subtype: string;
    isError: boolean;
    result?: string;
    numTurns: number;
    durationMs: number;
    durationApiMs?: number;
    totalCostUsd?: number;
    usage: { input_tokens: number; output_tokens: number };
    modelUsage?: Record<string, ModelUsageInfo>;
    permissionDenials?: unknown[];
    stopReason?: string | null;
    errors?: string[];
    endReason?: TurnEndReason;
    apiError?: string;
    apiErrorType?: string;
    apiErrorCode?: string;
    deferredToolUse?: NonNullable<ResultMessage["deferred_tool_use"]>;
    startupFailureReason?: string;
    invalidConfigFile?: NonNullable<ResultMessage["invalid_config_file"]>;
  };
  // Rate limit fields
  rateLimitInfo?: {
    status?: string;
    rateLimitType?: string;
    resetsAt?: number;
    overageStatus?: string;
    overageDisabledReason?: string;
  };
  // Compact boundary fields
  compactMetadata?: {
    trigger?: string;
    preTokens?: number;
  };
  // System status
  statusText?: string;
  // Monotonic counter for assigning creation order to blocks
  nextCreationOrder?: number;
  // Original wire-protocol message(s) for "view source"
  rawSource?: unknown;
  /** Full wire event when a user row has a separate display source. */
  originalUserEvent?: ItemStartedEvent;
  /** Backend history sequence number(s) for on-demand raw source fetching. */
  seq?: number | number[];
  /** Extra/unknown fields from the wire protocol, surfaced in the UI. */
  extraFields?: Record<string, unknown>;
  /** Canonical visible-turn anchor used for fork/undo/edit (often a Claude UUID, sometimes synthetic enqueue-N). */
  uuid?: string;
  /** Owner identity for transcript context. History actions use uuid. */
  nativeId?: string;
  /** Stored event that created the current base target. */
  originSeq?: number;
  /** Whether the row is indexed by a stored user event. */
  storedUser?: boolean;
  noticeOrigins?: Map<string, number | undefined>;
  contextRecords?: AgentContextEvent[];
  setupContext?: AgentContextEvent[];
  /** Timestamp of the first event that built this message (AbsTime stdTime units). */
  ts?: number;
  /** Metadata for system-generated user messages. Present only for messages
   *  sent by CyDo on behalf of the user (prompt templates, nudges). */
  cydoMetas?: CydoMeta[];
  diagnostic?: {
    severity: TaskDiagnosticEvent["severity"];
    subject: string;
    hookOutput?: HookOutput;
  };
}

/** User text retained across a history reload until replay reconciliation. */
export interface PreReloadDraft {
  text: string;
  identities: string[];
  removedByUndo?: true;
}

export type ToolResultContent =
  | string
  | Array<{ type: string; text?: string; [key: string]: unknown }>;

export interface ToolResult {
  toolUseId: string;
  content: ToolResultContent;
  isError?: boolean;
  // opaque tool result payload — varies by tool, rendered via ToolCall dispatch
  toolResult?: unknown;
}

export interface NativeTaskRun {
  taskId: string;
  runId?: string;
  foreground: boolean;
  status: string;
  summary?: string;
  error?: string;
  terminalNotified?: true;
}

export type FileEditOp = "add" | "update" | "delete" | "edit" | "write";

export type FileEditStatus = "pending" | "applied" | "cancelled";

export type FileEditSource =
  | "claude-tool"
  | "claude-bashEditDiff"
  | "codex-fileChange"
  | "codex-apply_patch-history"
  | "agy-tool";

export type FileChangePayload =
  | { mode: "full_content"; content: string }
  | { mode: "file_diff"; before: string; after: string }
  | { mode: "chunks"; chunks: PatchChunk[] }
  | { mode: "hunks"; hunks: PatchHunk[] }
  | { mode: "none" };

export interface BashEditDiffFile {
  filePath: string;
  hunks: PatchHunk[];
  created?: boolean;
  deleted?: boolean;
}

export interface BashEditDiff {
  files: BashEditDiffFile[];
  moreFiles: number;
  changedFiles?: string[];
  unavailable?: boolean;
  shared?: boolean;
  skipped?: boolean;
}

/** A single edit operation on a file, linked to a tool call.
 *  Stores only lightweight metadata; file content is resolved on-demand
 *  via resolveEditContent() to avoid memory overhead when the viewer is closed. */
export interface FileEdit {
  toolUseId: string; // links to the tool_use block ID
  messageId: string; // DisplayMessage.id for scroll-to
  filePath: string;
  type: "edit" | "write";
  op?: FileEditOp;
  status?: FileEditStatus;
  payload?: FileChangePayload;
  source?: FileEditSource;
  changeIndex?: number;
  turnId?: string;
}

/** Accumulated state for a single tracked file. */
export interface TrackedFile {
  path: string;
  edits: FileEdit[];
}

/** Unified block type replacing StreamingBlock and AssistantContentBlock for rendering.
 *  Present in TaskState.blocks, keyed by itemId. */
interface BlockBase {
  itemId: string;
  isSidechain?: boolean;
  originSeq?: number;
  text: string; // accumulated text content
  name?: string; // tool name (tool_use)
  toolServer?: string; // MCP server name (e.g. "cydo"); absent for built-ins
  toolSource?: string; // "mcp" for MCP tools; absent for built-ins
  driver?: string; // registered driver name (claude/codex/copilot/pi)
  input?: unknown; // tool input
  ask?: AskData;
  output?: string; // accumulated output (output_delta)
  stdin?: string; // accumulated stdin (stdin_delta)
  completed: boolean; // text/input final: set by item/completed or when the row closes. A tool_use settles only with result.
  creationOrder: number; // monotonic counter for stable ordering
  result?: ToolResult; // tool result (tool_use only, set by item/result)
  nativeTask?: NativeTaskRun;
  priorNativeTasks?: Pick<NativeTaskRun, "taskId" | "runId">[];
  denial?: { by: ItemDenier; reason?: string }; // the agent refused this call unasked (item/denied)
  narration?: boolean; // thinking only: prose written for the user, not reasoning (live only)
  permission?: ItemPermissionStage; // where the permission decision for this call stands (item/permission)
  extras?: Record<string, unknown>;
}

type NonDiagnosticBlockType =
  | "text"
  | "command_output"
  | "thinking"
  | "unrecognized"
  | "user_message";

export type HookOutput = Pick<AgentNoticeEvent, "stdout" | "stderr" | "output">;

export type Block =
  | (BlockBase & { type: NonDiagnosticBlockType })
  | (BlockBase & { type: "tool_use"; contextRecords?: AgentContextEvent[] })
  | (BlockBase & { type: "other"; itemType: string })
  | (BlockBase & {
      type: "diagnostic";
      severity: TaskDiagnosticEvent["severity"];
      subject: string;
      hookOutput?: HookOutput;
    });

export interface SessionInfo {
  version: string;
  sessionId: string;
  cwd: string;
  tools: string[];
  permission_mode: string;
  mcp_servers?: McpServerStatus[];
  agents?: unknown[];
  api_key_source?: string;
  skills?: string[];
  plugins?: unknown[];
  fast_mode_state?: string;
  agent?: string; // "claude" | "codex" | undefined
  agent_name?: string;
}

export type { TaskStatus } from "./protocol";

export interface UndoFileChanges {
  files?: string[];
  insertions?: number;
  deletions?: number;
  failedBackup: number;
}

interface UndoPendingBase {
  anchor: string;
  retainsPrompt: boolean;
}

type UndoPreview = UndoPendingBase & {
  kind: UndoCountUnit;
  scope: string;
  messagesRemoved: number;
  canRevertFiles: boolean;
  filesRequireConversation?: boolean;
  fileChanges?: UndoFileChanges;
};

export type UndoPending =
  | UndoPreview
  | (UndoPendingBase & { kind: "applying"; requestId: string })
  | (UndoPendingBase & {
      kind: "requesting";
      requestId: string;
      shown?: UndoPreview;
    })
  | (UndoPendingBase & { kind: "stale"; shown?: UndoPreview });

export interface PermissionPromptState {
  allowForSession: boolean;
  denyReason: boolean;
  draft: PermissionPromptDraft;
  pendingDraftEdit?: string;
  toolUseId: string;
  toolName: string;
  tool_server?: string;
  input: Record<string, unknown>;
  /** Why the agent's own safety checks flag the call, if they do. */
  reason?: string;
  /** When CyDo denies the call unanswered (Unix ms); absent: never. */
  expiresAt?: number;
}

export function itemBlockKey(messageId: string, itemId: string): string {
  return `${messageId}:${itemId}`;
}

export interface ItemEnrichment {
  waiting?: CarrierWait;
  targetTid?: number;
  qid?: number;
  spawnedTids?: ReadonlyMap<number, number>;
}

export type HistoryRequestKind = "replace" | "expand" | "resume";

export interface HistoryCheckpoint {
  epoch: string;
  generation: number;
  length: number;
  window_start: number;
  cursor?: number;
}

export type RecoveredDraft = { readonly seq: number; readonly text: string };

export type ComposerSendBlock =
  | "unavailable"
  | "loading"
  | "saving"
  | "submitting"
  | "returning"
  | "ending"
  | "paused"
  | "archiving"
  | "unarchiving"
  | "archived";

/** What has been typed into a form dialog, by field key. */
export type AgentDialogDraft = NonNullable<AgentDialogMessage["draft"]>;

/** The head of a task's dialog queue, with the answer sent from here. */
export type PendingAgentDialog = AgentDialogMessage & {
  draft: AgentDialogDraft;
  pendingDraftEdit?: string;
  sending?: AgentDialogResult;
};

export interface TaskState {
  actionRefusals?: TaskActionRefusals;
  usageAgent?: string;
  usageModel?: string;
  liveModel?: TaskLiveModel;
  inputState: TaskInputState;
  uuid: string;
  tid: number | null;
  status: TaskStatus;
  messages: DisplayMessage[];
  streamingMessageCount: number;
  lastStderrRowId: string | undefined;
  replacementEvents: Map<number, import("./protocol").AgnosticEvent>;
  sessionInfo: SessionInfo | null;
  model: string | null;
  diskCleanup: { pending: boolean; error?: string } | null;
  diskUsage: {
    requestId: string;
    pending: boolean;
    queued: boolean;
    view?: DiskUsageView;
    error?: string;
  } | null;
  mcpStatus: McpStatusSnapshot | null;
  mcpRowWrites: ReadonlyMap<string, { error?: string }>;
  sessionStatus?: string | null;
  livePermissionMode?: string;
  compactOutputChars?: number | null;
  turnWorking: boolean;
  isProcessing: boolean;
  ending: boolean;
  endRequested: boolean;
  canKill: boolean;
  killScope?: string;
  paused: boolean;
  imageInputUnavailable?: string;
  needsAttention: boolean;
  hasPendingQuestion: boolean;
  totalCost?: number;
  contextUsage?: {
    usedTokens: number;
    contextWindow: number;
    autoCompactTokens?: number;
    event: SessionContextUsageEvent;
    seq?: number;
  };
  alive: boolean;
  resumable: boolean;
  browseOnly: boolean;
  importWorkspaces?: readonly string[];
  importUnavailableReason?: ImportUnavailableReason;
  agentBound: boolean;
  firstSubmissionAccepted: boolean;
  detailsLoaded: boolean;
  conditionWait?: ConditionWaitView;
  msgIdCounter: number;
  messageIdEpoch: number;
  historyRowLineage?: Pick<TaskHistoryStartMessage, "epoch" | "generation">;
  title?: string;
  /** Whether the transcript is current through a completed history reply. */
  historyLoaded: boolean;
  /** Latched true once history has loaded at least once; never resets.
   *  Used to keep tasks the user has visited rendered in the DOM across
   *  task_reload cycles, so InputBox doesn't unmount mid-interaction. */
  everLoaded: boolean;
  /** Total number of history events expected (from task_history_start). */
  historyTotal?: number;
  /** Number of history events received so far during loading. */
  historyReceived?: number;
  historyIdentity?: Pick<TaskState, "driver" | "agentName">;
  historyWindowStart: number;
  outlinePrefix: readonly HistoryOutlineEntry[];
  storedSubmissions?: StoredSubmissions;
  historyLength: number;
  historyCheckpoint?: HistoryCheckpoint;
  pendingCheckpoint?: HistoryCheckpoint;
  resume?:
    | {
        phase: "awaiting";
        candidate: import("./historyReplayReset").StashedHistory;
      }
    | { phase: "applying"; historyLength: number };
  historyUserBeforeWindow: boolean;
  historyWindowRequest?: number;
  historyRequests: readonly HistoryRequestKind[];
  historyReplyStarted: boolean;
  historyReloadCycle?: "awaiting" | "replayed";
  /** User message candidates captured at the start of an in-flight reconciliation
   *  cycle. Set on the first task_reload that opens a cycle; cleared at the
   *  closing task_history_end. Untouched by intermediate reloads. */
  preReloadDrafts?: PreReloadDraft[];
  /** Unsend and replay recoveries awaiting composer acknowledgement, oldest first. */
  recoveredDrafts: readonly RecoveredDraft[];
  /** Last sequence assigned by a recovery producer, retained after acknowledgement. */
  recoveredDraftSeq: number;
  workspace?: string;
  projectPath?: string;
  effectiveCwd?: string;
  agent_session_id: string;
  /** Parent task ID (0 or undefined = no parent). */
  parentTid?: number;
  resourceKind?: Exclude<TaskResourceKind, "whole_session">;
  resourceId?: string;
  resourceToolUseId?: string;
  resourceMissing?: boolean;
  /** Number of direct children in the current full task snapshot. */
  childCount: number;
  /** Relation type to parent (e.g. "fork"). */
  relationType?: string;
  creatorTid?: number;
  statusFile: TaskStatusFile | null;
  historyOperations: import("./protocol").HistoryOperations | null;
  /** Current task type (e.g. "conversation", "plan", "implement"). */
  taskType?: string;
  /** Current user-facing entry point (e.g. "agentic", "direct", "isolated"). */
  entryPoint?: string;
  /** Configured agent key (e.g. "work-claude", "codex"). */
  agentName?: string;
  /** Runtime driver identity from task snapshots and session/init. */
  driver?: string;
  /** Configured driver identity from task snapshots, for display and agent selection. */
  configuredDriver?: string;
  archived?: boolean;
  archiving?: boolean;
  /** Why the task failed (catalog field, persisted; see TaskCatalogRow.error) */
  error?: string;
  /** Task creation timestamp (unix millis), undefined if not set. */
  createdAt?: number;
  /** Last activity timestamp (unix millis), undefined if not set. */
  lastActive?: number;
  /** Pending undo confirmation (set by dry_run preview, cleared on confirm/dismiss). */
  undoPending?: UndoPending | null;
  /** Undo result output to display as a transient banner (null when not showing). */
  undoResult?: {
    output: string;
    skipped?: { total: number; failedBackup?: number };
  } | null;
  /** Server-provided draft for initial hydration on page load. */
  // Last server draft observation. Controlled editor text lives in the reducer.
  serverDraft?: string;
  draftRev: number;
  draftReturn?: { reason?: string };
  outbox: OutboxEntry[];
  pendingSeals: readonly PendingSeal[];
  composerSendBlock?: ComposerSendBlock | null;
  ordinaryDraftPresent?: boolean;
  publishedReplay?: {
    canCompose: boolean;
    composerSendBlock: ComposerSendBlock | null | undefined;
    draftIndicatorPresent: boolean;
    suggestionSendAllowed: boolean;
  };
  serverDraftImages: DraftImageList;
  overrides?: TaskOverrides;
  pendingAgentDialog?: PendingAgentDialog | null;
  /** Pending AskUserQuestion from the agent, waiting for user response. */
  pendingAskUser?: {
    toolUseId: string;
    questions: AskQuestion[];
    draft: AskUserQuestionDraft;
    pendingDraftEdit?: string;
  } | null;
  /** Pending permission prompt. Undefined until the server establishes it. */
  pendingPermission?: PermissionPromptState | null;
  /** Files modified by the agent, keyed by absolute file path. */
  trackedFiles: Map<string, TrackedFile>;
  trackedEditPathsByToolUseId: Map<string, Map<string, true>>;
  /** Flat block store keyed by unique block key — source of truth for assistant message content. */
  blocks: Map<string, Block>;
  /** Maps raw event item_id → block key (item IDs are only unique within a turn). */
  itemIdMap: Map<string, string>;
  /** Enrichments keyed by the message-scoped block key. */
  itemEnrichments: Map<string, ItemEnrichment>;
}

let nextTaskKey = 0;

const noMcpRowWrites: TaskState["mcpRowWrites"] = new Map();

export function makeTaskState(
  tid: number | null = null,
  alive: boolean = false,
  resumable: boolean = false,
  title?: string,
  historyLoaded: boolean = false,
  workspace?: string,
  projectPath?: string,
  parentTid?: number,
  relationType?: string,
  status: TaskStatus = "pending",
  isProcessing: boolean = false,
  ending: boolean = false,
  needsAttention: boolean = false,
  hasPendingQuestion: boolean = false,
  taskType?: string,
  archived: boolean = false,
  createdAt?: number,
  lastActive?: number,
  agentName?: string,
  entryPoint?: string,
  archiving: boolean = false,
  canKill: boolean = alive,
  killScope?: string,
  driver?: string,
): TaskState {
  return {
    uuid: `t:${++nextTaskKey}`,
    inputState: "stopped",
    draftRev: 0,
    outbox: [],
    pendingSeals: sharedEmptyArray,
    serverDraftImages: { images: sharedEmptyArray, seq: 0 },
    recoveredDrafts: sharedEmptyArray,
    recoveredDraftSeq: 0,
    tid,
    status,
    messages: sharedEmptyArray,
    streamingMessageCount: 0,
    lastStderrRowId: undefined,
    replacementEvents: sharedEmptyMap,
    sessionInfo: null,
    model: null,
    diskCleanup: null,
    diskUsage: null,
    mcpStatus: null,
    mcpRowWrites: noMcpRowWrites,
    agent_session_id: "",
    sessionStatus: null,
    statusFile: null,
    compactOutputChars: null,
    turnWorking: false,
    isProcessing,
    ending,
    endRequested: false,
    canKill,
    killScope,
    paused: false,
    needsAttention,
    hasPendingQuestion,
    alive,
    resumable,
    browseOnly: false,
    agentBound: false,
    firstSubmissionAccepted: false,
    detailsLoaded: true,
    msgIdCounter: 0,
    messageIdEpoch: 0,
    historyWindowStart: 0,
    outlinePrefix: sharedEmptyArray,
    historyLength: 0,
    historyUserBeforeWindow: false,
    historyRequests: sharedEmptyArray,
    historyReplyStarted: false,
    title,
    historyLoaded,
    workspace,
    projectPath,
    parentTid,
    childCount: 0,
    relationType,
    everLoaded: historyLoaded,
    historyOperations: null,
    taskType,
    entryPoint,
    agentName,
    driver,
    configuredDriver: driver,
    archived,
    archiving: archiving || false,
    createdAt: createdAt || undefined,
    lastActive: lastActive || undefined,
    trackedFiles: sharedEmptyMap,
    trackedEditPathsByToolUseId: sharedEmptyMap,
    blocks: sharedEmptyMap,
    itemIdMap: sharedEmptyMap,
    itemEnrichments: sharedEmptyMap,
  };
}
