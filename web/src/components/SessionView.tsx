import { interruptControl, type TaskBarInputs } from "../taskBarSlots";
import type {
  KillScope,
  QuestionEventLocationMessage,
  QuestionEventRef,
} from "../generated/protocol";
import { parseQuestionEventQuery } from "../routing";
import {
  SuggestionChipContext,
  createSuggestionChipStore,
} from "./SuggestionChip";
import type {
  AskUserQuestionResponse,
  PermissionPromptResponse,
} from "../protocol";
import { PaneContext } from "../mountedPanes";
import type { FileEdit, TaskState } from "../types";
import type { DraftImageUploads } from "../draftImageUploads";
import { agentPickerReady } from "../draftReconciler";
import type { ComponentProps, RefObject } from "preact";
import { Fragment } from "preact";
import { BROWSE_ONLY_REASON } from "../browseOnly";
import { useOverlayOpen } from "../overlay";
import { hasDraftTitle } from "../draftReconciler";
import { TaskSettingsForm } from "./TaskSettingsForm";
import { normalizeFilePath } from "../lib/localFileLinks";
import { isInteractiveTarget } from "../utils";
import { LocalFileContext } from "./LocalFileContext";
import { memo } from "preact/compat";
import {
  useContext,
  useRef,
  useEffect,
  useLayoutEffect,
  useMemo,
  useState,
  useCallback,
} from "preact/hooks";
import { MarkdownQuote, selectionToMarkdown } from "../vendor/quote-selection";
import { useTaskProjection, useTaskStore } from "../useTaskStore";
import {
  admits,
  askDraft,
  composer,
  fileViewerData,
  permissionDraft,
  sessionChrome,
  transcriptFrame,
  outlineFrame,
} from "../taskProjections";
import type { SubtaskEnd } from "../subtaskResultParent";
import type { ToastEntry } from "../useToast";
import type { Theme } from "../useTheme";
import type {
  EntryPointInfo,
  AgentInfoEntry,
  DraftView,
  TaskPanelSettings,
} from "../useSessionManager";
import type {
  AskUserQuestionDraft,
  DraftImage,
  DraftImageList,
  HeicConversionStatus,
  Notice,
  PermissionPromptDraft,
  TaskOverrides,
  TaskPromptsMessage,
} from "../protocol";
import type { OrdinaryDraftStore } from "../ordinaryDraftStore";
import { NoticeBar } from "./NoticeBar";
import type { ConnectionStatus, DraftSaveTrigger } from "../connection";
import { SystemBanner, normalizeSessionStatus } from "./SystemBanner";
import { deriveBandStatus } from "./StatusBand";
import {
  conversationOutline,
  resolveHistoryOrigin,
  wholeTaskOutline,
  type ConversationOutlineEntry,
} from "../conversationOutline";
import { ConversationOutline } from "./ConversationOutline";
import { MessageList } from "./MessageList";
import { usePendingOutbox } from "../usePendingOutbox";
import { InputBox } from "./InputBox";
import { TaskInputBox } from "./TaskInputBox";
import type { ControlledImageStore } from "../controlledImageStore";
import { SessionConfig } from "./SessionConfig";
import {
  AgentPicker,
  canReplaceUnavailableAgent,
  canSelectTaskPool,
  type PoolSelectionTask,
  pickerAgents,
  taskAgentChoices,
} from "./AgentPicker";
import { AgentDialogForm } from "./AgentDialogForm";
import type { AgentDialogResponseRequest } from "../generated/protocol";
import { AskUserForm } from "./AskUserForm";
import { PermissionPromptForm } from "./PermissionPromptForm";
import { ResourceTaskNotice } from "./ResourceTaskNotice";
import { FileViewer, firstTreePath, type ViewMode } from "./FileViewer";
import { requestNotificationPermissionFromGesture } from "../useNotifications";
import { LogoBanner } from "./LogoBanner";

interface SessionViewProps {
  uuid: string;
  connectionStatus: ConnectionStatus;
  tasksLoading: boolean;
  isActive: boolean;
  canActivateSuggestion?: (uuid: string, fill: boolean) => boolean;
  onSend: (
    uuid: string,
    text: string,
    images?: readonly DraftImage[],
  ) => boolean;
  onInterrupt: (uuid: string) => void;
  onKill: (uuid: string, scope: KillScope) => void;
  onCheckConditionWait?: (tid: number) => void;
  onSetPaused: (tid: number, paused: boolean) => void;
  onCloseStdin: (uuid: string) => void;
  onResume: (uuid: string) => void;
  onPromote?: (tid: number) => void;
  importWorkspace?: string | null;
  importWorkspaceLinks?: readonly { workspace: string; href: string }[];
  onFork: (tid: number, anchor: string) => void;
  onUndo: (tid: number, anchor: string) => void;
  onExpandHistory?: (
    tid: number,
    maxEvents: number,
    startBefore: number,
  ) => void;
  locateQuestionEvent?: (
    tid: number,
    ref: QuestionEventRef,
    correlationId: string,
  ) => boolean;
  questionEventLocation?: QuestionEventLocationMessage | null;
  questionEventSearch?: string;
  consumeQuestionEvent?: (tid: number, ref: QuestionEventRef) => void;
  onLoadMoreHistory?: (tid: number) => void;
  onLoadAllHistory?: (tid: number) => void;
  outlineOpen?: boolean;
  onToggleOutline?: () => void;
  onCloseOutline?: () => void;
  onUnsend?: (tid: number, nonce: string) => void;
  onSendNow?: (tid: number, nonce: string) => void;
  pendingSendNow?: ReadonlySet<string>;
  onRecall?: (tid: number, id: string) => void;
  onCompactTask?: (tid: number, instructions: string) => void;
  onBackgroundToolCall?: (tid: number, toolUseId: string) => void;
  onApproveRetry?: (tid: number, toolName: string, input: unknown) => void;
  onUndoConfirm: (
    tid: number,
    revertConversation: boolean,
    revertFiles: boolean,
  ) => void;
  onUndoDismiss: (tid: number) => void;
  ordinaryDraftStore: OrdinaryDraftStore;
  onSaveDraft?: (tid: number, trigger: DraftSaveTrigger) => boolean;
  addToast?: (level: ToastEntry["level"], message: string) => void;
  onAskUserDraftEdit: (
    tid: number,
    toolUseId: string,
    draft: AskUserQuestionDraft,
  ) => void;
  onAskUserDraftSave: (
    tid: number,
    toolUseId: string,
    draft: AskUserQuestionDraft,
  ) => void;
  onAgentDialogResponse?: (response: AgentDialogResponseRequest) => void;
  onAgentDialogCancelTimeout?: (tid: number, dialogId: string) => void;
  onAskUserResponse: (
    tid: number,
    toolUseId: string,
    content: string,
    onSettled: () => void,
  ) => void;
  onPermissionDraftEdit: (
    tid: number,
    toolUseId: string,
    draft: PermissionPromptDraft,
  ) => void;
  onPermissionDraftSave: (
    tid: number,
    toolUseId: string,
    draft: PermissionPromptDraft,
  ) => void;
  onPermissionPromptCancelTimeout: (tid: number, toolUseId: string) => void;
  onPermissionPromptResponse: (
    tid: number,
    toolUseId: string,
    content: string,
    onSettled: () => void,
  ) => void;
  theme: Theme;
  onToggleTheme: () => void;
  onToggleSidebar: () => void;

  titleSavePending?: boolean;
  settingsAgent?: AgentInfoEntry;
  settingsAgents?: readonly AgentInfoEntry[];
  onExistingTaskTypeChange?: (tid: number, taskType: string) => void;
  settingsAllowedAgents?: readonly string[];
  settingsRetainedAgents?: readonly string[];
  onExistingAgentChange?: (tid: number, agentName: string) => void;
  settings?: TaskPanelSettings;
  settingsPrompts?: TaskPromptsMessage;
  requestTaskSettings?: (tid: number) => void;
  requestDiskUsage?: (tid: number) => void;
  requestDiskCleanup?: (tid: number) => void;
  requestMcpStatus?: (tid: number) => Promise<string | undefined>;
  mcpReconnect?: (tid: number, server: string) => Promise<string | undefined>;
  mcpToggle?: (
    tid: number,
    server: string,
    enabled: boolean,
  ) => Promise<string | undefined>;
  onExistingOverridesChange?: (tid: number, overrides: TaskOverrides) => void;
  onSetTaskTitle?: (
    tid: number,
    title: string,
    onResult: (success: boolean) => void,
  ) => void;
  onSetArchived: (tid: number, archived: boolean) => void;
  onEditMessage?: (tid: number, uuid: string, content: string) => void;
  onEditRawEvent?: (tid: number, seq: number, content: string) => void;
  initiallyOpenSettings?: boolean;
  agentDisplayName?: string;
  subtaskEnd?: SubtaskEnd;
  createdByTid?: number;
  heicConversion: HeicConversionStatus;
  getHeicConversion: () => HeicConversionStatus;
}

function useSessionAutofocus() {
  const { overlayOpen, isOverlayOpen } = useOverlayOpen();
  const lastFocusTargetRef = useRef<HTMLElement | null>(null);
  const wasOverlayOpen = useRef(false);

  const focus = useCallback(
    (target: HTMLElement | null, enabled: boolean) => {
      if (!enabled) lastFocusTargetRef.current = null;
      if (matchMedia("(pointer: coarse)").matches) return;

      const open = isOverlayOpen();
      const restoreFocus =
        !open &&
        wasOverlayOpen.current &&
        document.activeElement === document.body;
      wasOverlayOpen.current = open;

      if (!enabled || open || !target) return;
      if (target === lastFocusTargetRef.current && !restoreFocus) return;
      target.focus();
      lastFocusTargetRef.current = target;
    },
    [isOverlayOpen],
  );

  return { focus, overlayOpen, isOverlayOpen };
}

const taskCompactOperation = (task: TaskState) =>
  task.historyOperations?.compact;

type Props = SessionViewProps &
  (
    | { exportMode: true; draftImageUploads?: never }
    | { exportMode?: false; draftImageUploads: DraftImageUploads }
  );

function fileRevertWarning({
  total,
  failedBackup,
}: {
  total: number;
  failedBackup?: number;
}): string {
  const summary = `Files partly restored: ${total} file${total === 1 ? "" : "s"} left unchanged`;
  if (failedBackup === undefined)
    return `${summary} because a backup failed or for link safety.`;
  if (failedBackup === total) return `${summary} because a backup failed.`;
  if (failedBackup === 0)
    return `${summary} for link safety or an unreadable backup.`;
  return `${summary} — ${failedBackup} because a backup failed, ${total - failedBackup} for link safety or an unreadable backup.`;
}

function SessionViewInner({
  uuid,
  connectionStatus,
  tasksLoading,
  isActive,
  onSend,
  canActivateSuggestion,
  draftImageUploads,
  onInterrupt,
  onKill,
  onSetPaused,
  onCheckConditionWait,
  onCloseStdin,
  onResume,
  onPromote,
  importWorkspace,
  importWorkspaceLinks,
  onFork,
  onUndo,
  onExpandHistory,
  locateQuestionEvent,
  questionEventLocation,
  questionEventSearch,
  consumeQuestionEvent,
  onLoadMoreHistory,
  onLoadAllHistory,
  outlineOpen = false,
  onToggleOutline,
  onCloseOutline,
  onUnsend,
  onSendNow,
  pendingSendNow,
  onRecall,
  onCompactTask,
  onBackgroundToolCall,
  onApproveRetry,
  onUndoConfirm,
  onUndoDismiss,
  ordinaryDraftStore,
  onSaveDraft,
  addToast,
  onAskUserDraftEdit,
  onAskUserDraftSave,
  onAgentDialogResponse,
  onAgentDialogCancelTimeout,
  onAskUserResponse,
  onPermissionPromptResponse,
  onPermissionDraftEdit,
  onPermissionDraftSave,
  onPermissionPromptCancelTimeout,
  theme,
  onToggleTheme,
  onToggleSidebar,

  titleSavePending,
  settingsAgent,
  settingsAgents,
  settingsAllowedAgents,
  settingsRetainedAgents,
  onExistingAgentChange,
  onExistingTaskTypeChange,
  settings,
  settingsPrompts,
  requestTaskSettings,
  requestDiskUsage,
  requestDiskCleanup,
  requestMcpStatus,
  mcpReconnect,
  mcpToggle,
  onExistingOverridesChange,
  onSetTaskTitle,
  onSetArchived,
  onEditMessage,
  onEditRawEvent,
  agentDisplayName,
  initiallyOpenSettings = false,
  exportMode,
  subtaskEnd,
  createdByTid,
  heicConversion,
  getHeicConversion,
}: Props) {
  const task = useTaskProjection(uuid, sessionChrome)!;
  const compact = useTaskProjection(uuid, taskCompactOperation);
  const store = useTaskStore();
  const insertTextRef = useRef<((text: string) => void) | null>(null);

  const tid = task.tid as number;
  const containerRef = useRef<HTMLDivElement>(null);
  const showOutline = isActive && outlineOpen;
  const questionEvent = parseQuestionEventQuery(questionEventSearch ?? "");
  const selectOutlineEntry = useCallback(
    (entry: ConversationOutlineEntry, deferred = false) => {
      const target = historyOriginElement(
        containerRef.current,
        entry.messageKey!,
        entry.blockKey,
      );
      if (!target) {
        if (deferred) return;
        throw new Error(`Missing conversation overview target: ${entry.key}`);
      }
      target.scrollIntoView({ block: "start" });
      if (matchMedia("(max-width: 768px)").matches) onCloseOutline!();
    },
    [onCloseOutline],
  );

  const { items: pendingOutbox } = usePendingOutbox(tid);
  const showSessionLoading =
    task.historyBusy &&
    !task.historyLoaded &&
    !task.hasRetainedMessages &&
    pendingOutbox.length === 0;
  const canConfigure =
    task.detailsLoaded &&
    task.resourceKind === undefined &&
    task.status !== "importable";
  const settingsRefusal = task.overridesRefusal ?? task.configureRefusal;
  const agentBound = task.agentBound;
  const agentIsPool = Boolean(settingsAgent?.pool_members.length);
  const unallocatedPool = agentIsPool && !agentBound;
  const [settingsOpen, setSettingsOpen] = useState(initiallyOpenSettings);
  const canRequestMcp =
    task.hasActionRefusals && task.mcpStatusRefusal === undefined;
  useEffect(() => {
    if (settingsOpen && isActive && canRequestMcp && task.tid !== null)
      void requestMcpStatus?.(task.tid);
  }, [settingsOpen, isActive, canRequestMcp, task.tid, requestMcpStatus]);
  const { diskUsageEligible } = task;
  const diskUsageTid =
    settingsOpen && isActive && diskUsageEligible ? task.tid : null;
  const previousDiskUsage = useRef<{
    tid: number | null;
    alive: boolean;
    archived: typeof task.archived;
    status: typeof task.status;
    processing: boolean;
  }>();
  useEffect(() => {
    const previous = previousDiskUsage.current;
    previousDiskUsage.current = {
      tid: diskUsageTid,
      alive: task.alive,
      archived: task.archived,
      status: task.status,
      processing: task.isProcessing,
    };
    if (
      diskUsageTid !== null &&
      (previous?.tid !== diskUsageTid ||
        previous.alive !== task.alive ||
        previous.archived !== task.archived ||
        previous.status !== task.status ||
        (previous.processing && !task.isProcessing))
    )
      requestDiskUsage?.(diskUsageTid);
  }, [
    diskUsageTid,
    task.alive,
    task.archived,
    task.status,
    task.isProcessing,
    requestDiskUsage,
  ]);
  const orphan =
    canConfigure && requestTaskSettings !== undefined && !settingsAgent;
  useEffect(() => {
    if (
      settingsOpen &&
      isActive &&
      canConfigure &&
      settingsAgent &&
      !unallocatedPool &&
      task.tid !== null
    )
      requestTaskSettings?.(task.tid);
  }, [
    settingsOpen,
    isActive,
    canConfigure,
    requestTaskSettings,
    settingsAgent,
    unallocatedPool,
    settings?.catalogRevision,
    task.tid,
    task.overrides,
    task.agentName,
    task.taskType,
    task.entryPoint,
    task.workspace,
    task.projectPath,
    task.status,
    task.alive,
  ]);
  useLayoutEffect(() => {
    if (!isActive) return;
    return () => {
      onUndoDismiss(tid);
    };
  }, [isActive, onUndoDismiss, tid]);
  const [fileViewerState, setFileViewerState] = useState<{
    open: boolean;
    selectedFile: string | null;
    selectedEdit: FileEdit | null;
    viewMode?: ViewMode;
    height: number;
  } | null>(null);

  const [linkedFiles, setLinkedFiles] = useState<readonly string[]>([]);
  const trackedFilesRef = useRef(task.trackedFiles);
  const agentCwd = task.sessionInfo?.cwd;
  const cwdRef = useRef(agentCwd);
  trackedFilesRef.current = task.trackedFiles;
  cwdRef.current = agentCwd;

  const openFileViewer = useCallback(
    (filePath: string, mode?: ViewMode) => {
      const cwd = cwdRef.current;
      const trackedFiles = trackedFilesRef.current;
      const absolutePath = trackedFiles.has(filePath)
        ? filePath
        : normalizeFilePath(filePath, cwd);
      const tracked = trackedFiles.get(absolutePath);
      if (!tracked) {
        setLinkedFiles((files) =>
          files.includes(absolutePath) ? files : [...files, absolutePath],
        );
      }
      setFileViewerState((prev) => ({
        open: true,
        selectedFile: absolutePath,
        selectedEdit:
          mode === "cumulative" ? null : (tracked?.edits.at(-1) ?? null),
        viewMode: mode ?? prev?.viewMode,
        height: prev?.height ?? 300,
      }));
    },
    [exportMode],
  );

  const openLinkedFile = useCallback(
    (path: string) => {
      setLinkedFiles((files) =>
        files.includes(path) ? files : [...files, path],
      );
      openFileViewer(path, "live");
    },
    [openFileViewer],
  );

  const closeFileViewer = useCallback(() => {
    setFileViewerState(null);
  }, []);

  const scrollToToolCall = useCallback((toolUseId: string) => {
    const el = document.getElementById(`tool-${toolUseId}`);
    el?.scrollIntoView({ behavior: "smooth", block: "center" });
  }, []);

  const handleSetArchived = useCallback(() => {
    onSetArchived(tid, !task.archived);
  }, [onSetArchived, tid, task.archived]);

  const handleSelectFile = useCallback((path: string) => {
    setFileViewerState((s) =>
      s ? { ...s, selectedFile: path, selectedEdit: null } : s,
    );
  }, []);

  const handleSelectEdit = useCallback((selectedEdit: FileEdit | null) => {
    setFileViewerState((s) => (s ? { ...s, selectedEdit } : s));
  }, []);

  const handleChangeViewMode = useCallback((mode: ViewMode) => {
    setFileViewerState((s) => (s ? { ...s, viewMode: mode } : s));
  }, []);

  const handleResize = useCallback((h: number) => {
    setFileViewerState((s) => (s ? { ...s, height: h } : s));
  }, []);

  const quoteSelection = useCallback(
    (event?: KeyboardEvent) => {
      const sel = getMessageSelection();
      if (!sel) return false;
      const insertText = insertTextRef.current;
      if (!insertText) {
        const current = store.getTask(uuid);
        if (
          current &&
          admits(current, "respond") &&
          current.pendingPermission
        ) {
          addToast?.("info", "Click Deny to add a reason, then quote into it");
        } else {
          return false;
        }
        event?.preventDefault();
        return false;
      }
      insertText(new MarkdownQuote().quotedText);
      sel.removeAllRanges();
      event?.preventDefault();
      return true;
    },
    [addToast, store, uuid],
  );

  const filesOpen = fileViewerState !== null;
  const toggleTaskChanges = useCallback(() => {
    if (filesOpen) {
      closeFileViewer();
    } else {
      const path = firstTreePath([...task.trackedFiles.keys()]);
      if (path !== undefined) openFileViewer(path, "cumulative");
    }
  }, [filesOpen, closeFileViewer, openFileViewer, task.trackedFiles]);

  const baseDir = task.effectiveCwd || null;
  const fileAccess = useMemo(
    () => ({
      tid,
      baseDir,
      agentCwd,
      ancestorPaths: [],
      openInFileViewer: openLinkedFile,
    }),
    [tid, baseDir, agentCwd, openLinkedFile],
  );

  const allowPool = canSelectTaskPool(task);
  const boundPoolName = agentIsPool && agentBound;
  const recoverAgent = canReplaceUnavailableAgent(settingsAgent, agentBound);
  const agentPolicyReady = agentPickerReady(
    settingsAllowedAgents !== undefined,
    settingsAgents ?? null,
  );
  const sameDriverAgents = useMemo(
    () =>
      taskAgentChoices(
        settingsAgents ?? [],
        task.driver,
        allowPool,
        recoverAgent,
      ).filter(({ name }) => settingsAllowedAgents?.includes(name)),
    [
      settingsAgents,
      task.driver,
      allowPool,
      recoverAgent,
      settingsAllowedAgents,
    ],
  );
  const sameDriverChoices = useMemo(
    () => pickerAgents(sameDriverAgents),
    [sameDriverAgents],
  );
  const showAgentPicker =
    task.detailsLoaded &&
    onExistingAgentChange !== undefined &&
    (!boundPoolName || Boolean(task.driver));
  const showSettings =
    canConfigure &&
    !unallocatedPool &&
    settingsAgent &&
    settings &&
    onExistingOverridesChange;

  const savedAgent = task.agentName ?? task.sessionInfo?.agent_name;
  const savedSelection = useMemo(
    () =>
      savedAgent
        ? {
            name: savedAgent,
            agent: settingsAgent,
            notAllowed:
              agentPolicyReady &&
              settingsAgent !== undefined &&
              !settingsAllowedAgents?.includes(savedAgent) &&
              !(
                task.firstSubmissionAccepted &&
                settingsRetainedAgents?.includes(savedAgent)
              ),
          }
        : undefined,
    [
      savedAgent,
      settingsAgent,
      agentPolicyReady,
      settingsAllowedAgents,
      task.firstSubmissionAccepted,
      settingsRetainedAgents,
    ],
  );
  const fallbackAgentPicker = useMemo(
    () =>
      canConfigure &&
      showAgentPicker &&
      !showSettings &&
      (!agentPolicyReady || recoverAgent || task.driver) &&
      savedSelection ? (
        <fieldset
          class="task-settings-form"
          aria-label="Task settings"
          disabled={settingsRefusal !== undefined}
          title={settingsRefusal}
        >
          <div class="task-panel-section">
            <label class="task-panel-row task-settings-field">
              <span class="task-settings-label">Agent</span>
              <AgentPicker
                agents={agentPolicyReady ? sameDriverAgents : []}
                selected={settings?.edit.desiredAgent ?? savedSelection.name}
                savedSelection={savedSelection}
                disabled={
                  !agentPolicyReady ||
                  task.alive ||
                  sameDriverChoices.length === 0 ||
                  Boolean(settings?.edit.agent.pending.length)
                }
                className="text-input"
                onChange={(name) => {
                  onExistingAgentChange(tid, name);
                }}
              />
            </label>
            {settings?.edit.error && (
              <p class="task-settings-error" role="alert">
                <strong>Change rejected. </strong>
                {settings.edit.error.message}
                <br />
                {" Previous value restored."}
              </p>
            )}
          </div>
        </fieldset>
      ) : undefined,
    [
      canConfigure,
      settingsRefusal,
      showAgentPicker,
      agentPolicyReady,
      recoverAgent,
      showSettings,
      task.driver,
      savedSelection,
      sameDriverAgents,
      sameDriverChoices,
      settings,
      task.alive,
      onExistingAgentChange,
      tid,
    ],
  );

  const agentWritePending = (settings?.edit.agent.pending.length ?? 0) > 0;
  const typeWritePending = (settings?.edit.taskType.pending.length ?? 0) > 0;
  const identityWritePending = agentWritePending || typeWritePending;
  const typeChoice = settings?.typeChoice;
  const observedTaskType = settings?.edit.observedTaskType;
  const typeChoiceStale =
    typeChoice !== undefined && typeChoice.taskType !== observedTaskType;
  const loadingIdentity =
    typeWritePending || typeChoiceStale
      ? "taskType"
      : agentWritePending
        ? "agent"
        : settings?.loadingIdentity;
  const typePicker =
    settings &&
    typeChoice &&
    typeChoice.options.length > 1 &&
    onExistingTaskTypeChange
      ? {
          options:
            typeChoiceStale &&
            !typeChoice.options.includes(settings.edit.observedTaskType)
              ? [...typeChoice.options, settings.edit.observedTaskType]
              : typeChoice.options,
          selected: typeChoiceStale
            ? settings.edit.observedTaskType
            : settings.edit.desiredTaskType,
          refusal: typeChoiceStale ? undefined : typeChoice.refusal,
          refreshing: typeChoiceStale,
          onChange: (taskType: string) => {
            onExistingTaskTypeChange(tid, taskType);
          },
        }
      : undefined;
  const settingsDefaults =
    settings &&
    !identityWritePending &&
    !typeChoiceStale &&
    settings.defaults?.agentName === settings.edit.desiredAgent &&
    settings.defaults.taskType === settings.edit.desiredTaskType
      ? settings.defaults.values
      : undefined;

  const handleKill = useCallback(
    (scope: KillScope) => {
      onKill(uuid, scope);
    },
    [onKill, uuid],
  );
  const handleCloseStdin = useCallback(() => {
    onCloseStdin(uuid);
  }, [onCloseStdin, uuid]);
  const handleResume = useCallback(() => {
    onResume(uuid);
  }, [onResume, uuid]);
  const handleSetTitle = useCallback(
    (
      title: string,
      onResult: Parameters<NonNullable<typeof onSetTaskTitle>>[2],
    ) => {
      onSetTaskTitle?.(tid, title, onResult);
    },
    [onSetTaskTitle, tid],
  );
  const bannerPanel = useMemo(
    () =>
      task.tid === null
        ? undefined
        : {
            open: settingsOpen,
            onOpenChange: setSettingsOpen,
            settingsUnavailable:
              orphan && !fallbackAgentPicker
                ? "Task settings are unavailable because this agent is no longer configured."
                : undefined,
            showAgentPicker: Boolean(
              (showSettings && showAgentPicker) || fallbackAgentPicker,
            ),
            showTypePicker: Boolean(showSettings && typePicker),
            settings: showSettings ? (
              <TaskSettingsForm
                mode="existing"
                disabledReason={settingsRefusal}
                alive={task.alive}
                processing={task.isProcessing}
                writePending={settings.edit.overrides.pending.length > 0}
                liveModel={task.liveModel}
                defaults={settingsDefaults}
                defaultsLoadingIdentity={loadingIdentity}
                defaultsLoadingReason={
                  loadingIdentity === "taskType"
                    ? typeWritePending
                      ? `Switching to ${settings.edit.desiredTaskType}…`
                      : `Loading ${settings.edit.desiredTaskType}'s settings…`
                    : agentWritePending
                      ? `Switching to ${settings.edit.desiredAgent}…`
                      : showAgentPicker || loadingIdentity === "agent"
                        ? `Loading ${settings.edit.desiredAgent}'s settings…`
                        : undefined
                }
                typePicker={typePicker}
                agent={settingsAgent}
                agentPicker={
                  showAgentPicker
                    ? {
                        agents: sameDriverAgents,
                        selected: settings.edit.desiredAgent,
                        disabled:
                          !agentPolicyReady ||
                          sameDriverChoices.length === 0 ||
                          (sameDriverChoices.length === 1 &&
                            sameDriverChoices[0]?.name ===
                              settings.edit.desiredAgent),
                        savedSelection,
                        onChange: (agentName) => {
                          onExistingAgentChange(tid, agentName);
                        },
                      }
                    : undefined
                }
                overrides={settings.edit.desiredOverrides}
                prompts={
                  settingsDefaults &&
                  settings.edit.desiredOverrides.system_prompt_template ===
                    settings.edit.observedOverrides.system_prompt_template
                    ? settingsPrompts
                    : undefined
                }
                errors={settings.edit.error ? [settings.edit.error] : []}
                onOverridesChange={(overrides) => {
                  onExistingOverridesChange(tid, overrides);
                }}
              />
            ) : (
              fallbackAgentPicker
            ),
          },
    [
      task.tid,
      settingsOpen,
      orphan,
      showSettings,
      settingsRefusal,
      showAgentPicker,
      fallbackAgentPicker,
      agentPolicyReady,
      sameDriverAgents,
      sameDriverChoices,
      savedSelection,
      task.alive,
      task.liveModel,
      task.isProcessing,
      settings,
      settingsDefaults,
      typePicker,
      loadingIdentity,
      typeWritePending,
      agentWritePending,
      settingsAgent,
      onExistingAgentChange,
      tid,
      settingsPrompts,
      onExistingOverridesChange,
    ],
  );
  const [inlineSuggestions] = useState(createSuggestionChipStore);
  const view = (
    <>
      <SystemBanner
        bar={{ inputs: task, pane: "task" }}
        isActive={isActive}
        tid={task.tid ?? undefined}
        title={task.title}
        createdByTid={orphan ? undefined : createdByTid}
        modified={
          Object.keys(settings?.edit.desiredOverrides ?? task.overrides ?? {})
            .length > 0
        }
        panel={bannerPanel}
        agentName={
          task.agentName ||
          task.sessionInfo?.agent_name ||
          task.sessionInfo?.agent
        }
        agentDisplayName={
          boundPoolName
            ? undefined
            : (agentDisplayName ?? task.sessionInfo?.agent)
        }
        agentPool={agentIsPool && !agentBound}
        agentDriver={boundPoolName ? undefined : task.driver}
        sessionInfo={task.sessionInfo}
        model={task.model}
        diskUsage={task.diskUsage}
        diskCleanup={task.diskCleanup}
        canRequestCleanup={task.canRequestCleanup}
        diskCleanupRefusal={task.diskCleanupRefusal}
        onRequestCleanup={
          diskUsageEligible && !exportMode && requestDiskCleanup
            ? () => {
                requestDiskCleanup(tid);
              }
            : undefined
        }
        mcpStatus={task.mcpStatus}
        mcpControls={{
          rowWrites: task.mcpRowWrites,
          refreshRefusal: task.mcpStatusRefusal,
          reconnectRefusal: task.mcpReconnectRefusal,
          toggleRefusal: task.mcpToggleRefusal,
          refresh: requestMcpStatus && (() => requestMcpStatus(tid)),
          reconnect: mcpReconnect && ((server) => mcpReconnect(tid, server)),
          toggle:
            mcpToggle && ((server, enabled) => mcpToggle(tid, server, enabled)),
        }}
        agent_session_id={task.agent_session_id}
        livePermissionMode={task.livePermissionMode}
        entryPoint={task.entryPoint}
        createdAt={task.createdAt}
        lastActive={task.lastActive}
        trackedFileCount={task.trackedFiles.size}
        filesOpen={fileViewerState !== null}
        onToggleFiles={toggleTaskChanges}
        outlineOpen={outlineOpen}
        onToggleOutline={onToggleOutline}
        connectionStatus={connectionStatus}
        tasksLoading={tasksLoading}
        cost={task.totalCost}
        contextUsage={task.contextUsage}
        killScope={task.killScope}
        onPause={() => {
          onSetPaused(tid, true);
        }}
        onUnpause={() => {
          onSetPaused(tid, false);
        }}
        theme={theme}
        onToggleTheme={onToggleTheme}
        onKill={handleKill}
        onCloseStdin={handleCloseStdin}
        titleSavePending={titleSavePending}
        onSetTitle={
          onSetTaskTitle &&
          !exportMode &&
          task.hasActionRefusals &&
          task.manageRefusal === undefined
            ? handleSetTitle
            : undefined
        }
        taskType={task.taskType}
        onToggleSidebar={onToggleSidebar}
        onSetArchived={handleSetArchived}
        onResume={handleResume}
        compact={compact}
        onCompact={
          onCompactTask && !exportMode
            ? (instructions) => {
                onCompactTask(tid, instructions);
              }
            : undefined
        }
        exportMode={exportMode}
      />
      {fileViewerState && (
        <FileViewerHost
          uuid={uuid}
          linkedFiles={linkedFiles}
          selectedFile={fileViewerState.selectedFile}
          selectedEdit={fileViewerState.selectedEdit}
          viewMode={fileViewerState.viewMode}
          height={fileViewerState.height}
          onSelectFile={handleSelectFile}
          onSelectEdit={handleSelectEdit}
          onChangeViewMode={handleChangeViewMode}
          onClose={closeFileViewer}
          onResize={handleResize}
          onScrollToToolCall={scrollToToolCall}
        />
      )}
      <div class="session-body">
        {showSessionLoading ? (
          <SessionLoading
            received={task.historyReceived}
            total={task.historyTotal}
          />
        ) : !task.hasMessages &&
          pendingOutbox.length === 0 &&
          !task.isProcessing &&
          subtaskEnd === undefined &&
          !task.hasConditionWait &&
          !task.hasStatusFile ? (
          <div class="welcome-prompt">
            <div class="welcome-box">
              <LogoBanner />
              <p class="welcome-subtitle">Multi-agent orchestration system</p>
            </div>
          </div>
        ) : (
          <TranscriptHost
            containerRef={containerRef}
            uuid={uuid}
            isActive={isActive}
            exportMode={exportMode}
            connectionStatus={connectionStatus}
            subtaskEnd={subtaskEnd}
            onLoadMoreHistory={onLoadMoreHistory}
            onLoadAllHistory={onLoadAllHistory}
            onFork={onFork}
            onUndo={onUndo}
            onUndoConfirm={onUndoConfirm}
            onUndoDismiss={onUndoDismiss}
            onUnsend={onUnsend}
            onSendNow={onSendNow}
            pendingSendNow={pendingSendNow}
            onRecall={onRecall}
            onBackgroundToolCall={onBackgroundToolCall}
            onApproveRetry={onApproveRetry}
            onEditMessage={onEditMessage}
            onEditRawEvent={onEditRawEvent}
            onCheckConditionWait={onCheckConditionWait}
            tid={tid}
            openFileViewer={openFileViewer}
          />
        )}
        {showOutline && (
          <OutlineHost
            containerRef={containerRef}
            uuid={uuid}
            tid={tid}
            onExpandHistory={onExpandHistory}
            onSelect={selectOutlineEntry}
            onClose={onCloseOutline!}
          />
        )}
        {isActive &&
          questionEvent &&
          locateQuestionEvent &&
          consumeQuestionEvent && (
            <QuestionEventJump
              key={`${tid}/${questionEvent.qid}/${questionEvent.event}`}
              uuid={uuid}
              tid={tid}
              container={containerRef}
              question={questionEvent}
              location={questionEventLocation}
              locate={locateQuestionEvent}
              consume={consumeQuestionEvent}
              connected={connectionStatus === "connected"}
              onExpandHistory={onExpandHistory}
            />
          )}
      </div>
      {task.undoApplying ? (
        <div class="undo-progress-banner" role="status">
          Undoing…
        </div>
      ) : (
        task.undoResult &&
        (task.undoResult.skipped ? (
          <div class="undo-result-banner undo-result-warning" role="alert">
            <div>{fileRevertWarning(task.undoResult.skipped)}</div>
            {task.undoResult.output}
          </div>
        ) : (
          <div class="undo-result-banner">{task.undoResult.output}</div>
        ))
      )}
      <QuoteSelectionButton isActive={isActive} onQuote={quoteSelection} />
      <ComposerArea
        showSessionLoading={showSessionLoading}
        supportsSteering={settingsAgent?.supports_steering}
        draftImageUploads={draftImageUploads}
        uuid={uuid}
        isActive={isActive}
        exportMode={exportMode}
        connectionStatus={connectionStatus}
        heicConversion={heicConversion}
        getHeicConversion={getHeicConversion}
        ordinaryDraftStore={ordinaryDraftStore}
        addToast={addToast}
        onSend={onSend}
        canActivateSuggestion={canActivateSuggestion}
        onPromote={onPromote}
        importWorkspace={importWorkspace}
        importWorkspaceLinks={importWorkspaceLinks}
        onInterrupt={onInterrupt}
        onSaveDraft={onSaveDraft}
        onAskUserDraftEdit={onAskUserDraftEdit}
        onAskUserDraftSave={onAskUserDraftSave}
        onAgentDialogResponse={onAgentDialogResponse}
        onAgentDialogCancelTimeout={onAgentDialogCancelTimeout}
        onAskUserResponse={onAskUserResponse}
        onPermissionDraftEdit={onPermissionDraftEdit}
        onPermissionDraftSave={onPermissionDraftSave}
        onPermissionPromptCancelTimeout={onPermissionPromptCancelTimeout}
        onPermissionPromptResponse={onPermissionPromptResponse}
        tid={tid}
        insertTextRef={insertTextRef}
        quoteSelection={quoteSelection}
      />
    </>
  );
  return exportMode ? (
    view
  ) : (
    <LocalFileContext.Provider value={fileAccess}>
      <SuggestionChipContext.Provider
        value={task.canCompose ? inlineSuggestions : null}
      >
        {view}
      </SuggestionChipContext.Provider>
    </LocalFileContext.Provider>
  );
}

export const SessionView = memo(SessionViewInner);

function historyOriginElement(
  container: HTMLElement | null,
  messageKey: string,
  blockKey?: string,
) {
  const row = container?.querySelector(
    `[data-outline-key="${CSS.escape(messageKey)}"]`,
  );
  return blockKey === undefined || row?.classList.contains("show-source")
    ? row
    : row?.querySelector(`[data-outline-key="${CSS.escape(blockKey)}"]`);
}

// The index of the last loaded entry that starts above the transcript
// viewport's bottom edge: the last visible one, or else the closest one above.
// Without either, the first loaded entry below the viewport.
function lastOutlineEntryInView(
  container: HTMLElement,
  entries: readonly ConversationOutlineEntry[],
): number | undefined {
  const elements = new Map(
    Array.from(
      container.querySelectorAll<HTMLElement>("[data-outline-key]"),
      (element) => [element.dataset.outlineKey!, element],
    ),
  );
  const { bottom } = container.getBoundingClientRect();
  const startsAbove = (element: Element) =>
    element.getBoundingClientRect().top < bottom;
  let firstBelow: number | undefined;
  for (let index = entries.length - 1; index >= 0; index--) {
    const { messageKey, blockKey } = entries[index]!;
    // Only unloaded entries precede an unloaded one.
    if (messageKey === undefined) break;
    // The pane can commit a replayed history before the transcript does.
    const row = elements.get(messageKey);
    if (!row) continue;
    // Checking the row first avoids laying out the contents of rows below,
    // which content-visibility otherwise skips.
    if (
      startsAbove(row) &&
      (blockKey === undefined ||
        row.classList.contains("show-source") ||
        startsAbove(elements.get(blockKey)!))
    )
      return index;
    firstBelow = index;
  }
  return firstBelow;
}

type OutlineFrame = ReturnType<typeof outlineFrame>;

function useHistoryOriginJump<T extends { origin: number }>(
  uuid: string,
  tid: number,
  onExpandHistory: Props["onExpandHistory"],
  resolve: (task: OutlineFrame, target: T) => void,
) {
  const task = useTaskProjection(uuid, outlineFrame)!;
  const store = useTaskStore();
  const pending = useRef<{ target: T; messageIdEpoch: number } | null>(null);
  useLayoutEffect(() => {
    const unsubscribe = store.subscribeTask(uuid)(() => {
      const jump = pending.current;
      if (!jump) return;
      const current = store.project(uuid, outlineFrame);
      if (
        !current?.historyLoaded ||
        current.messageIdEpoch !== jump.messageIdEpoch ||
        (!current.historyBusy &&
          current.historyWindowStart > jump.target.origin)
      )
        pending.current = null;
    });
    return () => {
      unsubscribe();
      pending.current = null;
    };
  }, [store, uuid]);
  const scheduled = pending.current;
  // Wait for the replayed transcript to paint before resolving its DOM target.
  useEffect(() => {
    if (!scheduled || pending.current !== scheduled) return;
    const current = store.project(uuid, outlineFrame);
    if (!current || current.historyBusy || current !== task) return;
    pending.current = null;
    resolve(current, scheduled.target);
  }, [resolve, scheduled, store, task, uuid]);
  return {
    task,
    cancel: () => {
      pending.current = null;
    },
    expand: (target: T) => {
      const current = store.project(uuid, outlineFrame)!;
      if (
        !current.historyLoaded ||
        current.messageIdEpoch !== task.messageIdEpoch ||
        current.historyBusy ||
        current.historyWindowStart <= target.origin
      )
        return;
      pending.current = { target, messageIdEpoch: current.messageIdEpoch };
      onExpandHistory!(
        tid,
        current.historyLength - target.origin,
        target.origin + 1,
      );
    },
  };
}

function questionReplay(task: TaskState) {
  return {
    epoch: task.historyCheckpoint?.epoch,
    generation: task.historyCheckpoint?.generation,
  };
}

function QuestionEventJump({
  uuid,
  tid,
  container,
  question,
  location,
  locate,
  consume,
  connected,
  onExpandHistory,
}: Pick<Props, "uuid" | "onExpandHistory"> & {
  tid: number;
  container: RefObject<HTMLDivElement>;
  question: QuestionEventRef;
  location: Props["questionEventLocation"];
  locate: NonNullable<Props["locateQuestionEvent"]>;
  consume: NonNullable<Props["consumeQuestionEvent"]>;
  connected: boolean;
}) {
  const store = useTaskStore();
  const { epoch, generation } = useTaskProjection(uuid, questionReplay)!;
  const attempt = useRef<{
    epoch: string;
    generation: number;
    correlationId: string;
    handled: boolean;
  }>();
  function issue() {
    const checkpoint = store.getTask(uuid)?.historyCheckpoint;
    const correlationId = crypto.randomUUID();
    attempt.current =
      checkpoint && locate(tid, question, correlationId)
        ? {
            epoch: checkpoint.epoch,
            generation: checkpoint.generation,
            correlationId,
            handled: false,
          }
        : undefined;
  }
  const finish = (
    task: OutlineFrame,
    located: QuestionEventLocationMessage & { origin: number },
  ) => {
    const { origin } = located;
    const keys = resolveHistoryOrigin(task, origin);
    const target =
      keys &&
      historyOriginElement(container.current, keys.messageKey, keys.blockKey);
    if (target) {
      target.scrollIntoView({ block: "start" });
      consume(tid, question);
      return;
    }
    const checkpoint = store.getTask(uuid)!.historyCheckpoint;
    if (
      checkpoint?.epoch === located.epoch &&
      checkpoint.generation === located.generation &&
      checkpoint.length <= located.length
    )
      throw new Error(`Missing question event target at origin ${origin}`);
    // A row applied after the lookup can retire the located origin.
    issue();
  };
  const { task, expand } = useHistoryOriginJump(
    uuid,
    tid,
    onExpandHistory,
    finish,
  );
  useEffect(() => {
    if (!connected) {
      attempt.current = undefined;
      return;
    }
    if (
      !task.historyLoaded ||
      task.historyBusy ||
      epoch === undefined ||
      generation === undefined
    )
      return;
    const current = attempt.current;
    if (current?.epoch !== epoch || current.generation !== generation) {
      issue();
      return;
    }
    if (
      current.handled ||
      location?.correlation_id !== current.correlationId ||
      location.epoch !== epoch ||
      location.generation !== generation
    )
      return;
    current.handled = true;
    if (location.origin === null) consume(tid, question);
    else {
      const located = { ...location, origin: location.origin };
      if (located.origin < task.historyWindowStart) expand(located);
      else finish(task, located);
    }
  });
  return null;
}

const OutlineHost = memo(function OutlineHost({
  containerRef,
  uuid,
  tid,
  onExpandHistory,
  onSelect,
  onClose,
}: Pick<Props, "uuid" | "onExpandHistory"> & {
  containerRef: RefObject<HTMLDivElement>;
  tid: number;
  onSelect: (entry: ConversationOutlineEntry, deferred?: boolean) => void;
  onClose: () => void;
}) {
  const { task, cancel, expand } = useHistoryOriginJump(
    uuid,
    tid,
    onExpandHistory,
    (current, { origin, originKind }: ConversationOutlineEntry) => {
      const entry = conversationOutline(current).find(
        (entry) => entry.origin === origin && entry.originKind === originKind,
      );
      // A live echo or removal can eliminate the clicked identity.
      if (entry) onSelect(entry, true);
    },
  );
  // Read before the first render: a desktop pane, even one replaced before
  // paint, would squeeze the transcript and move the reading position.
  const [mobile, setMobile] = useState(
    () => matchMedia("(max-width: 768px)").matches,
  );
  useLayoutEffect(() => {
    const media = matchMedia("(max-width: 768px)");
    const update = () => {
      setMobile(media.matches);
    };
    media.addEventListener("change", update);
    return () => {
      media.removeEventListener("change", update);
    };
  }, []);
  const { historyLoaded, messages, blocks, outlinePrefix } = task;
  const entries = useMemo(
    () =>
      historyLoaded
        ? wholeTaskOutline(
            outlinePrefix,
            conversationOutline({ messages, blocks }),
          )
        : [],
    [historyLoaded, messages, blocks, outlinePrefix],
  );

  return (
    <ConversationOutline
      entries={entries}
      loading={task.historyBusy && !historyLoaded}
      historyBusy={task.historyBusy}
      mobile={mobile}
      // An empty task shows the welcome screen instead of a transcript.
      findEntryInView={(entries) =>
        containerRef.current
          ? lastOutlineEntryInView(containerRef.current, entries)
          : undefined
      }
      onSelect={(entry) => {
        if (entry.messageKey !== undefined) {
          cancel();
          onSelect(entry);
          return;
        }
        expand(entry);
      }}
      onClose={() => {
        cancel();
        onClose();
      }}
    />
  );
});

export function SessionLoading({
  received,
  total,
}: {
  received?: number | null;
  total?: number | null;
}) {
  return (
    <div class="session-loading">
      <span>Loading session…</span>
      {total != null && total > 0 && (
        <div class="session-loading-progress">
          <div
            class="session-loading-bar"
            style={{
              width: `${Math.min(100, ((received ?? 0) / total) * 100)}%`,
            }}
          />
        </div>
      )}
    </div>
  );
}

type TranscriptHostProps = Pick<
  Props,
  | "uuid"
  | "isActive"
  | "exportMode"
  | "connectionStatus"
  | "subtaskEnd"
  | "onLoadMoreHistory"
  | "onLoadAllHistory"
  | "onFork"
  | "onUndo"
  | "onUndoConfirm"
  | "onUndoDismiss"
  | "onUnsend"
  | "onSendNow"
  | "pendingSendNow"
  | "onRecall"
  | "onBackgroundToolCall"
  | "onApproveRetry"
  | "onEditMessage"
  | "onEditRawEvent"
  | "onCheckConditionWait"
> & {
  tid: number;
  containerRef: RefObject<HTMLDivElement>;
  openFileViewer: (filePath: string, mode?: ViewMode) => void;
};

const TranscriptHost = memo(function TranscriptHost({
  uuid,
  isActive,
  exportMode,
  connectionStatus,
  subtaskEnd,
  onLoadMoreHistory,
  onLoadAllHistory,
  onFork,
  onUndo,
  onUndoConfirm,
  onUndoDismiss,
  onUnsend,
  onSendNow,
  pendingSendNow,
  onRecall,
  onBackgroundToolCall,
  onApproveRetry,
  onEditMessage,
  onEditRawEvent,
  onCheckConditionWait,
  tid,
  openFileViewer,
  containerRef,
}: TranscriptHostProps) {
  const pane = useContext(PaneContext);
  const task = useTaskProjection(uuid, transcriptFrame)!;
  return (
    <MessageList
      containerRef={containerRef}
      onScrollStateChange={pane.reportScroll}
      isActive={isActive}
      taskUuid={uuid}
      taskTid={tid}
      messages={task.messages}
      replacementEvents={task.replacementEvents}
      userBeforeWindow={task.historyUserBeforeWindow}
      historyWindow={
        !exportMode &&
        !task.historyRefreshing &&
        onLoadMoreHistory &&
        onLoadAllHistory
          ? {
              start: task.historyWindowStart,
              expanding: task.historyBusy,
              received: task.historyReceived,
              total: task.historyTotal,
              loadMore: () => {
                onLoadMoreHistory(tid);
              },
              loadAll: () => {
                onLoadAllHistory(tid);
              },
            }
          : undefined
      }
      historyOperations={task.historyOperations}
      isProcessing={task.isProcessing}
      compactOutputChars={task.compactOutputChars}
      bandStatus={deriveBandStatus(
        normalizeSessionStatus(task.sessionStatus),
        task.isProcessing,
        task.turnWorking,
        task.ending,
        task.alive,
        task.paused,
        task.endRequested,
      )}
      browseOnlyReason={task.browseOnly ? BROWSE_ONLY_REASON : undefined}
      onFork={
        !task.historyRefreshing && task.forkRefusal === undefined
          ? onFork
          : undefined
      }
      onUndo={
        !task.historyRefreshing && task.undoRefusal === undefined
          ? onUndo
          : undefined
      }
      fileRevertRefusal={task.fileRevertRefusal}
      // Hide the preview in the switch commit, before dismissal clears it.
      undoPending={
        isActive && !task.historyRefreshing && task.undoRefusal === undefined
          ? task.undoPending
          : null
      }
      onUndoConfirm={onUndoConfirm}
      onUndoDismiss={onUndoDismiss}
      onUnsend={
        !task.historyRefreshing && task.unsendRefusal === undefined
          ? onUnsend
          : undefined
      }
      onSendNow={
        !task.historyRefreshing && task.sendNowRefusal === undefined
          ? onSendNow
          : undefined
      }
      pendingSendNow={pendingSendNow}
      onRecall={onRecall}
      taskEnding={task.ending}
      onBackgroundToolCall={
        !task.historyRefreshing && task.backgroundRefusal === undefined
          ? onBackgroundToolCall
          : undefined
      }
      onApproveRetry={
        !task.historyRefreshing &&
        (task.approveRetryRefusal === undefined || task.browseOnlyApproveRetry)
          ? onApproveRetry
          : undefined
      }
      approveRetryDisabledReason={
        task.browseOnlyApproveRetry ? task.approveRetryRefusal : undefined
      }
      onEditMessage={
        !task.historyRefreshing && task.editMessageRefusal === undefined
          ? onEditMessage
          : undefined
      }
      onEditRawEvent={
        !task.historyRefreshing && task.editRawEventRefusal === undefined
          ? onEditRawEvent
          : undefined
      }
      onViewFile={openFileViewer}
      itemEnrichments={task.itemEnrichments}
      conditionWait={task.conditionWait}
      statusFile={task.statusFile}
      conditionPaused={task.paused}
      conditionWaking={task.status === "sleeping" && task.alive}
      conditionDisconnected={!exportMode && connectionStatus !== "connected"}
      onCheckConditionWait={exportMode ? undefined : onCheckConditionWait}
      subtaskEnd={subtaskEnd}
    />
  );
});
type ComposerAreaProps = Pick<
  Props,
  | "uuid"
  | "isActive"
  | "exportMode"
  | "connectionStatus"
  | "heicConversion"
  | "getHeicConversion"
  | "ordinaryDraftStore"
  | "draftImageUploads"
  | "addToast"
  | "onSend"
  | "canActivateSuggestion"
  | "onPromote"
  | "importWorkspace"
  | "importWorkspaceLinks"
  | "onInterrupt"
  | "onSaveDraft"
  | "onAskUserDraftEdit"
  | "onAskUserDraftSave"
  | "onAgentDialogResponse"
  | "onAgentDialogCancelTimeout"
  | "onAskUserResponse"
  | "onPermissionDraftEdit"
  | "onPermissionDraftSave"
  | "onPermissionPromptCancelTimeout"
  | "onPermissionPromptResponse"
> & {
  tid: number;
  supportsSteering?: boolean;
  showSessionLoading: boolean;
  insertTextRef: RefObject<((text: string) => void) | null>;
  quoteSelection: (event?: KeyboardEvent) => boolean;
};

const ComposerArea = memo(function ComposerArea({
  uuid,
  supportsSteering,
  showSessionLoading,
  isActive,
  exportMode,
  connectionStatus,
  heicConversion,
  getHeicConversion,
  ordinaryDraftStore,
  draftImageUploads,
  addToast,
  onSend,
  canActivateSuggestion,
  onPromote,
  importWorkspace,
  importWorkspaceLinks,
  onInterrupt,
  onSaveDraft,
  onAskUserDraftEdit,
  onAskUserDraftSave,
  onAgentDialogResponse,
  onAgentDialogCancelTimeout,
  onAskUserResponse,
  onPermissionDraftEdit,
  onPermissionDraftSave,
  onPermissionPromptCancelTimeout,
  onPermissionPromptResponse,
  tid,
  insertTextRef,
  quoteSelection,
}: ComposerAreaProps) {
  const task = useTaskProjection(uuid, composer)!;
  const browseOnlyReason = task.browseOnly ? BROWSE_ONLY_REASON : undefined;
  const inputRef = useRef<HTMLTextAreaElement>(null);
  const resumeRef = useRef<HTMLButtonElement>(null);
  const pasteTextRef = useRef<((text: string) => void) | null>(null);
  const handlePromote = useCallback(() => {
    onPromote?.(tid);
  }, [onPromote, tid]);

  // Recheck after each composer render so a newly mounted input or import
  // button can take focus, including when a prompt releases the composer.
  const { focus, isOverlayOpen } = useSessionAutofocus();
  useLayoutEffect(() => {
    const target =
      task.status === "importable" ? resumeRef.current : inputRef.current;
    focus(target, isActive);
  });

  useLayoutEffect(() => {
    if (!isActive) return;
    const handler = (e: KeyboardEvent) => {
      if (isOverlayOpen() || isInteractiveTarget(e.target)) return;
      if (e.ctrlKey || e.metaKey || e.altKey) return;

      if (e.key === "r") {
        quoteSelection(e);
        if (e.defaultPrevented) return;
      }

      if (e.key === "c" && !e.shiftKey) {
        const selection = getMessageSelection();
        if (selection) {
          const markdown = selectionToMarkdown(selection);
          const copy = { written: false };
          const onCopy = (event: ClipboardEvent) => {
            event.clipboardData!.setData("text/plain", markdown);
            copy.written = true;
            event.preventDefault();
          };
          document.addEventListener("copy", onCopy, { once: true });
          try {
            // eslint-disable-next-line @typescript-eslint/no-deprecated -- navigator.clipboard is unavailable on plain HTTP.
            if (document.execCommand("copy") && copy.written) {
              e.preventDefault();
              addToast?.("info", "Copied as Markdown");
              return;
            }
          } finally {
            document.removeEventListener("copy", onCopy);
          }
        }
      }

      if (e.key.length !== 1) return;
      inputRef.current?.focus();
    };
    document.addEventListener("keydown", handler);
    return () => {
      document.removeEventListener("keydown", handler);
    };
  }, [addToast, isActive, isOverlayOpen, quoteSelection]);

  useLayoutEffect(() => {
    if (!isActive) return;
    const handler = (e: ClipboardEvent) => {
      if (isOverlayOpen()) return;
      const target = e.target;
      if (
        target instanceof HTMLTextAreaElement ||
        target instanceof HTMLInputElement
      )
        return;
      const text = e.clipboardData?.getData("text");
      if (!text || !pasteTextRef.current) return;
      e.preventDefault();
      pasteTextRef.current(text);
    };
    document.addEventListener("paste", handler);
    return () => {
      document.removeEventListener("paste", handler);
    };
  }, [isActive, isOverlayOpen]);

  const importAllowed =
    importWorkspace != null && task.importWorkspaces?.includes(importWorkspace);
  const content =
    task.status === "importable" && task.detailsLoaded ? (
      <div class="resume-bar">
        <button
          ref={resumeRef}
          class="btn btn-resume"
          disabled={!importAllowed || task.promoteRefusal !== undefined}
          title={task.promoteRefusal}
          onClick={handlePromote}
        >
          Import Session
        </button>
        {!task.importWorkspaces?.length ? (
          <span>
            {task.importUnavailableReason === "owned"
              ? "This conversation is already open in another task."
              : task.importUnavailableReason === "uncovered"
                ? BROWSE_ONLY_REASON
                : task.importUnavailableReason === "profile_mismatch_only"
                  ? "No configured workspace can import this session: the workspaces covering this project use a different agent history profile."
                  : "No configured workspace can import this session."}
          </span>
        ) : (
          !importAllowed && (
            <span>
              Open this session from a configured workspace to import it
              {importWorkspaceLinks?.length ? ": " : "."}
              {importWorkspaceLinks?.map(({ workspace, href }, index) => (
                <Fragment key={workspace}>
                  {index > 0 && ", "}
                  <a href={href}>{workspace}</a>
                </Fragment>
              ))}
            </span>
          )
        )}
      </div>
    ) : task.error && !task.alive && !task.resumable ? (
      <div class="resume-bar">
        <span class="session-failed-label">Session failed: {task.error}</span>
      </div>
    ) : task.permissionToolUseId !== undefined ? (
      <PermissionPromptFormHost
        onPermissionDraftEdit={onPermissionDraftEdit}
        onPermissionDraftSave={onPermissionDraftSave}
        onPermissionPromptCancelTimeout={onPermissionPromptCancelTimeout}
        onPermissionPromptResponse={onPermissionPromptResponse}
        uuid={uuid}
        tid={tid}
        key={task.permissionToolUseId}
        toolUseId={task.permissionToolUseId}
        toolName={task.permissionToolName!}
        tool_server={task.permissionToolServer}
        input={task.permissionInput!}
        reason={task.permissionReason}
        expiresAt={task.permissionExpiresAt}
        allowForSession={task.permissionAllowForSession!}
        denyReason={task.permissionDenyReason!}
        driver={task.driver}
        insertTextRef={insertTextRef}
      />
    ) : task.askToolUseId !== undefined ? (
      <AskUserFormHost
        onAskUserDraftEdit={onAskUserDraftEdit}
        onAskUserDraftSave={onAskUserDraftSave}
        onAskUserResponse={onAskUserResponse}
        uuid={uuid}
        tid={tid}
        key={task.askToolUseId}
        toolUseId={task.askToolUseId}
        questions={task.askQuestions!}
        insertTextRef={insertTextRef}
      />
    ) : task.agentDialog &&
      onAgentDialogResponse &&
      onAgentDialogCancelTimeout &&
      !exportMode ? (
      <AgentDialogForm
        key={task.agentDialog.dialog_id}
        dialog={task.agentDialog}
        disabled={connectionStatus !== "connected"}
        onResponse={onAgentDialogResponse}
        onCancelTimeout={onAgentDialogCancelTimeout}
      />
    ) : exportMode || !task.canCompose ? null : (
      <>
        {task.resumable && task.error && (
          <div key="resumable-error" class="resume-bar">
            <span class="session-failed-label">
              Session failed: {task.error}
            </span>
          </div>
        )}
        <TaskInputBox
          key="input-box"
          uuid={uuid}
          tid={tid}
          heicConversion={heicConversion}
          getHeicConversion={getHeicConversion}
          ordinaryDraftStore={ordinaryDraftStore}
          draftImageUploads={draftImageUploads!}
          onSend={onSend}
          onSaveDraft={onSaveDraft}
          onInterrupt={onInterrupt}
          suggestionsActive={isActive}
          canActivateSuggestion={canActivateSuggestion}
          supportsSteering={supportsSteering}
          showSessionLoading={showSessionLoading}
          disabled={connectionStatus !== "connected"}
          inputRef={inputRef}
          insertTextRef={insertTextRef}
          pasteTextRef={pasteTextRef}
        />
      </>
    );
  return (
    <>
      {browseOnlyReason && task.status !== "importable" && (
        <div class="resume-bar">{browseOnlyReason}</div>
      )}
      {!exportMode && !task.canCompose && task.resourceKind && (
        <ResourceTaskNotice
          task={{
            tid,
            resourceKind: task.resourceKind,
            parentTid: task.parentTid,
            actionRefusals: task.actionRefusals,
          }}
          interrupt={interruptControl(task)}
          disabled={connectionStatus !== "connected"}
          onInterrupt={() => {
            onInterrupt(task.uuid);
          }}
        />
      )}
      {content}
    </>
  );
});

type AskUserFormHostProps = Pick<
  Props,
  "uuid" | "onAskUserDraftEdit" | "onAskUserDraftSave" | "onAskUserResponse"
> & {
  tid: number;
  toolUseId: string;
  questions: NonNullable<ReturnType<typeof composer>["askQuestions"]>;
  insertTextRef: RefObject<((text: string) => void) | null>;
};

const AskUserFormHost = memo(function AskUserFormHost({
  uuid,
  onAskUserDraftEdit,
  onAskUserDraftSave,
  onAskUserResponse,
  tid,
  toolUseId,
  questions,
  insertTextRef,
}: AskUserFormHostProps) {
  const { draft } = useTaskProjection(uuid, askDraft)!;
  const [sending, setSending] = useState<"submit" | "dismiss">();
  const submit = (action: "submit" | "dismiss", content: string) => {
    setSending(action);
    onAskUserResponse(tid, toolUseId, content, () => {
      setSending(undefined);
    });
  };
  return (
    <AskUserForm
      questions={questions}
      draft={draft!}
      sending={sending}
      onDraftEdit={(draft) => {
        onAskUserDraftEdit(tid, toolUseId, draft);
      }}
      onDraftSave={(draft) => {
        onAskUserDraftSave(tid, toolUseId, draft);
      }}
      insertTextRef={insertTextRef}
      onSubmit={(submission) => {
        submit("submit", JSON.stringify(submission));
      }}
      onAbort={() => {
        submit(
          "dismiss",
          JSON.stringify({
            error: "User refused to answer questions",
          } satisfies AskUserQuestionResponse),
        );
      }}
    />
  );
});
type PermissionPromptFormHostProps = Pick<
  Props,
  | "uuid"
  | "onPermissionDraftEdit"
  | "onPermissionDraftSave"
  | "onPermissionPromptCancelTimeout"
  | "onPermissionPromptResponse"
> & {
  tid: number;
  toolUseId: string;
  toolName: string;
  tool_server?: string;
  input: Record<string, unknown>;
  reason?: string;
  expiresAt?: number;
  allowForSession: boolean;
  denyReason: boolean;
  driver?: string;
  insertTextRef: RefObject<((text: string) => void) | null>;
};

const PermissionPromptFormHost = memo(function PermissionPromptFormHost({
  uuid,
  onPermissionDraftEdit,
  onPermissionDraftSave,
  onPermissionPromptCancelTimeout,
  onPermissionPromptResponse,
  tid,
  toolUseId,
  toolName,
  tool_server,
  input,
  reason,
  expiresAt,
  allowForSession,
  denyReason,
  driver,
  insertTextRef,
}: PermissionPromptFormHostProps) {
  const { draft } = useTaskProjection(uuid, permissionDraft)!;
  const [sending, setSending] =
    useState<PermissionPromptResponse["behavior"]>();
  const submit = (response: PermissionPromptResponse) => {
    setSending(response.behavior);
    onPermissionPromptResponse(tid, toolUseId, JSON.stringify(response), () => {
      setSending(undefined);
    });
  };

  return (
    <PermissionPromptForm
      draft={draft!}
      onDraftEdit={(draft) => {
        onPermissionDraftEdit(tid, toolUseId, draft);
      }}
      onDraftSave={(draft) => {
        onPermissionDraftSave(tid, toolUseId, draft);
      }}
      insertTextRef={insertTextRef}
      toolName={toolName}
      tool_server={tool_server}
      driver={driver}
      input={input}
      reason={reason}
      expiresAt={expiresAt}
      allowForSession={allowForSession}
      denyReason={denyReason}
      sending={sending}
      onCancelTimeout={() => {
        onPermissionPromptCancelTimeout(tid, toolUseId);
      }}
      onAllow={() => {
        submit({ behavior: "allow" });
      }}
      onAllowForSession={() => {
        submit({ behavior: "allow_for_session" });
      }}
      onDeny={(message) => {
        submit({ behavior: "deny", ...(message ? { message } : {}) });
      }}
    />
  );
});

type FileViewerHostProps = Omit<
  ComponentProps<typeof FileViewer>,
  "trackedFiles" | "blocks" | "itemIdMap" | "selectedEditIndex" | "onSelectEdit"
> &
  Pick<Props, "uuid"> & {
    selectedEdit: FileEdit | null;
    onSelectEdit: (edit: FileEdit | null) => void;
  };

const FileViewerHost = memo(function FileViewerHost({
  uuid,
  selectedEdit,
  onSelectEdit,
  ...props
}: FileViewerHostProps) {
  const data = useTaskProjection(uuid, fileViewerData)!;
  const edits = props.selectedFile
    ? data.trackedFiles.get(props.selectedFile)?.edits
    : undefined;
  const index =
    selectedEdit &&
    edits?.findIndex(
      (edit) =>
        edit.toolUseId === selectedEdit.toolUseId &&
        edit.changeIndex === selectedEdit.changeIndex,
    );
  const selectedEditIndex =
    typeof index === "number" && index >= 0 ? index : null;

  return (
    <FileViewer
      {...props}
      {...data}
      selectedEditIndex={selectedEditIndex}
      onSelectEdit={(index) => {
        onSelectEdit(index === null ? null : edits![index]!);
      }}
    />
  );
});

interface DraftSessionViewProps {
  heicConversion: HeicConversionStatus;
  getHeicConversion: () => HeicConversionStatus;
  draftView: DraftView;
  unresolvedProjectMessage?: string;
  taskDriver?: TaskState["driver"];
  savedTask?: PoolSelectionTask;
  savedAgentName?: string;
  savedTypeRetainedAgents?: readonly string[];
  savedTypeAllowedAgents?: readonly string[];
  connectionStatus: ConnectionStatus;
  tasksLoading: boolean;
  entryPoints: EntryPointInfo[];
  agents: readonly AgentInfoEntry[];
  notices?: Record<string, Notice>;
  theme: Theme;
  onToggleTheme: () => void;
  onToggleSidebar: () => void;

  imageStore?: ControlledImageStore;
  draftImageUploads?: DraftImageUploads;
  serverDraftImages?: DraftImageList;
  createdByTid?: number;
  taskError?: string;
  draftReturn?: { reason?: string };
  bar?: TaskBarInputs;
  onSetArchived?: () => void;
  sendRefusal?: string;
  settingsRefusal?: string;
  killScope?: string;
  onKill?: (scope: KillScope) => void;
}

export function DraftSessionView({
  heicConversion,
  getHeicConversion,
  draftView,
  unresolvedProjectMessage,
  taskDriver,
  savedTask,
  savedAgentName,
  savedTypeRetainedAgents,
  savedTypeAllowedAgents,
  connectionStatus,
  tasksLoading,
  entryPoints,
  agents,
  notices,
  theme,
  onToggleTheme,
  onToggleSidebar,

  imageStore,
  draftImageUploads,
  serverDraftImages,
  createdByTid,
  taskError,
  draftReturn,
  bar,
  onSetArchived,
  sendRefusal,
  settingsRefusal,
  killScope,
  onKill,
}: DraftSessionViewProps) {
  const [settingsOpen, setSettingsOpen] = useState(false);
  const inputRef = useRef<HTMLTextAreaElement>(null);
  const insertTextRef = useRef<((text: string) => void) | null>(null);
  const pasteTextRef = useRef<((text: string) => void) | null>(null);
  const entryPointPickerRef = useRef<HTMLDivElement>(null);
  const { focus, overlayOpen, isOverlayOpen } = useSessionAutofocus();
  const disabled = draftView.textLocked ?? draftView.disabled;
  const policyReady =
    draftView.metadataReady &&
    (draftView.remoteTid === null || savedTypeAllowedAgents !== undefined);
  const configurationDisabled =
    settingsRefusal !== undefined ||
    draftView.disabled ||
    !draftView.metadataReady ||
    (draftView.kind === "resolved" && draftView.selectionLocked);

  const focusInput = useCallback(() => {
    inputRef.current?.focus();
  }, []);
  const focusPicker = useCallback(() => {
    entryPointPickerRef.current?.focus();
  }, []);

  useLayoutEffect(() => {
    const target =
      draftView.text !== "" || configurationDisabled
        ? inputRef.current
        : entryPointPickerRef.current;
    focus(target, !disabled);
  }, [
    configurationDisabled,
    disabled,
    draftView.text,
    draftView.viewKey,
    focus,
    overlayOpen,
  ]);

  useLayoutEffect(() => {
    if (disabled) return;
    const handler = (event: KeyboardEvent) => {
      const target = event.target;
      if (
        isOverlayOpen() ||
        isInteractiveTarget(target) ||
        (target instanceof Element && target.closest(".task-bar"))
      )
        return;
      if (
        event.ctrlKey ||
        event.metaKey ||
        event.altKey ||
        event.key.length !== 1
      )
        return;
      inputRef.current?.focus();
    };
    document.addEventListener("keydown", handler);
    return () => {
      document.removeEventListener("keydown", handler);
    };
  }, [disabled, isOverlayOpen]);

  useLayoutEffect(() => {
    if (disabled) return;
    const handler = (event: ClipboardEvent) => {
      if (isOverlayOpen()) return;
      const target = event.target;
      if (
        target instanceof HTMLTextAreaElement ||
        target instanceof HTMLInputElement
      )
        return;
      const text = event.clipboardData?.getData("text");
      if (!text) return;
      event.preventDefault();
      pasteTextRef.current?.(text);
    };
    document.addEventListener("paste", handler);
    return () => {
      document.removeEventListener("paste", handler);
    };
  }, [disabled, isOverlayOpen]);

  const { agentBound = false, firstSubmissionAccepted = false } =
    savedTask ?? {};
  const allowPool =
    draftView.remoteTid === null ||
    (savedTask !== undefined && canSelectTaskPool(savedTask));
  const agentName = draftView.agent;
  const agent = agents.find((entry) => entry.name === agentName);
  const savedAgent = agents.find(({ name }) => name === savedAgentName);
  const agentIsPool = Boolean(agent?.pool_members.length);
  const boundPoolName = agentIsPool && agentBound;
  const entryPoint = entryPoints.find(
    ({ name }) => name === draftView.entryPoint,
  );
  const allowedAgents =
    draftView.remoteTid !== null
      ? savedTypeAllowedAgents
      : entryPoint?.allowed_agents;
  const availableAgents = policyReady
    ? taskAgentChoices(
        agents,
        taskDriver,
        allowPool,
        !(
          draftView.usesStoppedSelection ||
          agentBound ||
          firstSubmissionAccepted
        ) ||
          (savedAgentName !== undefined &&
            canReplaceUnavailableAgent(savedAgent, agentBound)),
      ).filter(({ name }) => allowedAgents?.includes(name))
    : [];
  const agentChoices = pickerAgents(availableAgents);
  const savedAgentRetained =
    firstSubmissionAccepted &&
    savedAgentName !== undefined &&
    savedTypeRetainedAgents?.includes(savedAgentName);
  const retainsSavedAgent = agentName === savedAgentName && savedAgentRetained;
  const savedSelection =
    draftView.remoteTid !== null && savedAgentName
      ? {
          name: savedAgentName,
          agent: savedAgent,
          notAllowed:
            policyReady &&
            !allowedAgents?.includes(savedAgentName) &&
            !savedAgentRetained,
        }
      : undefined;
  const needsSavedAgent =
    draftView.remoteTid !== null && !agentName && !draftView.agentResolving;
  const agentPickerLabel = !policyReady
    ? agent?.display_name || agentName || "Loading agents…"
    : draftView.agentResolving
      ? `Default for ${draftView.entryPoint}`
      : needsSavedAgent
        ? "Choose an agent"
        : agentName && !availableAgents.some(({ name }) => name === agentName)
          ? retainsSavedAgent
            ? agentName
            : `${agentName} (not allowed)`
          : !agentName && entryPoint?.agent_error
            ? "No default agent"
            : undefined;
  const agentError =
    policyReady && !draftView.agentResolving
      ? agentName
        ? allowedAgents &&
          !allowedAgents.includes(agentName) &&
          !retainsSavedAgent
          ? `Agent '${agentName}' is not allowed for ${
              draftView.remoteTid !== null ? "this task" : entryPoint?.name
            }.`
          : undefined
        : needsSavedAgent
          ? "Choose an agent before sending this draft."
          : entryPoint?.agent_error
      : undefined;
  const settings = draftView.kind === "resolved" ? draftView : undefined;
  const settingsSelection =
    settings?.selectionLocked && draftView.remoteTid !== null
      ? settings.serverSettings
      : draftView;
  const settingsAgent = agents.find(
    ({ name }) => name === settingsSelection.agent,
  );
  const settingsPool = agentIsPool
    ? agent
    : settingsAgent?.pool_members.length
      ? settingsAgent
      : undefined;
  const agentSettingsPending =
    draftView.agentResolving || settingsSelection.agent !== agentName;
  const settingsDefaults = settingsPool
    ? undefined
    : entryPoints.find(({ name }) => name === settingsSelection.entryPoint)
        ?.settings_defaults?.[settingsSelection.agent ?? ""];
  const entryWriteError = settings?.errors.find(
    ({ field }) => field === "entry_point",
  );
  const agentWriteError = settings?.errors.find(
    ({ field }) => field === "agent",
  );
  const firstError = settings?.errors[0]?.message ?? settingsDefaults?.error;
  const settingsErrorVersion = settings?.settingsErrorVersion;
  useEffect(() => {
    if (firstError !== undefined) setSettingsOpen(true);
  }, [firstError, settingsErrorVersion]);
  const requestPrompts = useRef(settings?.requestPrompts);
  requestPrompts.current = settings?.requestPrompts;
  useEffect(() => {
    if (
      settingsOpen &&
      settings?.remoteTid != null &&
      !settingsPool &&
      !agentSettingsPending
    )
      requestPrompts.current?.();
  }, [
    settingsOpen,
    settingsPool,
    agentSettingsPending,
    settings?.remoteTid,
    settingsDefaults,
    draftView.text,
    settings?.serverSettings.overrides,
    settings?.serverSettings.title,
    settings?.serverSettings.entryPoint,
    settings?.serverSettings.agent,
  ]);
  const title = settings?.title ?? "";
  const changeText = (text: string) => {
    if (draftView.kind === "resolved") draftView.onTextChange(text);
  };
  const changeEntryPoint = (entryPoint: string) => {
    if (draftView.kind === "resolved") draftView.onEntryPointChange(entryPoint);
  };
  const changeAgent = (agent: string) => {
    if (draftView.kind === "resolved") draftView.onAgentChange(agent);
  };
  const submit = (images: readonly DraftImage[]) => {
    if (draftView.kind === "resolved") {
      requestNotificationPermissionFromGesture();
      draftView.onSubmit(images);
    }
  };

  const bannerPanel = useMemo(
    () => ({
      draft: true,
      open: settingsOpen,
      onOpenChange: setSettingsOpen,
      settings: settings ? (
        <TaskSettingsForm
          mode="draft"
          alive={false}
          defaults={settingsDefaults}
          defaultsLoadingReason={
            settingsPool
              ? `Pool ${settingsPool.name} assigns an agent when this draft is sent. Pick an agent to change its settings.`
              : undefined
          }
          agent={settingsAgent}
          title={settings.title}
          createdByTid={createdByTid}
          overrides={settings.overrides}
          awaitingDraft={settings.remoteTid === null}
          prompts={
            settingsPool || agentSettingsPending ? undefined : settings.prompts
          }
          errors={settings.errors.filter(
            (error) => error !== entryWriteError && error !== agentWriteError,
          )}
          disabledReason={
            settingsRefusal ??
            (draftView.disabled
              ? "Task settings are unavailable while the draft is locked"
              : !draftView.metadataReady
                ? "Waiting for task settings to load"
                : undefined)
          }
          overridesLocked={settings.settingsLocked || !draftView.metadataReady}
          titleLocked={settings.titleLocked}
          onTitleChange={settings.onTitleChange}
          onOverridesChange={settings.onOverridesChange}
        />
      ) : undefined,
    }),
    [
      settingsOpen,
      settingsRefusal,
      settings,
      settingsDefaults,
      settingsPool,
      agentSettingsPending,
      settingsAgent,
      createdByTid,
      entryWriteError,
      agentWriteError,
      draftView.disabled,
      draftView.metadataReady,
    ],
  );

  const draftNotice =
    taskError && draftReturn?.reason === undefined
      ? { description: "Agent startup failed", impact: taskError }
      : draftReturn
        ? {
            description: "Message returned to the composer",
            impact: draftReturn.reason ?? "",
          }
        : undefined;
  return (
    <>
      <SystemBanner
        tid={draftView.remoteTid ?? undefined}
        bar={bar && { inputs: bar, pane: "draft" }}
        title={
          unresolvedProjectMessage ??
          (hasDraftTitle(title) ? title : "New task")
        }
        createdByTid={settings ? undefined : createdByTid}
        modified={
          hasDraftTitle(title) ||
          Object.keys(settings?.serverSettings.overrides ?? {}).length > 0
        }
        panel={bannerPanel}
        agentName={agentName}
        agentDisplayName={
          boundPoolName ? undefined : (agent?.display_name ?? agent?.driver)
        }
        agentPool={agentIsPool && !agentBound}
        agentDriver={boundPoolName ? undefined : agent?.driver}
        onSetArchived={onSetArchived}
        killScope={killScope}
        onKill={onKill}
        connectionStatus={connectionStatus}
        tasksLoading={tasksLoading}
        theme={theme}
        onToggleTheme={onToggleTheme}
        onToggleSidebar={onToggleSidebar}
      />
      <div class="welcome-prompt">
        <div class="session-empty-inner">
          <div class="welcome-page-header">
            <LogoBanner />
          </div>
          {notices && <NoticeBar notices={notices} />}
          {draftNotice && (
            <NoticeBar
              role="alert"
              notices={{
                draft: {
                  level: "alert",
                  ...draftNotice,
                },
              }}
            />
          )}
          <SessionConfig
            entryPoints={entryPoints}
            selected={draftView.entryPoint}
            selectedAgentIsPool={agentIsPool}
            selectedAgent={agentName}
            onEntryPointChange={changeEntryPoint}
            disabled={configurationDisabled || draftView.usesStoppedSelection}
            pickerRef={entryPointPickerRef}
            onConfirm={focusInput}
            onType={focusInput}
          />
          {entryWriteError && (
            <p class="task-settings-error" role="alert">
              {entryWriteError.message}
            </p>
          )}
          <AgentPicker
            agents={availableAgents}
            selected={agentName}
            onChange={changeAgent}
            disabled={
              configurationDisabled ||
              !policyReady ||
              (agentChoices.length === 1 &&
                agentChoices[0]?.name === agentName) ||
              // Every allowed agent is hidden.
              (agentChoices.length === 0 && availableAgents.length > 0)
            }
            unlistedSelection={agentPickerLabel}
            savedSelection={savedSelection}
          />
          {agentWriteError && (
            <p class="task-settings-error" role="alert">
              {agentWriteError.message}
            </p>
          )}
          {agentError && (
            <p class="task-settings-note" role="alert">
              {agentError}
            </p>
          )}
          {settings?.notice && (
            <p class="task-settings-note" role="status">
              {settings.notice}
            </p>
          )}
          <InputBox
            heicConversion={heicConversion}
            getHeicConversion={getHeicConversion}
            mode="controlled"
            imageInputUnavailable={
              draftView.kind === "resolved"
                ? draftView.imageInputUnavailable
                : undefined
            }
            value={draftView.text}
            onChange={changeText}
            onBlur={
              draftView.kind === "resolved" ? draftView.onBlur : undefined
            }
            onSubmit={submit}
            submitDisabled={!draftView.submitReady}
            sendRefusal={sendRefusal}
            submitBlock={
              draftView.kind === "resolved" ? draftView.submitBlock : undefined
            }
            composerResetToken={draftView.composerResetToken}
            imageStore={imageStore}
            tid={draftView.remoteTid ?? undefined}
            serverDraftImages={serverDraftImages}
            draftImageUploads={draftImageUploads}
            onRemoveAttachment={
              draftView.kind === "resolved"
                ? draftView.onRemoveAttachment
                : undefined
            }
            imageKey={
              draftView.kind === "resolved" ? draftView.editorId : undefined
            }
            interrupt={{ shown: false }}
            onInterrupt={() => {}}
            isProcessing={false}
            disabled={disabled}
            inputRef={inputRef}
            insertTextRef={insertTextRef}
            pasteTextRef={pasteTextRef}
            onEscape={configurationDisabled ? undefined : focusPicker}
          />
        </div>
      </div>
    </>
  );
}

const quotableTextSelector = ".message-list, .file-viewer, [data-quotable]";

function getMessageSelection(): Selection | undefined {
  const selection = window.getSelection();
  if (!selection) return;
  let region: Element | undefined;
  for (let i = 0; i < selection.rangeCount; i++) {
    const range = selection.getRangeAt(i);
    if (range.collapsed) continue;
    const container = range.commonAncestorContainer;
    const element =
      container instanceof Element ? container : container.parentElement;
    const rangeRegion = element?.closest(quotableTextSelector);
    if (!rangeRegion || (region && rangeRegion !== region)) return;
    region = rangeRegion;
  }
  if (region) return selection;
}

function QuoteSelectionButton({
  isActive,
  onQuote,
}: {
  isActive: boolean;
  onQuote: () => boolean;
}) {
  const [pos, setPos] = useState<{ x: number; y: number } | null>(null);
  const [isMobile, setIsMobile] = useState(false);

  useEffect(() => {
    const mql = window.matchMedia("(hover: hover) and (pointer: fine)");
    setIsMobile(!mql.matches);
    const handler = (e: MediaQueryListEvent) => {
      setIsMobile(!e.matches);
    };
    mql.addEventListener("change", handler);
    return () => {
      mql.removeEventListener("change", handler);
    };
  }, []);

  useEffect(() => {
    if (!isMobile || !isActive) {
      setPos(null);
      return;
    }
    const update = () => {
      const sel = getMessageSelection();
      if (!sel) {
        setPos(null);
        return;
      }
      const rect = sel.getRangeAt(0).getBoundingClientRect();
      setPos({
        x: rect.left + rect.width / 2,
        y: rect.bottom,
      });
    };

    document.addEventListener("selectionchange", update);
    return () => {
      document.removeEventListener("selectionchange", update);
    };
  }, [isMobile, isActive]);

  if (!pos) return null;

  return (
    <button
      class="btn quote-selection-btn"
      style={{ left: `${pos.x}px`, top: `${pos.y}px` }}
      onPointerDown={(e: PointerEvent) => {
        e.preventDefault();
      }}
      onClick={() => {
        if (onQuote()) setPos(null);
      }}
    >
      Quote
    </button>
  );
}
