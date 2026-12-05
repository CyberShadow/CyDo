export type TurnEndReason = "unspecified" | "completed" | "interrupted" | "hook_stopped" | "context_limit" | "max_turns" | "auto_mode_stopped";

export type TaskDiagnosticSeverity = "info" | "warning" | "error";

export type ContextOwnerKind = "message" | "tool";

export type ContextRecordKind = "model_context" | "bookkeeping";

export type BrowserSubmissionRejectionKind = "validation" | "invalid_message_nonce" | "task_unavailable" | "task_archiving" | "native_undo_refused" | "history_cancelled" | "delivery_failed" | "attachment_rejected" | "session_ended";

export type ItemDenier = "classifier" | "settingsRule" | "backgroundAgent";

export type ItemPermissionStage = "asked" | "answered" | "accepted" | "withdrawn";

export interface ContentBlock {
  type: string;
  text?: string;
  id?: string;
  name?: string;
  input?: unknown;
  data?: string;
  media_type?: string;
  extras?: Record<string, unknown>;
}

export interface UsageInfo {
  input_tokens: number;
  output_tokens: number;
}

export interface ModelUsageInfo {
  input_tokens?: number;
  output_tokens?: number;
  [key: string]: unknown;
}

export interface CompactMetadata {
  trigger?: string;
  pre_tokens?: number;
}

export interface DeferredToolUse {
  id: string;
  name: string;
  input: unknown;
}

export interface InvalidConfigFile {
  path: string;
  is_global: boolean;
  backup_searched: boolean;
  backup_path?: string;
}

export interface RateLimitInfo {
  status?: string;
  rateLimitType?: string;
  resetsAt?: number;
  utilization?: number;
  overageStatus?: string;
  overageResetsAt?: number;
  overageDisabledReason?: string;
  isUsingOverage?: boolean;
  surpassedThreshold?: number;
  [key: string]: unknown;
}

export interface ControlResponse {
  subtype?: string;
  request_id?: string;
  [key: string]: unknown;
}

export interface ContextOwner {
  kind: ContextOwnerKind;
  id: string;
}

export interface HistoryBoundary {
  anchor: string;
  kind: "user" | "provisional_user" | "agent_turn";
  checkpoint_uuid?: string;
}

export interface LocalCommandRecovery {
  role: "invocation" | "output";
  command?: string;
}

export interface ItemEnrichmentSpawnedChild {
  spec_index: number;
  child_tid: number;
}

export type UsageColoring = "pace" | "percent";

export type SidebarOrder = "oldest_first" | "newest_first";

export type SidebarSort = "creation" | "activity";

export type DirectoryEntryKind = "directory" | "file" | "other" | "broken_symlink";

export type GitChangeStatus = "added" | "copied" | "deleted" | "modified" | "renamed" | "type_changed";

export type GitFileDiffKind = "text" | "binary" | "too_large" | "no_content_change";

export type GitReferenceStatus = "resolved" | "ambiguous" | "not_a_commit" | "too_large" | "not_found";

export type TaskReloadReason = "exit" | "edit" | "continuation" | "history_lineage" | "history_unavailable" | "undo";

export interface ServerUsageUi {
  coloring: UsageColoring;
  remaining: boolean;
}

export interface ServerSidebarUi {
  order: SidebarOrder;
  sort: SidebarSort;
}

export interface ServerHistoryUi {
  initial_events: number;
}

export interface ServerUi {
  usage: ServerUsageUi;
  sidebar: ServerSidebarUi;
  history: ServerHistoryUi;
}

export interface HeicConversionStatus {
  available: boolean;
  reason?: string;
}

export interface ServerStatusMessage {
  type: "server_status";
  auth_enabled: boolean;
  dev_mode: boolean;
  build_id: string;
  protocol_fingerprint: string;
  ui: ServerUi;
  heic_conversion: HeicConversionStatus;
  custom_css?: string;
}

export interface DirectoryEntry {
  name: string;
  kind: DirectoryEntryKind;
  symlink_target?: string;
  name_lossy?: boolean;
  size?: number | null;
}

export interface DirectoryListing {
  entries: DirectoryEntry[];
  total: number;
}

export interface GitPerson {
  name: string;
  email: string;
  date: string;
}

export interface GitChangedFile {
  status: GitChangeStatus;
  path: string;
  old_path?: string;
  old_mode: string;
  new_mode: string;
  old_oid: string;
  new_oid: string;
  binary: boolean;
  added: number;
  deleted: number;
  path_lossy?: boolean;
}

export interface GitMessageReference {
  text: string;
  hash: string;
}

export interface GitCommitView {
  repository: string;
  hash: string;
  parents: string[];
  author: GitPerson;
  committer: GitPerson;
  subject: string;
  body: string;
  message_references: GitMessageReference[];
  files: GitChangedFile[];
  total_files: number;
  total_added: number;
  total_deleted: number;
}

export interface GitDiffHunk {
  old_start: number;
  old_lines: number;
  new_start: number;
  new_lines: number;
  lines: string[];
}

export interface GitFileDiff {
  kind: GitFileDiffKind;
  hunks: GitDiffHunk[];
}

export interface GitCommitReference {
  hash: string;
  repositories: string[];
}

export interface GitCommitSubjectsRequest {
  references: GitCommitReference[];
}

export interface GitCommitSubject {
  status: GitReferenceStatus;
  repository?: string;
  hash?: string;
  subject?: string;
  reason?: string;
}

export interface GitCommitSubjects {
  results: GitCommitSubject[];
}

export interface TaskReloadMessage {
  type: "task_reload";
  tid: number;
  reason: TaskReloadReason;
  undo_anchor?: string;
}

export interface RequestHistory {
  type: "request_history";
  tid: number;
  workspace?: string;
  max_events?: number;
  start_before?: number;
}

export interface SetDraftRequest {
  type: "set_draft";
  tid: number;
  content?: string;
  correlation_id?: string;
  trigger?: string;
}

export interface AskUserQuestionDraftAnswer {
  selectedOptions: string[];
  other: boolean;
  customText: string;
}

export interface SetAskUserDraftRequest {
  type: "set_ask_user_draft";
  tid: number;
  tool_use_id: string;
  draft: AskUserQuestionDraftAnswer[];
}

export interface AskUserDraftUpdatedMessage {
  type: "ask_user_draft_updated";
  tid: number;
  tool_use_id: string;
  old_draft: AskUserQuestionDraftAnswer[];
  new_draft: AskUserQuestionDraftAnswer[];
}

export interface PermissionPromptDraft {
  reasonOpen: boolean;
  reason: string;
}

export interface SetPermissionDraftRequest {
  type: "set_permission_draft";
  tid: number;
  tool_use_id: string;
  draft: PermissionPromptDraft;
}

export interface PermissionDraftUpdatedMessage {
  type: "permission_draft_updated";
  tid: number;
  tool_use_id: string;
  old_draft: PermissionPromptDraft;
  new_draft: PermissionPromptDraft;
}

export interface PermissionPromptTimeoutCancelledMessage {
  type: "permission_prompt_timeout_cancelled";
  tid: number;
  tool_use_id: string;
}

export interface TaskOverrides {
  model_class?: string | null;
  effort?: string | null;
  read_only?: boolean | null;
  allow_native_subagents?: boolean | null;
  unsandboxed_command_execution?: string | null;
  isolate_filesystem?: boolean | null;
  isolate_processes?: boolean | null;
  isolate_environment?: boolean | null;
  prompt_template?: string | null;
  system_prompt_template?: string | null;
}

export interface TaskSettingsDefaults {
  model_class: string;
  model: string;
  effort: string;
  supports_effort: boolean;
  read_only: boolean;
  allow_native_subagents: boolean;
  native_subagents_permitted: boolean;
  unsandboxed_command_execution: string;
  isolate_filesystem: boolean;
  isolate_processes: boolean;
  isolate_environment: boolean;
  allow_privileged_overrides: boolean;
  prompt_template: string;
  system_prompt_template: string | null;
  error?: string;
}

export interface TaskSettingsMessage {
  type: "task_settings";
  tid: number;
  agent_name: string;
  defaults: TaskSettingsDefaults;
  overrides: TaskOverrides;
}

export interface TaskWriteResultMessage {
  type: "task_write_result";
  tid: number;
  correlation_id: string;
  error?: string;
  error_field?: string;
}

export interface TaskPromptNone {
  outcome: "none";
}

export interface TaskPromptRendered {
  outcome: "rendered";
  text: string;
}

export interface TaskPromptRefused {
  outcome: "refused";
}

export interface TaskPromptDiagnostic {
  outcome: "diagnostic";
  message: string;
}

export type TaskPromptPreview = TaskPromptNone | TaskPromptRendered | TaskPromptRefused | TaskPromptDiagnostic;

export interface TaskPromptsMessage {
  type: "task_prompts";
  tid: number;
  first_message: TaskPromptPreview;
  system_prompt: TaskPromptPreview;
  first_message_template: string;
  system_prompt_template: string | null;
}

export interface SessionInitEvent {
  type: "session/init";
  session_id: string;
  model: string;
  cwd: string;
  tools: string[];
  agent_version: string;
  permission_mode: string;
  agent?: string;
  agent_name?: string;
  api_key_source?: string;
  fast_mode_state?: string;
  skills?: string[];
  mcp_servers?: unknown[];
  agents?: unknown[];
  plugins?: unknown[];
  supports_file_revert: boolean;
  supports_tool_call_backgrounding?: boolean;
  extras?: Record<string, unknown>;
}

export interface SessionMetadataEvent {
  type: "session/metadata";
  model: string;
}

export interface SessionStatusEvent {
  type: "session/status";
  status?: string;
  compact_output_chars?: number | null;
  permission_mode?: string;
  extras?: Record<string, unknown>;
}

export interface TurnWorkingEvent {
  type: "turn/working";
}

export interface SessionCompactedEvent {
  type: "session/compacted";
  uuid?: string;
  compact_metadata?: CompactMetadata;
}

export interface TurnResultEvent {
  type: "turn/result";
  subtype: string;
  is_error: boolean;
  result?: string;
  num_turns: number;
  duration_ms: number;
  duration_api_ms?: number;
  total_cost_usd?: number;
  usage: UsageInfo;
  model_usage?: Record<string, ModelUsageInfo>;
  permission_denials?: unknown[];
  stop_reason?: string;
  errors?: string[];
  end_reason?: TurnEndReason;
  api_error?: string;
  api_error_type?: string;
  api_error_code?: string;
  deferred_tool_use?: DeferredToolUse | null;
  startup_failure_reason?: string;
  invalid_config_file?: InvalidConfigFile | null;
  credential_expires_at?: string;
  extras?: Record<string, unknown>;
}

export interface SessionSummaryEvent {
  type: "session/summary";
  summary: string;
}

export interface SessionCostEvent {
  type: "session/cost";
  total_cost_usd?: number;
}

export interface SessionRateLimitEvent {
  type: "session/rate_limit";
  rate_limit_info: RateLimitInfo;
}

export interface TaskStartedEvent {
  type: "task/started";
  task_id: string;
  run_id?: string;
  tool_use_id?: string;
  is_backgrounded?: boolean;
  description?: string;
  task_type?: string;
  extras?: Record<string, unknown>;
}

export interface TaskUpdatedEvent {
  type: "task/updated";
  task_id: string;
  run_id?: string;
  status?: string;
  error?: string;
  is_backgrounded?: boolean;
  extras?: Record<string, unknown>;
}

export interface TaskNotificationEvent {
  type: "task/notification";
  task_id: string;
  run_id?: string;
  tool_use_id?: string;
  status: string;
  output_file?: string;
  summary?: string;
  extras?: Record<string, unknown>;
}

export interface ControlResponseEvent {
  type: "control/response";
  response: ControlResponse;
}

export interface ProcessStderrEvent {
  type: "process/stderr";
  text: string;
}

export interface ProcessExitEvent {
  type: "process/exit";
  code: number;
  is_continuation?: boolean;
}

export interface TaskDiagnosticEvent {
  type: "cydo/task_diagnostic";
  severity: TaskDiagnosticSeverity;
  subject: string;
  body: string;
}

export interface AgentNoticeEvent {
  type: "agent/notice";
  uuid?: string;
  severity: TaskDiagnosticSeverity;
  subject: string;
  body: string;
  stdout?: string;
  stderr?: string;
  output?: string;
  collapsible?: boolean;
}

export interface AgentContextEvent {
  type: "agent/context";
  uuid: string;
  category: string;
  kind: ContextRecordKind;
  model_text?: string[];
  owner: ContextOwner;
  setup_anchor?: string;
}

export interface CommandOutputEvent {
  type: "agent/command_output";
  uuid?: string;
  text: string;
}

export interface TurnRetractedEvent {
  type: "turn/retracted";
  uuids: string[];
  notice: TaskDiagnosticEvent;
}

export interface BrowserSubmissionRejectedEvent {
  type: "cydo/submission_rejected";
  correlation_id: string;
  tid?: number;
  kind: BrowserSubmissionRejectionKind;
  reason: string;
  attachment?: number;
  error_field?: string;
}

export interface BrowserSubmissionDuplicateEvent {
  type: "cydo/submission_duplicate";
  tid: number;
  browser_nonce: string;
  correlation_id: string;
}

export interface ItemStartedEvent {
  type: "item/started";
  item_id: string;
  item_type: string;
  name?: string;
  tool_server?: string;
  tool_source?: string;
  input?: unknown;
  text?: string;
  content?: ContentBlock[];
  is_replay?: boolean;
  is_synthetic?: boolean;
  local_command_recovery?: LocalCommandRecovery;
  is_meta?: boolean;
  meta_kinds?: string[];
  is_steering?: boolean;
  pending?: boolean;
  uuid?: string;
  native_submission_uuid?: string;
  history_boundary?: HistoryBoundary;
  isCompactSummary?: boolean;
  parent_tool_use_id?: string;
  is_sidechain?: boolean;
  correlation_id?: string;
  browser_nonce?: string;
  extras?: Record<string, unknown>;
}

export interface ItemDeltaEvent {
  type: "item/delta";
  item_id: string;
  delta_type: string;
  content: string;
}

export interface ItemCompletedEvent {
  type: "item/completed";
  item_id: string;
  text?: string;
  input?: unknown;
  output?: string;
  is_error?: boolean;
  is_narration?: boolean;
  extras?: Record<string, unknown>;
}

export interface ItemAbandonedEvent {
  type: "item/abandoned";
  item_id: string;
}

export interface ItemResultEvent {
  type: "item/result";
  item_id: string;
  content: unknown;
  is_error?: boolean;
  tool_result?: unknown;
  extras?: Record<string, unknown>;
}

export interface ItemDeniedEvent {
  type: "item/denied";
  item_id: string;
  by: ItemDenier;
  reason?: string;
}

export interface ItemPermissionEvent {
  type: "item/permission";
  item_id: string;
  stage: ItemPermissionStage;
}

export interface UserMessageConsumedEvent {
  type: "user_message/consumed";
  uuid: string;
  consumed_as: string;
  correlation_id?: string;
  native_uuid?: string;
}

export interface UserMessageMergedEvent {
  type: "user_message/merged";
  uuid: string;
  merged_uuids: string[];
}

export interface TurnStopEvent {
  type: "turn/stop";
  model?: string;
  usage?: UsageInfo;
  parent_tool_use_id?: string;
  is_sidechain?: boolean;
  uuid?: string;
  api_block_count?: number;
  history_boundary?: HistoryBoundary;
  extras?: Record<string, unknown>;
}

export interface TurnDeltaEvent {
  type: "turn/delta";
  model?: string;
  usage?: UsageInfo;
  parent_tool_use_id?: string;
  is_sidechain?: boolean;
  uuid?: string;
  extras?: Record<string, unknown>;
}

export interface AgentUnrecognizedEvent {
  type: "agent/unrecognized";
  reason: string;
}

export interface CydoItemEnrichedEvent {
  type: "cydo/item_enriched";
  item_id: string;
  target_tid?: number;
  spawned_child?: ItemEnrichmentSpawnedChild;
}

export const PROTOCOL_FINGERPRINT = "8868c8ecb6917e49";
