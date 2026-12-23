import { useModalOpen } from "../overlay";
import { memo } from "preact/compat";
import { computeGlobalAttention } from "./Sidebar";
import { useTaskIndex } from "../useTaskStore";
import { killSubtreePreview } from "../killPreview";
import {
  endResumeSlot,
  killArchiveSlot,
  pauseSlot,
  type BarPane,
  type TaskBarInputs,
} from "../taskBarSlots";
import type { ComponentChildren } from "preact";
import { useLayoutEffect, useRef, useState } from "preact/hooks";
import type { ConnectionStatus, ConnectionWait } from "../connection";
import type { CompactOperation } from "../protocol";
import type { KillScope } from "../generated/protocol";
import type { McpStatusSnapshot } from "../generated/protocol";
import type { McpControls } from "./McpServerList";
import type { SessionInfo, TaskState } from "../types";
import type { Theme } from "../useTheme";
import fileViewerIcon from "../icons/file-viewer.svg?raw";
import outlineIcon from "../icons/outline.svg?raw";
import hamburgerIcon from "../icons/hamburger.svg?raw";
import continueIcon from "../icons/continue.svg?raw";
import pauseIcon from "../icons/pause.svg?raw";
import endIcon from "../icons/session-end.svg?raw";
import killIcon from "../icons/session-kill.svg?raw";
import playIcon from "../icons/play.svg?raw";
import archiveIcon from "../icons/archive.svg?raw";
import chevronDownIcon from "../icons/chevron-down.svg?raw";
import { TaskId, TaskPanel } from "./TaskPanel";
import { KillControl } from "./KillMenu";
import { ThemeToggle } from "./ThemeToggle";
import { ConnectionWaitTitle } from "./ConnectionWaitStatus";
import { ensureIconStyles } from "./TaskTypeIcon";

function actionIcon(icon: string) {
  return (
    <span
      class="action-icon"
      aria-hidden="true"
      dangerouslySetInnerHTML={{ __html: icon }}
    />
  );
}

interface Props {
  isActive?: boolean;
  sessionInfo?: SessionInfo | null;
  model?: string | null;
  diskUsage?: TaskState["diskUsage"];
  diskCleanup?: TaskState["diskCleanup"];
  canRequestCleanup?: boolean;
  diskCleanupRefusal?: string;
  onRequestCleanup?: () => void;
  mcpStatus?: McpStatusSnapshot | null;
  mcpControls?: McpControls;
  agent_session_id?: TaskState["agent_session_id"];
  livePermissionMode?: string;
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
  contextUsage?: TaskState["contextUsage"];
  entryPoint?: string;
  createdAt?: number;
  lastActive?: number;
  connectionStatus: ConnectionStatus;
  /** Takes the title slot; set only while there is no task to name. */
  connectionWait?: ConnectionWait | null;
  tasksLoading: boolean;
  bar?: { inputs: TaskBarInputs; pane: BarPane };
  killScope?: string;
  compact?: CompactOperation;
  onCompact?: (instructions: string) => void;
  theme: Theme;
  onToggleTheme: () => void;
  onKill?: (scope: KillScope) => void;
  onPause?: () => void;
  onUnpause?: () => void;
  onCloseStdin?: () => void;
  taskType?: string;
  onToggleSidebar?: () => void;

  onSetArchived?: () => void;
  onResume?: () => void;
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
  model,
  diskUsage,
  diskCleanup,
  canRequestCleanup,
  diskCleanupRefusal,
  onRequestCleanup,
  mcpStatus,
  mcpControls,
  agent_session_id,
  livePermissionMode,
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
  contextUsage,
  entryPoint,
  createdAt,
  lastActive,
  connectionStatus,
  connectionWait,
  tasksLoading,
  bar,
  killScope,
  compact,
  onCompact,
  theme,
  onToggleTheme,
  onKill,
  onPause,
  onUnpause,
  onCloseStdin,
  taskType,
  onToggleSidebar,

  onSetArchived,
  onResume,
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
  const killIndex = useTaskIndex("kill");
  const preview =
    tid === undefined ? undefined : killSubtreePreview(tid, killIndex);
  const lifecycle = bar && endResumeSlot(bar.inputs, bar.pane);
  const pauseAction = bar && pauseSlot(bar.inputs, bar.pane);
  const secondaryAction =
    bar && killArchiveSlot(bar.inputs, bar.pane, preview?.total ?? 0);
  const { alive, paused, archived, archiving, endRequested, canKill } =
    bar?.inputs ?? {};

  const pause = pauseAction && (
    <button
      class="btn-banner-pause"
      onClick={pauseAction.kind === "unpause" ? onUnpause : onPause}
      aria-label="Pause"
      aria-pressed={pauseAction.kind === "unpause"}
      disabled={!pauseAction.enabled}
      title={
        pauseAction.kind === "unpause"
          ? "Paused — click to resume"
          : (pauseAction.reason ?? "Pause")
      }
    >
      {actionIcon(pauseAction.kind === "unpause" ? continueIcon : pauseIcon)}
    </button>
  );
  const archive = secondaryAction?.kind === "archive" && (
    <button
      class="btn-banner-archive"
      onClick={onSetArchived}
      aria-label={
        archiving
          ? archived
            ? "Archiving…"
            : "Unarchiving…"
          : archived
            ? "Unarchive"
            : "Archive"
      }
      aria-pressed={!!archived}
      disabled={!secondaryAction.enabled}
      title={
        secondaryAction.reason ??
        (archived
          ? "Unarchive task (Ctrl+Shift+A)"
          : "Archive task (Ctrl+Shift+A)")
      }
    >
      {actionIcon(archiveIcon)}
    </button>
  );
  const secondary = (mobile: boolean) =>
    !exportMode &&
    (tid !== undefined && secondaryAction?.kind === "kill" ? (
      <KillControl
        tid={tid}
        mobile={mobile}
        active={isActive}
        canKill={canKill === true}
        preview={preview!}
        killScope={killScope}
        onKill={onKill!}
        icon={actionIcon(killIcon)}
        fallbackFocusRef={panelToggleRef}
      />
    ) : (
      archive
    ));
  const desktopSecondary = secondary(false);
  const mobileSecondary = secondary(true);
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
      {model && <span class="banner-model">{model}</span>}
      {tid !== undefined && !panel?.draft && (
        <span class="task-bar-desktop">
          <TaskId tid={tid} />
        </span>
      )}
      {connectionWait ? (
        <ConnectionWaitTitle wait={connectionWait} />
      ) : onSetTitle && panel ? (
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
          <span class="task-bar-desktop">{trackedFileCount}</span>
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
          {pause && <span class="task-bar-desktop">{pause}</span>}
          {lifecycle &&
            (lifecycle.kind === "end" ? (
              <button
                class="btn-banner-end"
                onClick={onCloseStdin}
                aria-label={endRequested ? "End now" : "End"}
                aria-pressed={lifecycle.pressed}
                disabled={!lifecycle.enabled}
                title={
                  lifecycle.reason ??
                  (endRequested
                    ? "Ending when it finishes — click to end now (Ctrl+Shift+E)"
                    : "End session gracefully (Ctrl+Shift+E)")
                }
              >
                {actionIcon(endIcon)}
              </button>
            ) : (
              <button
                class="btn-banner-resume"
                onClick={onResume}
                aria-label="Resume"
                disabled={!lifecycle.enabled}
                title={lifecycle.reason ?? "Resume session"}
              >
                {actionIcon(playIcon)}
              </button>
            ))}
          {desktopSecondary && (
            <div class="task-bar-desktop">{desktopSecondary}</div>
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
          {actionIcon(chevronDownIcon)}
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
          model={model}
          diskUsage={diskUsage}
          diskCleanup={diskCleanup}
          canRequestCleanup={canRequestCleanup}
          diskCleanupRefusal={diskCleanupRefusal}
          onRequestCleanup={onRequestCleanup}
          mcpStatus={mcpStatus}
          mcpControls={mcpControls}
          agent_session_id={agent_session_id}
          livePermissionMode={livePermissionMode}
          taskType={taskType}
          entryPoint={entryPoint}
          cost={cost}
          contextUsage={contextUsage}
          createdAt={createdAt}
          lastActive={lastActive}
          mobileAction={
            (pause || mobileSecondary) && (
              <>
                {pause}
                {mobileSecondary}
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
