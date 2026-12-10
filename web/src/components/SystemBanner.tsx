import { useModalOpen } from "../overlay";
import { memo } from "preact/compat";
import { computeGlobalAttention } from "./Sidebar";
import { useTaskIndex } from "../useTaskStore";
import { canKillTask, canResumeTask } from "../taskStatus";
import type { ComponentChildren } from "preact";
import { useLayoutEffect, useRef, useState } from "preact/hooks";
import type { ConnectionStatus } from "../connection";
import type { CompactOperation } from "../protocol";
import type { SessionInfo } from "../types";
import type { Theme } from "../useTheme";
import fileViewerIcon from "../icons/file-viewer.svg?raw";
import outlineIcon from "../icons/outline.svg?raw";
import hamburgerIcon from "../icons/hamburger.svg?raw";
import { TaskId, TaskPanel } from "./TaskPanel";
import { ThemeToggle } from "./ThemeToggle";
import { ensureIconStyles } from "./TaskTypeIcon";

interface Props {
  isActive?: boolean;
  sessionInfo?: SessionInfo | null;
  tid?: number;
  createdByTid?: number;
  modified?: boolean;
  panel?: {
    open: boolean;
    onOpenChange: (open: boolean) => void;
    settings?: ComponentChildren;
    settingsUnavailable?: string;
    showAgentPicker?: boolean;
    showTypePicker?: boolean;
    draft?: boolean;
  };
  title?: string;
  titleSavePending?: boolean;
  onSetTitle?: (title: string, onResult: (success: boolean) => void) => void;
  agentName?: string;
  agentDisplayName?: string;
  agentPool?: boolean;
  agentDriver?: string;
  trackedFileCount?: number;
  onToggleFiles?: () => void;
  filesOpen?: boolean;
  outlineOpen?: boolean;
  onToggleOutline?: () => void;
  cost?: number;
  entryPoint?: string;
  createdAt?: number;
  lastActive?: number;
  connectionStatus: ConnectionStatus;
  tasksLoading: boolean;
  ending?: boolean;
  endRequested?: boolean;
  alive?: boolean;
  canKill?: boolean;
  killScope?: string;
  compact?: CompactOperation;
  onCompact?: (instructions: string) => void;
  theme: Theme;
  onToggleTheme: () => void;
  onKill?: () => void;
  canPause?: boolean;
  paused?: boolean;
  pauseUnavailable?: string;
  onPause?: () => void;
  onUnpause?: () => void;
  onCloseStdin?: () => void;
  taskType?: string;
  onToggleSidebar?: () => void;

  archived?: boolean;
  archiving?: boolean;
  onSetArchived?: () => void;
  resumable?: boolean;
  onResume?: () => void;
  resumeDisabledReason?: string;
  exportMode?: boolean;
}

export function normalizeSessionStatus(status?: string | null): string | null {
  if (typeof status !== "string" || status.trim().length === 0) return null;
  return status;
}

export function isCompactingStatus(status: string): boolean {
  const lower = status.toLowerCase();
  if (lower === "compacting" || lower.includes("compacting")) return true;
  return lower.includes("compact") && !lower.includes("compacted");
}

export const SystemBanner = memo(function SystemBanner({
  isActive = true,
  sessionInfo,
  tid,
  createdByTid,
  modified,
  panel,
  title,
  titleSavePending = false,
  onSetTitle,
  agentName,
  agentDisplayName,
  agentPool,
  agentDriver,
  trackedFileCount = 0,
  onToggleFiles,
  filesOpen,
  outlineOpen,
  onToggleOutline,
  cost,
  entryPoint,
  createdAt,
  lastActive,
  connectionStatus,
  tasksLoading,
  ending,
  endRequested,
  alive,
  canKill,
  killScope,
  compact,
  onCompact,
  theme,
  onToggleTheme,
  onKill,
  canPause,
  paused,
  pauseUnavailable,
  onPause,
  onUnpause,
  onCloseStdin,
  taskType,
  onToggleSidebar,

  archived,
  archiving,
  onSetArchived,
  resumable,
  onResume,
  resumeDisabledReason,
  exportMode,
}: Props) {
  const attention = useTaskIndex("attention");
  const globalAttention = computeGlobalAttention(attention.values());
  if (onToggleSidebar && globalAttention) ensureIconStyles();
  const poolName = agentPool ? agentDisplayName || agentName : undefined;
  const poolMarker = "(pool, assigned at first message)";
  const poolAgentLabel = poolName ? `${poolName} ${poolMarker}` : undefined;
  const panelVisible = isActive && panel?.open;
  const panelToggleLabel = modified
    ? "Task details — custom settings"
    : "Task details";
  const [titleDraft, setTitleDraft] = useState<string | null>(null);
  const titleEditReceipt = useRef<{ edited: boolean } | null>(null);
  const changeTitleDraft = (draft: string | null) => {
    if (draft === null) titleEditReceipt.current = null;
    else if (titleEditReceipt.current) titleEditReceipt.current.edited = true;
    setTitleDraft(draft);
  };
  const editingTitle = titleDraft !== null;
  const titleInputRef = useRef<HTMLInputElement>(null);
  const titleButtonRef = useRef<HTMLButtonElement>(null);
  useLayoutEffect(() => {
    if (editingTitle) titleInputRef.current?.focus();
  }, [editingTitle]);
  const closePanel = () => {
    panel?.onOpenChange(false);
    changeTitleDraft(null);
  };
  useLayoutEffect(() => {
    if (!isActive) closePanel();
  }, [isActive]);
  const isModalOpen = useModalOpen();
  const panelRef = useRef<HTMLElement>(null);
  const panelToggleRef = useRef<HTMLButtonElement>(null);
  useLayoutEffect(() => {
    if (!panelVisible) return;
    const onKeyDown = (event: KeyboardEvent) => {
      // Inner editors stop Escape propagation while they have an uncommitted edit.
      if (event.key !== "Escape") return;
      if (editingTitle) changeTitleDraft(null);
      else closePanel();
    };
    const onClick = (event: MouseEvent) => {
      // While a modal is open, every click belongs to it.
      if (isModalOpen()) return;
      const target = event.target as Element;
      if (
        !panelRef.current?.contains(target) &&
        !panelToggleRef.current?.contains(target) &&
        !titleButtonRef.current?.contains(target)
      ) {
        closePanel();
      }
    };
    document.addEventListener("keydown", onKeyDown);
    document.addEventListener("click", onClick, true);
    return () => {
      document.removeEventListener("keydown", onKeyDown);
      document.removeEventListener("click", onClick, true);
    };
  }, [panelVisible, editingTitle, isModalOpen]);
  const connection = exportMode
    ? undefined
    : connectionStatus === "connected" && tasksLoading
      ? "loading"
      : connectionStatus;
  const connectionLabel =
    connection === "disconnected"
      ? "Disconnected"
      : connection === "connecting"
        ? "Connecting…"
        : connection === "loading"
          ? "Loading…"
          : undefined;
  const barTitle =
    connection === "connecting"
      ? connectionLabel
      : title ||
        (tid === undefined && connection === "disconnected"
          ? connectionLabel
          : undefined);
  const showKill = canKillTask({ canKill });
  const pauseAction = canPause && !paused && onPause && (
    <button
      class="btn"
      onClick={onPause}
      disabled={pauseUnavailable !== undefined}
      title={pauseUnavailable}
    >
      Pause
    </button>
  );
  const secondaryAction =
    !exportMode &&
    (showKill ? (
      <button class="btn-banner-stop" onClick={onKill} title={killScope}>
        Kill
      </button>
    ) : (
      !alive &&
      onSetArchived && (
        <button
          class={`btn-banner-archive${archived ? " archived" : ""}`}
          onClick={onSetArchived}
          disabled={paused || archiving}
          title={
            paused
              ? "Task is paused"
              : archiving
                ? "Archive operation in progress…"
                : archived
                  ? "Unarchive task (Ctrl+Shift+A)"
                  : "Archive task (Ctrl+Shift+A)"
          }
        >
          {archiving
            ? archived
              ? "Archiving…"
              : "Unarchiving…"
            : archived
              ? "Unarchive"
              : "Archive"}
        </button>
      )
    ));
  return (
    <div class="task-bar" data-connection={connection}>
      {onToggleSidebar && (
        <button
          class={`hamburger-btn${globalAttention ? ` has-${globalAttention}` : ""}`}
          onClick={onToggleSidebar}
          title={
            globalAttention === "question"
              ? "Toggle sidebar — sessions need an answer"
              : globalAttention === "attention"
                ? "Toggle sidebar — sessions need attention"
                : "Toggle sidebar"
          }
        >
          {globalAttention === "question" ? (
            <span class="task-type-icon task-type-icon-question asking" />
          ) : globalAttention === "attention" ? (
            <span class="task-type-icon task-type-icon-check alive" />
          ) : (
            <span
              class="action-icon"
              dangerouslySetInnerHTML={{ __html: hamburgerIcon }}
            />
          )}
        </button>
      )}
      {agentName && (
        <span
          class={`task-bar-agent banner-agent${poolName ? " task-bar-agent-pool" : ""}`}
          data-driver={agentDriver}
          title={poolAgentLabel ?? connectionLabel ?? agentDisplayName}
        >
          {poolName ? (
            <span class="task-bar-pool-content">
              <span class="task-bar-agent-name">{poolName}</span>{" "}
              <span class="task-bar-pool-marker">
                <span class="task-bar-pool-marker-full">{poolMarker}</span>
                <span class="task-bar-pool-marker-compact">
                  Pool · 1st message
                </span>
              </span>
            </span>
          ) : (
            agentName
          )}
        </span>
      )}
      {sessionInfo?.model && (
        <span class="banner-model">{sessionInfo.model}</span>
      )}
      {tid !== undefined && !panel?.draft && (
        <span class="task-bar-desktop">
          <TaskId tid={tid} />
        </span>
      )}
      {onSetTitle && panel ? (
        <button
          type="button"
          ref={titleButtonRef}
          class="task-bar-title"
          title={barTitle}
          aria-label={barTitle ? `Edit title: ${barTitle}` : "Edit title"}
          onClick={() => {
            panel.onOpenChange(true);
            setTitleDraft((draft) => draft ?? title ?? "");
            titleInputRef.current?.focus();
          }}
        >
          {barTitle || "Edit title"}
        </button>
      ) : (
        <span class="task-bar-title" title={barTitle}>
          {barTitle}
        </span>
      )}
      {connection === "loading" && (
        <span
          class="task-bar-loading"
          role="status"
          aria-label="Loading task list"
          title="Loading task list"
        >
          <span>{connectionLabel}</span>
        </span>
      )}
      {trackedFileCount > 0 && (
        <button
          type="button"
          class="task-bar-files"
          onClick={onToggleFiles}
          aria-label={`Files ${trackedFileCount}`}
          aria-pressed={filesOpen}
        >
          <span
            class="action-icon"
            aria-hidden="true"
            dangerouslySetInnerHTML={{ __html: fileViewerIcon }}
          />
          <span class="task-bar-desktop">Files {trackedFileCount}</span>
        </button>
      )}
      {tid !== undefined && onToggleOutline && (
        <button
          type="button"
          class="task-bar-outline"
          onClick={onToggleOutline}
          aria-label="Conversation overview"
          aria-pressed={outlineOpen}
          title="Conversation overview (Ctrl+Shift+L)"
        >
          <span
            class="action-icon"
            aria-hidden="true"
            dangerouslySetInnerHTML={{ __html: outlineIcon }}
          />
        </button>
      )}
      {exportMode ? (
        <span class="task-bar-exported">Exported</span>
      ) : (
        <>
          {paused && (
            <>
              <span class="task-bar-end-requested" role="status">
                Paused
              </span>
              {onUnpause && (
                <button class="btn-banner-resume" onClick={onUnpause}>
                  Resume
                </button>
              )}
            </>
          )}
          {!paused && alive && endRequested && !ending && (
            <span class="task-bar-end-requested" role="status">
              Ending when it finishes…
            </span>
          )}
          {!paused && alive && !ending && onCloseStdin && (
            <button
              class="btn-banner-end"
              onClick={onCloseStdin}
              title={
                endRequested
                  ? "End the session now, without waiting (Ctrl+Shift+E)"
                  : "End session gracefully (Ctrl+Shift+E)"
              }
            >
              {endRequested ? "End now" : "End"}
            </button>
          )}
          {!paused &&
            canResumeTask({ alive: alive === true, resumable }) &&
            (onResume || resumeDisabledReason !== undefined) && (
              <button
                class="btn-banner-resume"
                onClick={onResume}
                disabled={resumeDisabledReason !== undefined}
                title={resumeDisabledReason ?? "Resume session"}
              >
                Resume
              </button>
            )}
          {(pauseAction || secondaryAction) && (
            <span class="task-bar-desktop">
              {pauseAction}
              {secondaryAction}
            </span>
          )}
        </>
      )}
      {panel && (
        <button
          type="button"
          ref={panelToggleRef}
          class="task-bar-panel-toggle"
          aria-label={panelToggleLabel}
          title={panelToggleLabel}
          aria-expanded={panelVisible}
          data-modified={modified ? "" : undefined}
          onClick={() => {
            if (panel.open) closePanel();
            else panel.onOpenChange(true);
          }}
        >
          ▾
        </button>
      )}
      {panelVisible && (
        <TaskPanel
          tid={tid}
          createdByTid={createdByTid}
          settings={panel.settings}
          settingsUnavailable={panel.settingsUnavailable}
          showAgentPicker={panel.showAgentPicker}
          showTypePicker={panel.showTypePicker}
          panelRef={panelRef}
          title={title ?? ""}
          titleDraft={titleDraft}
          titleSavePending={titleSavePending}
          onTitleDraftChange={changeTitleDraft}
          titleInputRef={titleInputRef}
          onSetTitle={
            onSetTitle &&
            ((value) => {
              if (titleSavePending || titleEditReceipt.current) return;
              const save = { edited: false };
              titleEditReceipt.current = save;
              onSetTitle(value, (success) => {
                if (titleEditReceipt.current !== save) return;
                titleEditReceipt.current = null;
                if (success && !save.edited) changeTitleDraft(null);
              });
            })
          }
          agentName={agentName}
          agentDisplayName={agentDisplayName}
          poolAgentLabel={poolAgentLabel}
          sessionInfo={sessionInfo}
          taskType={taskType}
          entryPoint={entryPoint}
          cost={cost}
          createdAt={createdAt}
          lastActive={lastActive}
          mobileAction={
            (pauseAction || secondaryAction) && (
              <>
                {pauseAction}
                {secondaryAction}
                {paused && showKill && secondaryAction && (
                  <span class="task-settings-note">
                    Kills the agent process
                  </span>
                )}
              </>
            )
          }
          alive={alive}
          paused={paused}
          compact={compact}
          onCompact={onCompact}
          onClose={closePanel}
        />
      )}
      <ThemeToggle theme={theme} onToggle={onToggleTheme} />
    </div>
  );
});
