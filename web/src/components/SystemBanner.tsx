import { canKillTask, canResumeTask } from "../taskStatus";
import type { GlobalAttention } from "./Sidebar";
import type { ComponentChildren } from "preact";
import { useLayoutEffect, useRef, useState } from "preact/hooks";
import type { ConnectionStatus } from "../connection";
import type { SessionInfo } from "../types";
import type { Theme } from "../useTheme";
import filesIcon from "../icons/copy.svg?raw";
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
  draftPanel?: {
    open: boolean;
    onOpenChange: (open: boolean) => void;
    settings: ComponentChildren;
  };
  title?: string;
  titleSavePending?: boolean;
  onSetTitle?: (title: string, onResult: (success: boolean) => void) => void;
  agentName?: string;
  agentDisplayName?: string;
  agentDriver?: string;
  trackedFileCount?: number;
  onToggleFiles?: () => void;
  filesOpen?: boolean;
  cost?: number;
  entryPoint?: string;
  createdAt?: number;
  lastActive?: number;
  connectionStatus: ConnectionStatus;
  tasksLoading: boolean;
  stdinClosed?: boolean;
  alive?: boolean;
  canStop?: boolean;
  theme: Theme;
  onToggleTheme: () => void;
  onStop?: () => void;
  onCloseStdin?: () => void;
  taskType?: string;
  onToggleSidebar?: () => void;
  globalAttention?: GlobalAttention;
  archived?: boolean;
  archiving?: boolean;
  onSetArchived?: () => void;
  resumable?: boolean;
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

export function SystemBanner({
  isActive = true,
  sessionInfo,
  tid,
  createdByTid,
  modified,
  draftPanel,
  title,
  titleSavePending = false,
  onSetTitle,
  agentName,
  agentDisplayName,
  agentDriver,
  trackedFileCount = 0,
  onToggleFiles,
  filesOpen,
  cost,
  entryPoint,
  createdAt,
  lastActive,
  connectionStatus,
  tasksLoading,
  stdinClosed,
  alive,
  canStop,
  theme,
  onToggleTheme,
  onStop,
  onCloseStdin,
  taskType,
  onToggleSidebar,
  globalAttention,
  archived,
  archiving,
  onSetArchived,
  resumable,
  onResume,
  exportMode,
}: Props) {
  if (onToggleSidebar && globalAttention) ensureIconStyles();
  const [taskPanelOpen, setTaskPanelOpen] = useState(false);
  const panelOpen = draftPanel?.open ?? taskPanelOpen;
  const setPanelOpen = draftPanel?.onOpenChange ?? setTaskPanelOpen;
  const hasPanel = tid !== undefined || draftPanel !== undefined;
  const panelVisible = isActive && panelOpen;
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
    setPanelOpen(false);
    changeTitleDraft(null);
  };
  useLayoutEffect(() => {
    if (!isActive) closePanel();
  }, [isActive]);
  const panelRef = useRef<HTMLElement>(null);
  const panelToggleRef = useRef<HTMLButtonElement>(null);
  useLayoutEffect(() => {
    if (!panelVisible) return;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return;
      if (editingTitle) changeTitleDraft(null);
      else closePanel();
    };
    const onClick = (event: MouseEvent) => {
      const target = event.target as Element;
      if (
        !panelRef.current?.contains(target) &&
        !panelToggleRef.current?.contains(target) &&
        !titleButtonRef.current?.contains(target) &&
        // Dismissing a modal dialog, such as a rejected title edit, must
        // leave the panel as it was.
        !target.closest(".modal-overlay")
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
  }, [panelVisible, editingTitle]);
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
  const secondaryAction =
    !exportMode &&
    (alive
      ? canKillTask({ alive, canStop: canStop === true }) && (
          <button
            class="btn-banner-stop"
            onClick={onStop}
            title="Force-stop task execution"
          >
            Kill
          </button>
        )
      : onSetArchived && (
          <button
            class={`btn-banner-archive${archived ? " archived" : ""}`}
            onClick={onSetArchived}
            disabled={archiving}
            title={
              archiving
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
          class="task-bar-agent banner-agent"
          data-driver={agentDriver}
          title={connectionLabel ?? agentDisplayName}
        >
          {agentName}
        </span>
      )}
      {sessionInfo?.model && (
        <span class="banner-model">{sessionInfo.model}</span>
      )}
      {tid !== undefined && !draftPanel && (
        <span class="task-bar-desktop">
          <TaskId tid={tid} />
        </span>
      )}
      {onSetTitle ? (
        <button
          type="button"
          ref={titleButtonRef}
          class="task-bar-title"
          title={barTitle}
          aria-label={barTitle ? `Edit title: ${barTitle}` : "Edit title"}
          onClick={() => {
            setPanelOpen(true);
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
            dangerouslySetInnerHTML={{ __html: filesIcon }}
          />
          <span class="task-bar-desktop">Files {trackedFileCount}</span>
        </button>
      )}
      {exportMode ? (
        <span class="task-bar-exported">Exported</span>
      ) : (
        <>
          {alive && !stdinClosed && (
            <button
              class="btn-banner-end"
              onClick={onCloseStdin}
              title="End session gracefully (Ctrl+Shift+E)"
            >
              End
            </button>
          )}
          {canResumeTask({ alive: alive === true, resumable }) && onResume && (
            <button
              class="btn-banner-resume"
              onClick={onResume}
              title="Resume session"
            >
              Resume
            </button>
          )}
          {secondaryAction && (
            <span class="task-bar-desktop">{secondaryAction}</span>
          )}
        </>
      )}
      {hasPanel && (
        <button
          type="button"
          ref={panelToggleRef}
          class="task-bar-panel-toggle"
          aria-label="Task details"
          aria-expanded={panelVisible}
          data-modified={modified ? "" : undefined}
          onClick={() => {
            if (panelOpen) closePanel();
            else setPanelOpen(true);
          }}
        >
          ▾
        </button>
      )}
      {panelVisible && hasPanel && (
        <TaskPanel
          tid={tid}
          createdByTid={createdByTid}
          settings={draftPanel?.settings}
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
          sessionInfo={sessionInfo}
          taskType={taskType}
          entryPoint={entryPoint}
          cost={cost}
          createdAt={createdAt}
          lastActive={lastActive}
          mobileAction={
            secondaryAction && (
              <div class="task-panel-row">
                <span>{alive ? "Force stop" : "Task list"}</span>
                <div class="task-panel-title-control">
                  {secondaryAction}
                  <span class="task-settings-note">
                    {alive
                      ? "Kills the agent process (End finishes gracefully)"
                      : archived
                        ? "Show in the sidebar"
                        : "Hide from the sidebar"}
                  </span>
                </div>
              </div>
            )
          }
          onClose={closePanel}
        />
      )}
      <ThemeToggle theme={theme} onToggle={onToggleTheme} />
    </div>
  );
}
