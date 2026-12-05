import type { DraftImageUploads } from "../draftImageUploads";
import { agentPickerReady } from "../draftReconciler";
import { useOverlayOpen } from "../overlay";
import { hasDraftTitle } from "../draftReconciler";
import { TaskSettingsForm } from "./TaskSettingsForm";
import { normalizeFilePath } from "../lib/localFileLinks";
import { isInteractiveTarget } from "../utils";
import { LocalFileContext } from "./LocalFileContext";
import { memo } from "preact/compat";
import {
  useRef,
  useEffect,
  useLayoutEffect,
  useMemo,
  useState,
  useCallback,
} from "preact/hooks";
import { MarkdownQuote, selectionToMarkdown } from "../vendor/quote-selection";
import { historyBusy } from "../taskFrames";
import type { TaskState } from "../types";
import { permissionAwaitingAgent } from "../permissionHandoff";
import type { SubtaskEnd } from "../subtaskResultParent";
import type { ToastEntry } from "../useToast";
import type { Theme } from "../useTheme";
import type {
  EntryPointInfo,
  AgentInfo,
  DraftView,
  TaskPanelSettings,
} from "../useSessionManager";
import type {
  AskUserQuestionDraftAnswer,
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
  type ConversationOutlineEntry,
} from "../conversationOutline";
import { ConversationOutline } from "./ConversationOutline";
import { MessageList } from "./MessageList";
import { InputBox } from "./InputBox";
import type { ControlledImageStore } from "../controlledImageStore";
import { SessionConfig } from "./SessionConfig";
import { AgentPicker } from "./AgentPicker";
import { AskUserForm } from "./AskUserForm";
import { PermissionPromptForm } from "./PermissionPromptForm";
import {
  FileViewer,
  firstTreePath,
  fileViewerModeForSelection,
  type ViewMode,
} from "./FileViewer";
import { requestNotificationPermissionFromGesture } from "../useNotifications";
import { LogoBanner } from "./LogoBanner";

interface SessionViewProps {
  task: TaskState;
  connectionStatus: ConnectionStatus;
  tasksLoading: boolean;
  isActive: boolean;
  onSend: (uuid: string, text: string, images?: readonly DraftImage[]) => void;
  onInterrupt: (uuid: string) => void;
  onKill: (uuid: string) => void;
  onCloseStdin: (uuid: string) => void;
  onResume: (uuid: string) => void;
  onPromote?: (tid: number) => void;
  onFork: (tid: number, anchor: string) => void;
  onUndo: (tid: number, anchor: string) => void;
  onLoadMoreHistory?: (tid: number) => void;
  onLoadAllHistory?: (tid: number) => void;
  outlineOpen?: boolean;
  onToggleOutline?: () => void;
  onCloseOutline?: () => void;
  onUnsend?: (tid: number, nonce: string) => void;
  onBackgroundToolCall?: (tid: number, toolUseId: string) => void;
  onApproveRetry?: (tid: number, toolName: string, input: unknown) => void;
  onUndoConfirm: (
    tid: number,
    revertConversation: boolean,
    revertFiles: boolean,
  ) => void;
  onUndoDismiss: (tid: number) => void;
  onAcknowledgeRecoveredDrafts: (tid: number, throughSeq: number) => void;
  ordinaryDraftStore: OrdinaryDraftStore;
  onSaveDraft?: (
    tid: number,
    draft: string,
    trigger: DraftSaveTrigger,
  ) => boolean;
  addToast?: (level: ToastEntry["level"], message: string) => void;
  onAskUserDraftEdit: (
    tid: number,
    toolUseId: string,
    draft: AskUserQuestionDraftAnswer[],
  ) => void;
  onAskUserDraftSave: (
    tid: number,
    toolUseId: string,
    draft: AskUserQuestionDraftAnswer[],
  ) => void;
  onAskUserResponse: (tid: number, toolUseId: string, content: string) => void;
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
  ) => void;
  theme: Theme;
  onToggleTheme: () => void;
  onToggleSidebar: () => void;

  titleSavePending?: boolean;
  settingsAgent?: AgentInfo;
  settingsAgents?: readonly AgentInfo[];
  onExistingTaskTypeChange?: (tid: number, taskType: string) => void;
  settingsAllowedAgents?: readonly string[];
  onExistingAgentChange?: (tid: number, agentName: string) => void;
  settings?: TaskPanelSettings;
  settingsPrompts?: TaskPromptsMessage;
  requestTaskSettings?: (tid: number) => void;
  onExistingOverridesChange?: (tid: number, overrides: TaskOverrides) => void;
  onSetTaskTitle?: (
    tid: number,
    title: string,
    onResult: (success: boolean) => void,
  ) => void;
  onSetArchived?: (tid: number, archived: boolean) => void;
  onEditMessage?: (tid: number, uuid: string, content: string) => void;
  onSuggestionFeedback?: (tid: number, traceId: string, note: string) => void;
  onEditRawEvent?: (tid: number, seq: number, content: string) => void;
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

type Props = SessionViewProps &
  (
    | { exportMode: true; draftImageUploads?: never }
    | { exportMode?: false; draftImageUploads: DraftImageUploads }
  );

function SessionViewInner({
  task,
  connectionStatus,
  tasksLoading,
  isActive,
  onSend,
  draftImageUploads,
  onInterrupt,
  onKill,
  onCloseStdin,
  onResume,
  onPromote,
  onFork,
  onUndo,
  onLoadMoreHistory,
  onLoadAllHistory,
  outlineOpen = false,
  onToggleOutline,
  onCloseOutline,
  onUnsend,
  onBackgroundToolCall,
  onApproveRetry,
  onUndoConfirm,
  onUndoDismiss,
  onAcknowledgeRecoveredDrafts,
  ordinaryDraftStore,
  onSaveDraft,
  addToast,
  onAskUserDraftEdit,
  onAskUserDraftSave,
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
  onExistingAgentChange,
  onExistingTaskTypeChange,
  settings,
  settingsPrompts,
  requestTaskSettings,
  onExistingOverridesChange,
  onSetTaskTitle,
  onSetArchived,
  onEditMessage,
  onSuggestionFeedback,
  onEditRawEvent,
  agentDisplayName,
  exportMode,
  subtaskEnd,
  createdByTid,
  heicConversion,
  getHeicConversion,
}: Props) {
  const inputRef = useRef<HTMLTextAreaElement>(null);
  const insertTextRef = useRef<((text: string) => void) | null>(null);
  const pasteTextRef = useRef<((text: string) => void) | null>(null);
  const resumeRef = useRef<HTMLButtonElement>(null);

  const tid = task.tid as number;
  const containerRef = useRef<HTMLDivElement>(null);
  const showOutline = isActive && outlineOpen;
  const publishedOutline = showOutline && task.historyLoaded;
  const { messages, blocks } = task;
  const outline = useMemo(
    () => (publishedOutline ? conversationOutline({ messages, blocks }) : []),
    [publishedOutline, messages, blocks],
  );
  const historyWindow =
    !exportMode && onLoadMoreHistory && onLoadAllHistory
      ? {
          start: task.historyWindowStart,
          expanding: historyBusy(task),
          received: task.historyReceived,
          total: task.historyTotal,
          loadMore: () => {
            onLoadMoreHistory(tid);
          },
          loadAll: () => {
            onLoadAllHistory(tid);
          },
        }
      : undefined;

  const selectOutlineEntry = (entry: ConversationOutlineEntry) => {
    const row = containerRef.current?.querySelector(
      `[data-outline-key="${CSS.escape(entry.messageKey)}"]`,
    );
    const target =
      entry.kind === "user" || row?.classList.contains("show-source")
        ? row
        : row?.querySelector(`[data-outline-key="${CSS.escape(entry.key)}"]`);
    if (!target)
      throw new Error(`Missing conversation overview target: ${entry.key}`);
    target.scrollIntoView({ block: "start" });
    if (matchMedia("(max-width: 768px)").matches) onCloseOutline!();
  };

  const canMutateHistory = task.status !== "importable";
  const [settingsOpen, setSettingsOpen] = useState(false);
  const orphan =
    canMutateHistory && requestTaskSettings !== undefined && !settingsAgent;
  useEffect(() => {
    if (
      settingsOpen &&
      isActive &&
      canMutateHistory &&
      settingsAgent &&
      task.tid !== null
    )
      requestTaskSettings?.(task.tid);
  }, [
    settingsOpen,
    isActive,
    canMutateHistory,
    requestTaskSettings,
    settingsAgent,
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
  const handleSend = useCallback(
    (text: string, images?: readonly DraftImage[]) => {
      requestNotificationPermissionFromGesture();
      onSend(task.uuid, text, images);
    },
    [onSend, task.uuid],
  );

  const handlePromote = useCallback(() => {
    onPromote?.(tid);
  }, [onPromote, tid]);

  const [fileViewerState, setFileViewerState] = useState<{
    open: boolean;
    selectedFile: string | null;
    selectedEditIndex: number | null;
    viewMode: ViewMode;
    height: number;
  } | null>(null);

  const [linkedFiles, setLinkedFiles] = useState<readonly string[]>([]);
  const trackedFilesRef = useRef(task.trackedFiles);
  const cwdRef = useRef(task.sessionInfo?.cwd);
  trackedFilesRef.current = task.trackedFiles;
  cwdRef.current = task.sessionInfo?.cwd;

  const openFileViewer = useCallback(
    (filePath: string, mode?: ViewMode) => {
      const cwd = cwdRef.current;
      const trackedFiles = trackedFilesRef.current;
      const absolutePath = trackedFiles.has(filePath)
        ? filePath
        : normalizeFilePath(filePath, cwd);
      const tracked = trackedFiles.get(absolutePath);
      setFileViewerState((prev) => ({
        open: true,
        selectedFile: absolutePath,
        selectedEditIndex:
          mode !== "cumulative" && tracked && tracked.edits.length > 0
            ? tracked.edits.length - 1
            : null,
        viewMode: fileViewerModeForSelection(
          mode ?? prev?.viewMode,
          absolutePath,
          tracked !== undefined,
          !exportMode && absolutePath.startsWith("/"),
        ),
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

  useEffect(() => {
    if (!fileViewerState?.selectedFile) return;
    if (
      task.trackedFiles.has(fileViewerState.selectedFile) ||
      linkedFiles.includes(fileViewerState.selectedFile)
    )
      return;
    setFileViewerState(null);
  }, [fileViewerState?.selectedFile, task.trackedFiles, linkedFiles]);

  const scrollToToolCall = useCallback((toolUseId: string) => {
    const el = document.getElementById(`tool-${toolUseId}`);
    el?.scrollIntoView({ behavior: "smooth", block: "center" });
  }, []);

  // Auto-focus input box, resume button, or entry-point picker when session
  // becomes active. Skip on touch devices to avoid opening the virtual keyboard.
  // Runs after every render while active so we can re-focus when the target
  // element first mounts (loading screen → ready) or when it gets swapped to a
  // different DOM node (e.g. default InputBox → welcome InputBox once
  // entryPoints arrives via the draft re-adoption effect). Also restore focus
  // when the last overlay closes and leaves focus on the document body.
  const { focus, isOverlayOpen } = useSessionAutofocus();
  useLayoutEffect(() => {
    const target =
      task.status === "importable" ? resumeRef.current : inputRef.current;
    focus(target, isActive);
  });

  const handleSaveDraft = useCallback(
    (draft: string, trigger: DraftSaveTrigger) =>
      onSaveDraft?.(tid, draft, trigger) ?? false,
    [onSaveDraft, tid],
  );

  const handleSetArchived = useCallback(() => {
    onSetArchived?.(tid, !task.archived);
  }, [onSetArchived, tid, task.archived]);

  const handleSelectFile = useCallback((path: string) => {
    setFileViewerState((s) =>
      s ? { ...s, selectedFile: path, selectedEditIndex: null } : s,
    );
  }, []);

  const handleSelectEdit = useCallback((idx: number | null) => {
    setFileViewerState((s) => (s ? { ...s, selectedEditIndex: idx } : s));
  }, []);

  const handleChangeViewMode = useCallback((mode: ViewMode) => {
    setFileViewerState((s) => (s ? { ...s, viewMode: mode } : s));
  }, []);

  const handleResize = useCallback((h: number) => {
    setFileViewerState((s) => (s ? { ...s, height: h } : s));
  }, []);

  const handleRecoveredDraftsConsumed = useCallback(
    (throughSeq: number) => {
      onAcknowledgeRecoveredDrafts(tid, throughSeq);
    },
    [onAcknowledgeRecoveredDrafts, tid],
  );

  const ask = task.pendingAskUser;
  const permission = task.pendingPermission ?? permissionAwaitingAgent(task);

  const handlePermissionAllow = (toolUseId: string) => {
    onPermissionPromptResponse(
      tid,
      toolUseId,
      JSON.stringify({ behavior: "allow" }),
    );
  };

  const handlePermissionDeny = (toolUseId: string, message?: string) => {
    onPermissionPromptResponse(
      tid,
      toolUseId,
      JSON.stringify({
        behavior: "deny",
        ...(message ? { message } : {}),
      }),
    );
  };

  const quoteSelection = useCallback(
    (event?: KeyboardEvent) => {
      const sel = getMessageSelection();
      if (!sel) return false;
      const insertText = insertTextRef.current;
      if (!insertText) {
        if (permission) {
          addToast?.("info", "Click Deny to add a reason, then quote into it");
        } else if (task.pendingAskUser) {
          addToast?.("info", 'Open an "Other" answer to quote into it');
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
    [addToast, permission, task.pendingAskUser],
  );

  useLayoutEffect(() => {
    if (!isActive) return;
    const handler = (e: KeyboardEvent) => {
      if (isOverlayOpen() || isInteractiveTarget(e.target)) return;
      if (e.ctrlKey || e.metaKey || e.altKey) return;

      // Quote-reply: press r with text selected inside the message list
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
      if (!text) return;
      e.preventDefault();
      pasteTextRef.current?.(text);
    };
    document.addEventListener("paste", handler);
    return () => {
      document.removeEventListener("paste", handler);
    };
  }, [isActive, isOverlayOpen]);

  const filesOpen = fileViewerState !== null;
  const toggleTaskChanges = useCallback(() => {
    if (filesOpen) {
      closeFileViewer();
    } else {
      const path = firstTreePath([...task.trackedFiles.keys()]);
      if (path !== undefined) openFileViewer(path, "cumulative");
    }
  }, [filesOpen, closeFileViewer, openFileViewer, task.trackedFiles]);

  const baseDir = task.sessionInfo?.cwd || null;
  const fileAccess = useMemo(
    () => ({
      tid,
      baseDir,
      ancestorPaths: [],
      openInFileViewer: openLinkedFile,
    }),
    [tid, baseDir, openLinkedFile],
  );

  const agentPolicyReady = agentPickerReady(
    settingsAllowedAgents !== undefined,
    settingsAgents ?? null,
  );
  const sameDriverAgents = useMemo(
    () =>
      settingsAgents?.filter(
        (agent) =>
          agent.driver === task.driver &&
          settingsAllowedAgents?.includes(agent.name),
      ) ?? [],
    [settingsAgents, task.driver, settingsAllowedAgents],
  );
  const showAgentPicker = onExistingAgentChange !== undefined;
  const showSettings =
    canMutateHistory && settingsAgent && settings && onExistingOverridesChange;

  const savedAgent = task.agentName ?? task.sessionInfo?.agent_name;
  const loadingAgentPicker = useMemo(
    () =>
      canMutateHistory && showAgentPicker && !agentPolicyReady && savedAgent ? (
        <section
          class="task-settings-form"
          role="group"
          aria-label="Task settings"
        >
          <label class="task-panel-row task-settings-field">
            <span class="task-settings-label">Agent</span>
            <AgentPicker
              agents={[]}
              selected={savedAgent}
              unlistedSelection={savedAgent}
              disabled
              className="text-input"
              onChange={() => {}}
            />
          </label>
        </section>
      ) : undefined,
    [canMutateHistory, showAgentPicker, agentPolicyReady, savedAgent],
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

  const handleKill = useCallback(() => {
    onKill(task.uuid);
  }, [onKill, task.uuid]);
  const handleCloseStdin = useCallback(() => {
    onCloseStdin(task.uuid);
  }, [onCloseStdin, task.uuid]);
  const handleResume = useCallback(() => {
    onResume(task.uuid);
  }, [onResume, task.uuid]);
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
              orphan && !loadingAgentPicker
                ? "Task settings are unavailable because this agent is no longer configured."
                : undefined,
            showAgentPicker: Boolean(
              (showSettings && showAgentPicker) || loadingAgentPicker,
            ),
            showTypePicker: Boolean(showSettings && typePicker),
            settings: showSettings ? (
              <TaskSettingsForm
                mode="existing"
                alive={task.alive}
                processing={task.isProcessing}
                switchPending={settings.edit.overrides.pending.length > 0}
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
                          sameDriverAgents.length === 0 ||
                          (sameDriverAgents.length === 1 &&
                            sameDriverAgents[0]?.name ===
                              settings.edit.desiredAgent),
                        unlistedSelection: !agentPolicyReady
                          ? settings.edit.desiredAgent
                          : settingsAllowedAgents?.includes(
                                settings.edit.desiredAgent,
                              )
                            ? undefined
                            : `${settings.edit.desiredAgent} (not allowed)`,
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
              loadingAgentPicker
            ),
          },
    [
      task.tid,
      settingsOpen,
      orphan,
      showSettings,
      showAgentPicker,
      loadingAgentPicker,
      agentPolicyReady,
      sameDriverAgents,
      settingsAllowedAgents,
      task.alive,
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
  const view = (
    <>
      <SystemBanner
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
        agentDisplayName={agentDisplayName ?? task.sessionInfo?.agent}
        agentDriver={task.driver}
        sessionInfo={task.sessionInfo}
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
        ending={task.ending}
        endRequested={task.endRequested}
        alive={task.alive}
        canKill={task.canKill}
        killScope={task.killScope}
        theme={theme}
        onToggleTheme={onToggleTheme}
        onKill={handleKill}
        onCloseStdin={handleCloseStdin}
        titleSavePending={titleSavePending}
        onSetTitle={
          onSetTaskTitle && !exportMode && canMutateHistory && !orphan
            ? handleSetTitle
            : undefined
        }
        taskType={task.taskType}
        onToggleSidebar={onToggleSidebar}
        archived={task.archived}
        archiving={task.archiving}
        onSetArchived={
          // Show stopped-task actions with the rebuilt transcript at task_history_end.
          onSetArchived && task.historyLoaded ? handleSetArchived : undefined
        }
        resumable={task.resumable}
        onResume={task.historyLoaded ? handleResume : undefined}
        exportMode={exportMode}
      />
      {fileViewerState && (
        <FileViewer
          linkedFiles={linkedFiles}
          trackedFiles={task.trackedFiles}
          blocks={task.blocks}
          itemIdMap={task.itemIdMap}
          selectedFile={fileViewerState.selectedFile}
          selectedEditIndex={fileViewerState.selectedEditIndex}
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
        {!task.historyLoaded ? (
          <div class="session-loading">
            <span>Loading session…</span>
            {task.historyTotal != null && task.historyTotal > 0 && (
              <div class="session-loading-progress">
                <div
                  class="session-loading-bar"
                  style={{
                    width: `${Math.min(
                      100,
                      ((task.historyReceived ?? 0) / task.historyTotal) * 100,
                    )}%`,
                  }}
                />
              </div>
            )}
          </div>
        ) : task.messages.length === 0 &&
          !task.isProcessing &&
          subtaskEnd === undefined ? (
          <div class="welcome-prompt">
            <div class="welcome-box">
              <LogoBanner />
              <p class="welcome-subtitle">Multi-agent orchestration system</p>
            </div>
          </div>
        ) : (
          <MessageList
            containerRef={containerRef}
            taskTid={tid}
            messages={task.messages}
            replacementEvents={task.replacementEvents}
            userBeforeWindow={task.historyUserBeforeWindow}
            historyWindow={historyWindow}
            historyOperations={task.historyOperations}
            blocks={task.blocks}
            isProcessing={task.isProcessing}
            compactOutputChars={task.compactOutputChars}
            bandStatus={deriveBandStatus(
              normalizeSessionStatus(task.sessionStatus),
              task.isProcessing,
              task.turnWorking,
              task.ending,
              task.alive,
            )}
            onFork={canMutateHistory ? onFork : undefined}
            onUndo={canMutateHistory ? onUndo : undefined}
            // Hide the preview in the switch commit, before dismissal clears it.
            undoPending={isActive && canMutateHistory ? task.undoPending : null}
            onUndoConfirm={onUndoConfirm}
            onUndoDismiss={onUndoDismiss}
            onUnsend={
              task.alive && task.driver === "claude" ? onUnsend : undefined
            }
            onBackgroundToolCall={
              task.alive && task.sessionInfo?.supports_tool_call_backgrounding
                ? onBackgroundToolCall
                : undefined
            }
            onApproveRetry={task.alive ? onApproveRetry : undefined}
            onEditMessage={
              canMutateHistory && !task.alive ? onEditMessage : undefined
            }
            onEditRawEvent={
              canMutateHistory && !task.alive ? onEditRawEvent : undefined
            }
            onViewFile={openFileViewer}
            itemEnrichments={task.itemEnrichments}
            subtaskEnd={subtaskEnd}
          />
        )}
        {showOutline && (
          <ConversationOutline
            entries={outline}
            loading={!task.historyLoaded}
            historyWindow={historyWindow}
            onSelect={selectOutlineEntry}
            onClose={onCloseOutline!}
          />
        )}
      </div>
      {task.undoPending?.kind === "applying" ? (
        <div class="undo-progress-banner" role="status">
          Undoing…
        </div>
      ) : (
        task.undoResult && (
          <div class="undo-result-banner">{task.undoResult}</div>
        )
      )}
      <QuoteSelectionButton isActive={isActive} onQuote={quoteSelection} />
      {task.status === "importable" ? (
        <div class="resume-bar">
          <button
            ref={resumeRef}
            class="btn btn-resume"
            onClick={handlePromote}
          >
            Import Session
          </button>
        </div>
      ) : task.error && !task.alive && !task.resumable ? (
        <div class="resume-bar">
          <span class="session-failed-label">Session failed: {task.error}</span>
        </div>
      ) : permission ? (
        <PermissionPromptForm
          key={permission.toolUseId}
          draft={permission.draft}
          onDraftEdit={(draft) => {
            onPermissionDraftEdit(tid, permission.toolUseId, draft);
          }}
          onDraftSave={(draft) => {
            onPermissionDraftSave(tid, permission.toolUseId, draft);
          }}
          insertTextRef={insertTextRef}
          toolName={permission.toolName}
          tool_server={permission.tool_server}
          driver={task.driver}
          input={permission.input}
          reason={permission.reason}
          expiresAt={permission.expiresAt}
          sending={!task.pendingPermission}
          onCancelTimeout={() => {
            onPermissionPromptCancelTimeout(tid, permission.toolUseId);
          }}
          onAllow={() => {
            handlePermissionAllow(permission.toolUseId);
          }}
          onDeny={(message) => {
            handlePermissionDeny(permission.toolUseId, message);
          }}
        />
      ) : ask ? (
        <AskUserForm
          key={ask.toolUseId}
          questions={ask.questions}
          draft={ask.draft}
          onDraftEdit={(draft) => {
            onAskUserDraftEdit(tid, ask.toolUseId, draft);
          }}
          onDraftSave={(draft) => {
            onAskUserDraftSave(tid, ask.toolUseId, draft);
          }}
          insertTextRef={insertTextRef}
          onSubmit={(answers) => {
            onAskUserResponse(tid, ask.toolUseId, JSON.stringify({ answers }));
          }}
          onAbort={() => {
            onAskUserResponse(
              tid,
              ask.toolUseId,
              JSON.stringify({ error: "User refused to answer questions" }),
            );
          }}
        />
      ) : exportMode ? null : (
        <>
          {task.resumable && task.error && (
            <div key="resumable-error" class="resume-bar">
              <span class="session-failed-label">
                Session failed: {task.error}
              </span>
            </div>
          )}
          <InputBox
            heicConversion={heicConversion}
            getHeicConversion={getHeicConversion}
            key="input-box"
            onSend={handleSend}
            onInterrupt={() => {
              onInterrupt(task.uuid);
            }}
            isProcessing={task.isProcessing}
            ending={task.ending}
            disabled={connectionStatus !== "connected"}
            sessionId={task.uuid}
            tid={tid}
            recoveredDrafts={task.recoveredDrafts}
            onRecoveredDraftsConsumed={handleRecoveredDraftsConsumed}
            serverDraft={task.serverDraft}
            serverDraftImages={task.serverDraftImages}
            draftImageUploads={draftImageUploads}
            ordinaryDraftStore={ordinaryDraftStore}
            onSaveDraft={onSaveDraft ? handleSaveDraft : undefined}
            inputRef={inputRef}
            insertTextRef={insertTextRef}
            pasteTextRef={pasteTextRef}
            suggestions={task.suggestions?.items}
            suggestionsTraceId={task.suggestions?.traceId}
            onSuggestionFeedback={
              onSuggestionFeedback &&
              ((traceId, note) => {
                onSuggestionFeedback(tid, traceId, note);
              })
            }
          />
        </>
      )}
    </>
  );
  return exportMode ? (
    view
  ) : (
    <LocalFileContext.Provider value={fileAccess}>
      {view}
    </LocalFileContext.Provider>
  );
}

export const SessionView = memo(SessionViewInner);

interface DraftSessionViewProps {
  heicConversion: HeicConversionStatus;
  getHeicConversion: () => HeicConversionStatus;
  draftView: DraftView;
  unresolvedProjectMessage?: string;
  taskDriver?: TaskState["driver"];
  savedTypeAllowedAgents?: readonly string[];
  connectionStatus: ConnectionStatus;
  tasksLoading: boolean;
  entryPoints: EntryPointInfo[];
  agents: readonly AgentInfo[];
  notices?: Record<string, Notice>;
  theme: Theme;
  onToggleTheme: () => void;
  onToggleSidebar: () => void;

  imageStore?: ControlledImageStore;
  draftImageUploads?: DraftImageUploads;
  serverDraftImages?: DraftImageList;
  createdByTid?: number;
  archived?: boolean;
  archiving?: boolean;
  onSetArchived?: () => void;
}

export function DraftSessionView({
  heicConversion,
  getHeicConversion,
  draftView,
  unresolvedProjectMessage,
  taskDriver,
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
  archived,
  archiving,
  onSetArchived,
}: DraftSessionViewProps) {
  const [settingsOpen, setSettingsOpen] = useState(false);
  const [blockedSendAttempt, setBlockedSendAttempt] = useState(0);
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
    disabled ||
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
      draftView.text.trim() || configurationDisabled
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

  const agentName = draftView.agent;
  const agent = agents.find((entry) => entry.name === agentName);
  const entryPoint = entryPoints.find(
    ({ name }) => name === draftView.entryPoint,
  );
  const allowedAgents =
    draftView.remoteTid !== null
      ? savedTypeAllowedAgents
      : entryPoint?.allowed_agents;
  const availableAgents = policyReady
    ? agents.filter(
        ({ name, driver }) =>
          (!draftView.usesStoppedSelection || driver === taskDriver) &&
          allowedAgents?.includes(name),
      )
    : [];
  const needsSavedAgent =
    draftView.remoteTid !== null && !agentName && !draftView.agentResolving;
  const agentPickerLabel = !policyReady
    ? agent?.display_name || agentName || "Loading agents…"
    : draftView.agentResolving
      ? `Default for ${draftView.entryPoint}`
      : needsSavedAgent
        ? "Choose an agent"
        : agentName && !availableAgents.some(({ name }) => name === agentName)
          ? `${agentName} (not allowed)`
          : !agentName && entryPoint?.agent_error
            ? "No default agent"
            : undefined;
  const agentError =
    policyReady && !draftView.agentResolving
      ? agentName
        ? allowedAgents && !allowedAgents.includes(agentName)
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
  const settingsDefaults = entryPoints.find(
    ({ name }) => name === settingsSelection.entryPoint,
  )?.settings_defaults?.[settingsSelection.agent ?? ""];
  const entryWriteError = settings?.errors.find(
    ({ field }) => field === "entry_point",
  );
  const agentWriteError = settings?.errors.find(
    ({ field }) => field === "agent",
  );
  const firstError = settings?.errors[0]?.message ?? settingsDefaults?.error;
  const hasSettingsError = firstError !== undefined;
  const settingsErrorVersion = settings?.settingsErrorVersion;
  useEffect(() => {
    if (firstError !== undefined) setSettingsOpen(true);
  }, [firstError, settingsErrorVersion]);
  const requestPrompts = useRef(settings?.requestPrompts);
  requestPrompts.current = settings?.requestPrompts;
  useEffect(() => {
    if (settingsOpen && settings?.remoteTid != null) requestPrompts.current?.();
  }, [
    settingsOpen,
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
  const submit = (text: string, images: readonly DraftImage[]) => {
    if (draftView.kind === "resolved") {
      if (hasSettingsError) {
        setSettingsOpen(true);
        setBlockedSendAttempt((attempt) => attempt + 1);
      }
      requestNotificationPermissionFromGesture();
      draftView.onSubmit(text, images);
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
          agent={settingsAgent}
          title={settings.title}
          createdByTid={createdByTid}
          overrides={settings.overrides}
          awaitingDraft={settings.remoteTid === null}
          prompts={settings.prompts}
          errors={settings.errors.filter(
            (error) => error !== entryWriteError && error !== agentWriteError,
          )}
          blockedSendAttempt={blockedSendAttempt}
          disabledReason={
            draftView.disabled
              ? "Task settings are unavailable while the draft is locked"
              : !draftView.metadataReady
                ? "Waiting for task settings to load"
                : undefined
          }
          overridesLocked={settings.settingsLocked}
          titleLocked={draftView.waiting}
          onTitleChange={settings.onTitleChange}
          onOverridesChange={settings.onOverridesChange}
        />
      ) : undefined,
    }),
    [
      settingsOpen,
      settings,
      settingsDefaults,
      settingsAgent,
      createdByTid,
      blockedSendAttempt,
      entryWriteError,
      agentWriteError,
      draftView.disabled,
      draftView.waiting,
      draftView.metadataReady,
    ],
  );

  return (
    <>
      <SystemBanner
        tid={draftView.remoteTid ?? undefined}
        title={
          unresolvedProjectMessage ??
          (hasDraftTitle(title) ? title : "New task")
        }
        createdByTid={
          settings && settingsDefaults && settingsAgent
            ? undefined
            : createdByTid
        }
        modified={
          hasDraftTitle(title) ||
          Object.keys(settings?.serverSettings.overrides ?? {}).length > 0
        }
        panel={bannerPanel}
        agentName={agentName}
        agentDisplayName={agent?.display_name ?? agent?.driver}
        agentDriver={agent?.driver}
        archived={archived}
        archiving={archiving}
        onSetArchived={onSetArchived}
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
          <SessionConfig
            entryPoints={entryPoints}
            selected={draftView.entryPoint}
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
              (availableAgents.length === 1 &&
                availableAgents[0]?.name === agentName)
            }
            unlistedSelection={agentPickerLabel}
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
            value={draftView.text}
            onChange={changeText}
            onSubmit={submit}
            submitDisabled={
              !draftView.submitReady || draftView.waiting === true
            }
            submitLabel={
              draftView.lifecycle === "submitting" || draftView.waiting === true
                ? "Submitting…"
                : undefined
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
            onInterrupt={() => {}}
            isProcessing={false}
            disabled={disabled}
            inputRef={inputRef}
            insertTextRef={insertTextRef}
            pasteTextRef={pasteTextRef}
            onEscape={focusPicker}
          />
        </div>
      </div>
    </>
  );
}

function getMessageSelection(): Selection | undefined {
  const selection = window.getSelection();
  if (!selection) return;
  const anchor =
    selection.anchorNode instanceof Element
      ? selection.anchorNode
      : selection.anchorNode?.parentElement;
  if (!anchor?.closest(".message-list, .file-viewer")) return;
  for (let i = 0; i < selection.rangeCount; i++) {
    if (!selection.getRangeAt(i).collapsed) return selection;
  }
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
