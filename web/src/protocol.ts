import type {
  AgnosticEvent,
  TaskEventEnvelope,
  WsMessage,
  WsRequestType,
} from "./generated/protocol";

// Agent-agnostic protocol types.
//
// Agnostic event types are generated from D structs in source/cydo/protocol/package.d.
// Run `npm run generate` in web/ to create the untracked ./generated/protocol module.

// ---------------------------------------------------------------------------
// Generated event types (re-exported from ./generated/protocol)
// ---------------------------------------------------------------------------

export type {
  AskUserQuestionResponse,
  AskUserQuestionSubmission,
  AskUserQuestionSubmittedAnswer,
  DeniedCall,
  DraftSaveTrigger,
  CreateTaskRequest,
  OutboxEntry,
  SealDraftRequest,
  RecallOutboxItemRequest,
  PermissionPromptResponse,
  WsMessage,
  WsRequestType,
  AttentionSnapshotMessage,
  TaskAttentionMessage,
  AgentInfoEntry,
  AgentsListMessage,
  AskOption,
  AskQuestion,
  AskUserQuestionAnswer,
  AskUserQuestionAnswers,
  AskUserQuestionMessage,
  CompactionMechanism,
  CompactOperation,
  ControlMessage,
  DraftUpdatedMessage,
  ErrorMessage,
  FocusHintMessage,
  HistoryOperationKinds,
  HistoryOperationMechanism,
  HistoryOperations,
  HistoryOperationsMessage,
  ImportUnavailableReason,
  ModelChoice,
  Notice,
  NoticePart,
  NoticesListMessage,
  PermissionPromptMessage,
  ProjectTaskTypesListMessage,
  ScanStatusMessage,
  TaskCreatedMessage,
  TaskDeletedMessage,
  TaskHistoryEndMessage,
  TaskHistoryStartMessage,
  TaskHistoryResumeMessage,
  ResumePoint,
  TaskInputState,
  ConditionWaitView,
  TaskCatalogRow,
  TaskDetails,
  TaskDetailsMessage,
  TaskLiveModel,
  LiveModelStatus,
  TasksListMessage,
  TasksResumeMessage,
  TaskStatus,
  TaskStateMessage,
  TaskTypesListMessage,
  TaskUpdatedMessage,
  TaskCatalogUpdatedMessage,
  TitleUpdateMessage,
  UndoCountUnit,
  UndoPreviewMessage,
  UndoResultMessage,
  AgnosticEvent,
  CydoMeta,
  StopHookSummary,
  TaskEventEnvelope,
  TaskEventSeqEnvelope,
  SequencedUserReceipt,
  AgentUsageMessage,
  AgentUsageMeasureMessage,
  AgentUsageRowMessage,
  AskUserQuestionDraft,
  AskUserQuestionDraftAnswer,
  AskUserDraftUpdatedMessage,
  AgentDialogDraftUpdatedMessage,
  DraftImage,
  DraftImageList,
  DraftImageUploadResponse,
  WebSocketAttemptStatus,
  DraftImagesUpdatedMessage,
  RemoveDraftImagesRequest,
  PermissionDraftUpdatedMessage,
  PermissionPromptDraft,
  PermissionPromptTimeoutCancelledMessage,
  DiskUsageView,
  TaskActionRefusals,
  TaskResourceKind,
  HeicConversionStatus,
  ServerStatusMessage,
  WorkspacesListMessage,
  TaskReloadReason,
  TaskReloadMessage,
  EventPatchEvent,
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
  SessionContextUsageEvent,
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

import type {
  UsageInfo,
  SessionInitEvent,
  SessionMetadataEvent,
  SessionStatusEvent,
  SessionCompactedEvent,
  TurnResultEvent,
  SessionSummaryEvent,
  SessionRateLimitEvent,
  TaskStartedEvent,
  TaskNotificationEvent,
  ControlResponseEvent,
  ProcessStderrEvent,
  ProcessExitEvent,
} from "./generated/protocol";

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

export const agnosticEventTypes = {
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
  "session/context_usage": true,
  "agent/dialog_source": true,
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
  "cydo/event_patch": true,
  "agent/notice": true,
  "agent/context": true,
  "agent/command_output": true,
  "process/stderr": true,
  "agent/unrecognized": true,
  "cydo/item_enriched": true,
  "cydo/task_waiting": true,
} satisfies Record<AgnosticEvent["type"], true>;

export type TaskMessage = Omit<TaskEventEnvelope, "ts">;

export type EntryPointInfo = import("./generated/protocol").EntryPointEntry;

export type UsageUiConfig = import("./generated/protocol").ServerUsageUi;
export type SidebarUiConfig = Partial<
  import("./generated/protocol").ServerSidebarUi
>;
export type HistoryUiConfig = import("./generated/protocol").ServerHistoryUi;
export type UiConfig = Partial<import("./generated/protocol").ServerUi>;

export type WsRequest = Partial<Omit<WsMessage, "type">> & {
  type: WsRequestType;
};
