import type { DraftImageList } from "./generated/protocol";

// Agent-agnostic protocol types.
//
// Agnostic event types are generated from D structs in source/cydo/protocol/package.d.
// Run `npm run generate` in web/ to create the untracked ./generated/protocol module.

// ---------------------------------------------------------------------------
// Generated event types (re-exported from ./generated/protocol)
// ---------------------------------------------------------------------------

export type {
  AgentUsageMessage,
  AgentUsageMeasureMessage,
  AgentUsageRowMessage,
  AskUserQuestionDraftAnswer,
  AskUserDraftUpdatedMessage,
  DraftImage,
  DraftImageList,
  DraftImageUploadResponse,
  DraftImagesUpdatedMessage,
  RemoveDraftImagesRequest,
  PermissionDraftUpdatedMessage,
  PermissionPromptDraft,
  PermissionPromptTimeoutCancelledMessage,
  TaskCapabilities,
  TaskResourceKind,
  HeicConversionStatus,
  ServerStatusMessage,
  WorkspacesListMessage,
  TaskReloadReason,
  TaskReloadMessage,
  BrowserSubmissionRejectionKind,
  BrowserSubmissionDuplicateEvent,
  BrowserSubmissionRejectedEvent,
  ContentBlock,
  HistoryBoundary,
  UsageInfo,
  ModelUsageInfo,
  CompactMetadata,
  RateLimitInfo,
  ControlResponse,
  SessionInitEvent,
  SessionMetadataEvent,
  SessionStatusEvent,
  TurnWorkingEvent,
  SessionCompactedEvent,
  TurnResultEvent,
  TurnEndReason,
  ItemDenier,
  ItemPermissionStage,
  SessionSummaryEvent,
  SessionCostEvent,
  SessionRateLimitEvent,
  TaskStartedEvent,
  TaskNotificationEvent,
  TaskUpdatedEvent,
  TurnRetractedEvent,
  ControlResponseEvent,
  ProcessStderrEvent,
  ProcessExitEvent,
  TaskDiagnosticEvent,
  AgentNoticeEvent,
  AgentContextEvent,
  CommandOutputEvent,
  ItemStartedEvent,
  ItemDeltaEvent,
  ItemAbandonedEvent,
  ItemCompletedEvent,
  ItemResultEvent,
  ItemDeniedEvent,
  ItemPermissionEvent,
  TurnStopEvent,
  TurnDeltaEvent,
  UserMessageConsumedEvent,
  UserMessageOriginEvent,
  AgentUnrecognizedEvent,
  CydoItemEnrichedEvent,
  CydoTaskWaitingEvent,
  TaskOverrides,
  TaskPromptsMessage,
  TaskSettingsDefaults,
  TaskSettingsMessage,
  TaskTypeChangeChoice,
} from "./generated/protocol";
import type { TaskCapabilities, TaskResourceKind } from "./generated/protocol";

import type {
  AgentUsageMessage,
  ServerSidebarUi,
  ServerStatusMessage,
  WorkspacesListMessage,
  ServerUsageUi,
  BrowserSubmissionDuplicateEvent,
  BrowserSubmissionRejectedEvent,
  TaskReloadMessage,
  UsageInfo,
  SessionInitEvent,
  SessionMetadataEvent,
  SessionStatusEvent,
  TurnWorkingEvent,
  SessionCompactedEvent,
  TurnResultEvent,
  SessionSummaryEvent,
  SessionCostEvent,
  SessionRateLimitEvent,
  TaskStartedEvent,
  TaskNotificationEvent,
  TaskUpdatedEvent,
  TurnRetractedEvent,
  ControlResponseEvent,
  ProcessStderrEvent,
  ProcessExitEvent,
  TaskDiagnosticEvent,
  AgentNoticeEvent,
  AgentContextEvent,
  CommandOutputEvent,
  ItemStartedEvent,
  ItemDeltaEvent,
  ItemAbandonedEvent,
  ItemCompletedEvent,
  ItemResultEvent,
  ItemDeniedEvent,
  ItemPermissionEvent,
  TurnStopEvent,
  TurnDeltaEvent,
  UserMessageConsumedEvent,
  UserMessageOriginEvent,
  AgentUnrecognizedEvent,
  CydoItemEnrichedEvent,
  CydoTaskWaitingEvent,
  TaskOverrides,
  TaskPromptsMessage,
  TaskSettingsMessage,
} from "./generated/protocol";
import type { TaskStatus } from "./types";

// ---------------------------------------------------------------------------
// Backwards-compatible type aliases (old names → generated types)
// ---------------------------------------------------------------------------

export type Usage = UsageInfo;
export type SystemInitMessage = SessionInitEvent;
export type SystemMetadataMessage = SessionMetadataEvent;
export type SystemStatusMessage = SessionStatusEvent;
export type SystemCompactBoundaryMessage = SessionCompactedEvent;
export type ResultMessage = TurnResultEvent;
export type SummaryMessage = SessionSummaryEvent;
export type RateLimitEventMessage = SessionRateLimitEvent;
export type SystemTaskStartedMessage = TaskStartedEvent;
export type SystemTaskNotificationMessage = TaskNotificationEvent;
export type ControlResponseMessage = ControlResponseEvent;
export type ExitMessage = ProcessExitEvent;
export type StderrMessage = ProcessStderrEvent;

// ---------------------------------------------------------------------------
// Hand-written types: not generated (no corresponding D struct)
// ---------------------------------------------------------------------------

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

export interface UserContentBlock {
  type: string;
  text?: string;
  tool_use_id?: string;
  content?: unknown;
  is_error?: boolean;
  [key: string]: unknown;
}

export interface SystemStopHookSummaryMessage {
  type: "system";
  subtype: "stop_hook_summary";
  hookCount: number;
  hookInfos: Array<{
    command: string;
    durationMs: number;
    [key: string]: unknown;
  }>;
  hookErrors: Array<unknown>;
  preventedContinuation: boolean;
  hasOutput: boolean;
  [key: string]: unknown;
}

// ---------------------------------------------------------------------------
// Union event types
// ---------------------------------------------------------------------------

// Agent-agnostic event union (live stream + JSONL history)
export type AgnosticEvent =
  | SessionInitEvent
  | SessionMetadataEvent
  | SessionStatusEvent
  | TurnWorkingEvent
  | SessionCompactedEvent
  | SystemStopHookSummaryMessage
  | TaskStartedEvent
  | TaskNotificationEvent
  | TaskUpdatedEvent
  | TurnRetractedEvent
  | TurnResultEvent
  | SessionSummaryEvent
  | SessionCostEvent
  | SessionRateLimitEvent
  | ItemStartedEvent
  | ItemDeltaEvent
  | ItemAbandonedEvent
  | ItemCompletedEvent
  | ItemResultEvent
  | ItemDeniedEvent
  | ItemPermissionEvent
  | TurnDeltaEvent
  | TurnStopEvent
  | UserMessageConsumedEvent
  | UserMessageOriginEvent
  | ControlResponseEvent
  | ProcessExitEvent
  | TaskDiagnosticEvent
  | AgentNoticeEvent
  | AgentContextEvent
  | CommandOutputEvent
  | ProcessStderrEvent
  | AgentUnrecognizedEvent
  | CydoItemEnrichedEvent
  | CydoTaskWaitingEvent;

export const agnosticEventTypes: Record<AgnosticEvent["type"], true> = {
  "session/init": true,
  "session/metadata": true,
  "session/status": true,
  "turn/working": true,
  "session/compacted": true,
  system: true,
  "task/started": true,
  "task/notification": true,
  "task/updated": true,
  "turn/retracted": true,
  "turn/result": true,
  "session/summary": true,
  "session/cost": true,
  "session/rate_limit": true,
  "item/started": true,
  "item/delta": true,
  "item/abandoned": true,
  "item/completed": true,
  "item/result": true,
  "item/denied": true,
  "item/permission": true,
  "turn/delta": true,
  "turn/stop": true,
  "user_message/consumed": true,
  "user_message/origin": true,
  "control/response": true,
  "process/exit": true,
  "cydo/task_diagnostic": true,
  "agent/notice": true,
  "agent/context": true,
  "agent/command_output": true,
  "process/stderr": true,
  "agent/unrecognized": true,
  "cydo/item_enriched": true,
  "cydo/task_waiting": true,
};

export type TaskMessage = { tid: number; event: AgnosticEvent };

// Control messages from our backend (not Claude Code) — plain interfaces
export interface TaskCreatedMessage {
  type: "task_created";
  tid: number;
  capabilities: TaskCapabilities;
  workspace?: string;
  project_path?: string;
  parent_tid?: number;
  relation_type?: string;
  correlation_id?: string;
  agent_name?: string;
}
export type ImportUnavailableReason =
  | "uncovered"
  | "profile-mismatch-only"
  | "owned"
  | "other";

export interface TaskListEntry {
  tid: number;
  alive: boolean;
  resumable: boolean;
  browse_only: boolean;
  import_workspaces?: string[] | null;
  import_unavailable_reason?: ImportUnavailableReason;
  agent_bound: boolean;
  first_submission_accepted?: boolean;
  isProcessing: boolean;
  ending?: boolean;
  end_requested?: boolean;
  canKill?: boolean;
  killScope?: string | null;
  paused?: boolean;
  pause_unavailable?: string | null;
  needsAttention?: boolean;
  hasPendingQuestion?: boolean;
  notificationBody?: string;
  title?: string;
  workspace?: string;
  project_path?: string;
  effective_cwd?: string;
  parent_tid?: number;
  child_count: number;
  relation_type?: string;
  creator_tid?: number;
  status?: TaskStatus;
  task_type?: string;
  entry_point?: string;
  agent_name?: string;
  driver?: string | null;
  runtime_driver?: string | null;
  usage_agent?: string | null;
  usage_model?: string;
  archived?: boolean;
  archiving?: boolean;
  draft?: string;
  draft_images?: DraftImageList;
  error?: string;
  created_at?: number;
  last_active?: number;
  overrides?: TaskOverrides;
  capabilities: TaskCapabilities;
  resource_kind?: Exclude<TaskResourceKind, "whole_session"> | null;
  resource_id?: string | null;
  resource_missing?: boolean;
  tool_use_id?: string | null;
}
export interface TasksListMessage {
  type: "tasks_list";
  complete: boolean;
  tasks: TaskListEntry[];
}
export interface TaskUpdatedMessage {
  type: "task_updated";
  task: TaskListEntry;
}
export interface FocusHintMessage {
  type: "focus_hint";
  from_tid: number;
  to_tid: number;
}
export interface TitleUpdateMessage {
  type: "title_update";
  tid: number;
  title: string;
}
export interface TaskHistoryStartMessage {
  type: "task_history_start";
  tid: number;
  total: number;
  window_start: number;
  history_length: number;
  user_before_window: boolean;
}
export interface TaskHistoryEndMessage {
  type: "task_history_end";
  tid: number;
}
export type EntryPointInfo = import("./generated/protocol").EntryPointEntry;

export interface ModelChoice {
  name: string;
  model: string;
  effort: string;
}

export interface AgentInfo {
  name: string;
  driver: string;
  display_name?: string;
  availability: "available" | "not_installed" | "unavailable";
  unavailable_reason?: string;
  supports_effort?: boolean;
  supports_live_model_change?: boolean;
  models?: ModelChoice[];
  pool_members?: string[];
  pool_strategy?: "round_robin" | "least_recently_used" | "score" | "";
}

export interface TaskTypesListMessage {
  type: "task_types_list";
  workspace: string;
  project_path: string;
  entry_points: EntryPointInfo[];
  type_info: import("./generated/protocol").TypeInfoEntry[];
  default_task_type?: string;
}
export interface ProjectTaskTypesListMessage {
  type: "project_task_types_list";
  workspace: string;
  project_path: string;
  entry_points: EntryPointInfo[];
  type_info: import("./generated/protocol").TypeInfoEntry[];
}
export interface AgentsListMessage {
  type: "agents_list";
  agents: AgentInfo[];
  default_agent?: string;
}
export type HistoryOperationMechanism =
  | "jsonl"
  | "codex_native"
  | "claude_native";
export interface HistoryOperationKinds {
  user?: HistoryOperationMechanism;
  /** The conversation's first user message. */
  first_user?: HistoryOperationMechanism;
  provisional_user?: HistoryOperationMechanism;
  agent_turn?: HistoryOperationMechanism;
}
export type CompactionMechanism =
  | "claude_command"
  | "codex_native"
  | "pi_native";
export interface CompactOperation {
  mechanism: CompactionMechanism;
  instructions?: boolean;
  ready?: boolean;
}
export interface HistoryOperations {
  fork: HistoryOperationKinds;
  undo: HistoryOperationKinds;
  edit_message?: boolean;
  edit_raw_event?: boolean;
  codex_undo_state?: string;
  compact?: CompactOperation;
}
export interface HistoryOperationsMessage {
  type: "history_operations";
  tid: number;
  history_operations: HistoryOperations;
  undo_history_appended?: boolean;
}
export interface ErrorMessage {
  type: "error";
  message: string;
  tid?: number;
  operation?: "undo_preview" | "undo" | "request_history";
  correlation_id?: string;
}
export type UndoCountUnit = "codex_turns" | "history_entries";
export interface UndoPreviewMessage {
  type: "undo_preview";
  tid: number;
  correlation_id: string;
  messages_removed: number;
  count_unit: UndoCountUnit;
  can_revert_files: boolean;
  scope: string;
  file_changes?: {
    files_changed?: string[];
    insertions: number;
    deletions: number;
  };
}
export interface UndoResultMessage {
  type: "undo_result";
  tid: number;
  output: string;
  correlation_id?: string;
}
export interface SuggestionsUpdateMessage {
  type: "suggestions_update";
  tid: number;
  suggestions: string[];
  trace_id?: string;
}
export interface AskUserQuestionOption {
  label: string;
  description: string;
}

export interface AskUserQuestionItem {
  header: string;
  question: string;
  options: AskUserQuestionOption[];
  multiSelect?: boolean;
}

export interface AskUserQuestionSubmittedAnswer {
  selectedOptions: string[];
  customText?: string;
}

export interface AskUserQuestionResultAnswer extends AskUserQuestionSubmittedAnswer {
  question: string;
}

export interface AskUserQuestionControlMessage {
  type: "ask_user_question";
  tid: number;
  tool_use_id: string;
  questions: AskUserQuestionItem[];
  draft: import("./generated/protocol").AskUserQuestionDraftAnswer[];
}
export interface PermissionPromptControlMessage {
  type: "permission_prompt";
  tid: number;
  tool_use_id: string;
  tool_name: string;
  name: string;
  tool_server?: string;
  tool_source?: string;
  input: Record<string, unknown>;
  /** Why the agent's own safety checks flag the call, if they do. */
  reason?: string;
  /** When CyDo denies the call unanswered (Unix ms); absent: never. */
  expires_at?: number;
  draft: import("./generated/protocol").PermissionPromptDraft;
}
export interface DraftUpdatedMessage {
  type: "draft_updated";
  tid: number;
  old_draft: string;
  new_draft: string;
}
export type UsageUiConfig = ServerUsageUi;
export type SidebarUiConfig = Partial<ServerSidebarUi>;

export interface HistoryUiConfig {
  initial_events: number;
}

export interface UiConfig {
  performance?: import("./generated/protocol").ServerPerformanceUi;
  sidebar?: SidebarUiConfig;
  usage?: UsageUiConfig;
  history?: HistoryUiConfig;
}

export interface TaskDeletedMessage {
  type: "task_deleted";
  tid: number;
}
export interface Notice {
  level: "info" | "warning" | "alert";
  description: string;
  impact: string;
  action?: string;
  action_kind?: string;
  action_parts?: { kind: "text" | "code"; text: string }[];
}
export interface NoticesListMessage {
  type: "notices_list";
  notices: Record<string, Notice>;
}
export interface ScanStatusMessage {
  type: "scan_status";
  scanning: boolean;
}
export type ControlMessage =
  | TaskCreatedMessage
  | TasksListMessage
  | TaskUpdatedMessage
  | TaskPromptsMessage
  | TaskSettingsMessage
  | TaskReloadMessage
  | FocusHintMessage
  | TitleUpdateMessage
  | TaskHistoryStartMessage
  | TaskHistoryEndMessage
  | WorkspacesListMessage
  | TaskTypesListMessage
  | ProjectTaskTypesListMessage
  | AgentsListMessage
  | HistoryOperationsMessage
  | BrowserSubmissionDuplicateEvent
  | BrowserSubmissionRejectedEvent
  | ErrorMessage
  | UndoPreviewMessage
  | UndoResultMessage
  | SuggestionsUpdateMessage
  | AskUserQuestionControlMessage
  | import("./generated/protocol").AskUserDraftUpdatedMessage
  | PermissionPromptControlMessage
  | import("./generated/protocol").PermissionPromptTimeoutCancelledMessage
  | import("./generated/protocol").PermissionDraftUpdatedMessage
  | DraftUpdatedMessage
  | import("./generated/protocol").DraftImagesUpdatedMessage
  | import("./generated/protocol").TaskWriteResultMessage
  | ServerStatusMessage
  | TaskDeletedMessage
  | NoticesListMessage
  | AgentUsageMessage
  | ScanStatusMessage;
