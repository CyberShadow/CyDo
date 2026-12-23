import {
  SettingsDialog,
  type SettingsFileEdit,
} from "./components/SettingsDialog";
import settingsIcon from "./icons/settings.svg?raw";
import type { KillScope } from "./generated/protocol";
import { serverEndpoints } from "./serverEndpoints";
import { createDraftImageUploads } from "./draftImageUploads";
import { uploadDraftImage } from "./draftImages";
import type { ComponentChildren, ComponentProps } from "preact";
import { memo } from "preact/compat";
import {
  attentionTids,
  admits,
  draftBannerMetadata,
  lineageLookup,
  paneIdentity,
  taskTitle,
} from "./taskProjections";
import { projectSidebarTasks } from "./sidebarLayout";
import {
  TaskStoreContext,
  useTaskIndex,
  useTaskProjection,
  useTidProjection,
} from "./useTaskStore";
import { BROWSE_ONLY_REASON } from "./browseOnly";
import { Modal, OverlayProvider } from "./overlay";
import { TaskRoutesContext } from "./components/TaskLink";
import { ResourceTaskNotice } from "./components/ResourceTaskNotice";
import { AccountMenu } from "./components/AccountMenu";
import { ThemeToggle } from "./components/ThemeToggle";
import {
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "preact/hooks";
import { Router, Route } from "preact-iso";
import {
  useDraftComposer,
  useTaskManager,
  type DraftComposer,
  type TaskManager,
} from "./useSessionManager";
import {
  parseTaskId,
  withQuestionEvent,
  type TaskRouteFields,
} from "./routing";
import type { QuestionEventRef } from "./generated/protocol";
import { startNotificationWorkers } from "./notifications/start";
import { NotificationEffects } from "./useNotifications";
import { workspaceRouteSegments } from "./generated/protocol";
import { useToast } from "./useToast";
import { useErrorCapture } from "./useErrorOverlay";
import { useOutlinePane } from "./useOutlinePane";
import { useTheme, ThemeContext } from "./useTheme";
import { DevModeContext } from "./devMode";
import { Sidebar, flatTaskOrder } from "./components/Sidebar";
import {
  AgentUsageContext,
  SidebarAccountUsage,
} from "./components/SidebarAccountUsage";
import {
  DraftSessionView,
  SessionLoading,
  SessionView,
} from "./components/SessionView";
import {
  PaneContext,
  useMountedPanes,
  type PaneRetention,
} from "./mountedPanes";
import { SystemBanner } from "./components/SystemBanner";
import { WelcomePage } from "./components/WelcomePage";
import { RefreshWorkspacesButton } from "./components/RefreshWorkspacesButton";
import { SearchPopup } from "./components/SearchPopup";
import { ErrorBoundary } from "./components/ErrorBoundary";
import { Toast } from "./components/Toast";
import { LogoBanner } from "./components/LogoBanner";
import { NoticeBar } from "./components/NoticeBar";
import { ConnectionWaitStatus } from "./components/ConnectionWaitStatus";
import { isPlainLeftClick } from "./utils";
import { subtaskResultParent } from "./subtaskResultParent";
import {
  createControlledImageStore,
  resetControlledImageStore,
} from "./controlledImageStore";
import "./e2e";

function DraftSessionHost({
  composer,
  ...props
}: Omit<Parameters<typeof DraftSessionView>[0], "draftView"> & {
  composer: DraftComposer;
}) {
  const draftView = useDraftComposer(composer);
  return draftView && <DraftSessionView {...props} draftView={draftView} />;
}

function shortProjectName(projectName: string): string {
  const slash = projectName.lastIndexOf("/");
  return slash === -1 ? projectName : projectName.slice(slash + 1);
}

const FreezeWhile = memo(
  ({ children }: { frozen: boolean; children: ComponentChildren }) => (
    <>{children}</>
  ),
  (_previous, next) => next.frozen,
);

const DocumentTitleSync = memo(function DocumentTitleSync({
  activeTaskId,
  activeProject,
  activeProjectPath,
}: {
  activeTaskId: string | null;
  activeProject: string | null;
  activeProjectPath: string | null;
}) {
  const title = useTidProjection(parseTaskId(activeTaskId), taskTitle);
  const attention = useTaskIndex("attention");
  const count = useMemo(() => {
    let count = 0;
    for (const task of attention.values()) {
      if (
        task.needsAttention &&
        (activeProjectPath
          ? task.projectPath === activeProjectPath
          : task.tid !== null)
      )
        count++;
    }
    return count;
  }, [attention, activeProjectPath]);

  useEffect(() => {
    const prefix = count > 0 ? `(${count}) ` : "";
    const scopedTitle =
      title ||
      (activeTaskId === null && activeProject
        ? shortProjectName(activeProject)
        : null);
    document.title = scopedTitle
      ? `${prefix}${scopedTitle} — CyDo`
      : `${prefix}CyDo`;
    if ("setAppBadge" in navigator) {
      // App badge is optional and may be blocked by browser/OS policy.
      void navigator.setAppBadge(count).catch(() => {});
    }
  }, [title, activeTaskId, activeProject, count]);
  return null;
});

type TaskPaneProps = Omit<
  Extract<ComponentProps<typeof SessionView>, { exportMode?: false }>,
  "createdByTid" | "settingsAgent" | "agentDisplayName" | "subtaskEnd"
> & {
  tasksLoaded: boolean;
  retention: PaneRetention;
  loadingRemount: boolean;
  onFinishRemount: (uuid: string) => void;
  taskTypeInfo: TaskManager["taskTypeInfo"];
  settingsAgents: NonNullable<
    ComponentProps<typeof SessionView>["settingsAgents"]
  >;
};

const TaskPane = memo(function TaskPane({
  tasksLoaded,
  retention,
  loadingRemount,
  onFinishRemount,
  taskTypeInfo,
  ...props
}: TaskPaneProps) {
  const { uuid, settingsAgents } = props;
  const pane = useMemo(
    () => ({
      reportScroll: (up: boolean) => {
        retention.setScrolledUp(uuid, up);
      },
      hold: () => retention.hold(uuid),
    }),
    [retention, uuid],
  );
  useLayoutEffect(
    () => () => {
      retention.forget(uuid);
    },
    [retention, uuid],
  );
  const loadingRef = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    if (!loadingRemount) return;
    let timer: ReturnType<typeof setTimeout>;
    const observer = new ResizeObserver(() => {
      // The first layout of the placeholder precedes its paint, even if
      // navigation committed inside this frame's animation callbacks.
      observer.disconnect();
      timer = setTimeout(() => {
        onFinishRemount(uuid);
      }, 0);
    });
    observer.observe(loadingRef.current!);
    return () => {
      observer.disconnect();
      clearTimeout(timer);
    };
  }, [loadingRemount, onFinishRemount, uuid]);
  const identity = useTaskProjection(uuid, paneIdentity);
  const lineage = useTaskIndex("lineage");
  const result = lineage.get(uuid);
  const parentTid = useMemo(() => {
    if (
      !tasksLoaded ||
      !result ||
      result.tid === null ||
      (result.status !== "completed" && result.status !== "failed")
    )
      return undefined;

    const { byTid, predecessors } = lineageLookup(lineage);
    return subtaskResultParent(
      { ...result, tid: result.tid },
      predecessors,
      (tid) => byTid.get(tid),
    );
  }, [lineage, result, tasksLoaded]);
  const failed = result?.status === "failed";
  const subtaskEnd = useMemo(
    () => (parentTid === undefined ? undefined : { parentTid, failed }),
    [parentTid, failed],
  );
  if (!identity) return null;
  const savedType = taskTypeInfo(identity);
  const agent = settingsAgents.find(({ name }) => name === identity.agentName);
  return (
    <div
      data-tid={identity.tid}
      style={{ display: props.isActive ? "contents" : "none" }}
    >
      {loadingRemount ? (
        <div class="session-body" ref={loadingRef}>
          <SessionLoading />
        </div>
      ) : (
        <PaneContext.Provider value={pane}>
          <SessionView
            {...props}
            createdByTid={identity.creatorTid}
            settingsAgent={agent}
            settingsAllowedAgents={savedType?.allowed_agents}
            settingsRetainedAgents={savedType?.retained_agents}
            agentDisplayName={agent?.display_name ?? agent?.driver}
            subtaskEnd={subtaskEnd}
          />
        </PaneContext.Provider>
      )}
    </div>
  );
});

type PaneIndex = ReturnType<typeof useTaskIndex<"panes">>;
type PaneEntry = NonNullable<ReturnType<PaneIndex["get"]>>;

function TaskPaneHost({
  panes,
  activeTaskId,
  browserTaskId,
  retainHistory,
  isCatalogTaskConfirmed,
  draftTid,
  ui,
  retention,
  renderPane,
}: {
  panes: PaneIndex;
  activeTaskId: string | null;
  browserTaskId: string | null;
  retainHistory: TaskManager["retainHistory"];
  isCatalogTaskConfirmed: TaskManager["isCatalogTaskConfirmed"];
  draftTid: number | null;
  ui: TaskManager["ui"];
  retention: PaneRetention;
  renderPane: (
    pane: PaneEntry,
    isActive: boolean,
    loadingRemount: boolean,
    finishRemount: (uuid: string) => void,
  ) => ComponentChildren;
}) {
  const isEligible = (uuid: string) => {
    const pane = panes.get(uuid);
    return (
      pane !== undefined &&
      pane.tid !== null &&
      isCatalogTaskConfirmed(pane.tid) &&
      !pane.resourceMissing &&
      (draftTid === null || pane.tid !== draftTid) &&
      !pane.pendingEmpty &&
      (pane.everLoaded ||
        pane.historyLoaded ||
        String(pane.tid) === activeTaskId ||
        String(pane.tid) === browserTaskId)
    );
  };
  let activeUuid: string | null = null;
  let browserUuid: string | null = null;
  for (const pane of panes.values()) {
    if (!isEligible(pane.uuid)) continue;
    if (String(pane.tid) === activeTaskId) activeUuid = pane.uuid;
    else if (String(pane.tid) === browserTaskId) browserUuid = pane.uuid;
  }
  const { mountedSet, evicted, finishRemount } = useMountedPanes(
    activeUuid,
    browserUuid,
    isEligible,
    ui,
    retention,
  );
  useLayoutEffect(() => {
    const tids = new Set<number>();
    for (const uuid of mountedSet) {
      const pane = panes.get(uuid);
      if (pane?.tid != null && isEligible(uuid)) tids.add(pane.tid);
    }
    for (const id of [activeTaskId, browserTaskId]) {
      const tid = parseTaskId(id);
      if (tid !== null) tids.add(tid);
    }
    retainHistory(tids);
  }, [panes, mountedSet, activeTaskId, browserTaskId, draftTid, retainHistory]);
  return (
    <>
      {Array.from(panes.values(), (pane) => {
        const isActive = pane.uuid === activeUuid || pane.uuid === browserUuid;
        return isEligible(pane.uuid) && (isActive || mountedSet.has(pane.uuid))
          ? renderPane(pane, isActive, evicted.has(pane.uuid), finishRemount)
          : null;
      })}
    </>
  );
}

function AppContent() {
  const [controlledImageStore] = useState(createControlledImageStore);
  const [draftImageUploads] = useState(() =>
    createDraftImageUploads(uploadDraftImage),
  );
  const { toasts, addToast, dismissToast, clearToasts } = useToast();
  const [settingsOpen, setSettingsOpen] = useState(false);
  const [settingsAgent, setSettingsAgent] = useState<string>();
  const settingsRetargetAttempt = useRef<{
    tid: number;
    agent: string;
    id: string;
  } | null>(null);
  const [settingsFile, setSettingsFile] = useState<string>();
  const [settingsEdit, setSettingsEdit] = useState<SettingsFileEdit>();
  const manager = useTaskManager(
    addToast,
    controlledImageStore,
    draftImageUploads,
    settingsOpen,
  );
  const {
    store,
    paneRetention,
    activeTaskId,
    automaticSelection,
    getActiveTaskId,
    setActiveTaskId,
    retainHistory,
    connected,
    connectionStatus,
    connectionWait,
    signedOut,
    tasksLoaded,
    loadingOtherTasks,
    canActivateSuggestion,
    send,
    interrupt,
    kill,
    setPaused,
    checkConditionWait,
    closeStdin,
    resume,
    promote,
    fork,
    undo,
    undoPreview,
    expandHistory,
    loadMoreHistory,
    loadAllHistory,
    locateQuestionEvent,
    questionEventLocation,
    questionEventSearch,
    consumeQuestionEvent,
    unsendMessage,
    sendNow,
    pendingSendNow,
    recallOutboxItem,
    backgroundToolCall,
    compactTask,
    approveRetry,
    undoConfirm,
    undoDismiss,
    dismissAttention,
    ordinaryDraftStore,
    readInputDraft,
    pendingTitleSaves,
    taskSettings,
    taskPrompts,
    requestTaskSettings,
    requestDiskUsage,
    requestDiskCleanup,
    requestMcpStatus,
    mcpReconnect,
    mcpToggle,
    onExistingOverridesChange,
    onExistingAgentChange,
    onExistingTaskTypeChange,
    setTaskTitle,
    setArchived,
    saveDraft,
    editAskUserDraft,
    saveAskUserDraft,
    sendAgentDialogResponse,
    sendAgentDialogCancelTimeout,
    sendAskUserResponse,
    editPermissionDraft,
    savePermissionDraft,
    editAgentDialogDraft,
    saveAgentDialogDraft,
    sendPermissionPromptResponse,
    sendPermissionPromptCancelTimeout,
    editMessage,
    editRawEvent,
    draftRoute,
    draftComposer,
    showNewTask,
    hasNewTaskRow,
    projectBrowseOnly,
    importWorkspaceLinks,
    routeProjectNotFound,
    workspaces,
    entryPoints,
    typeInfo,
    taskTypesFor,
    taskTypeInfo,
    agents,
    activeWorkspace,
    activeProject,
    notices,
    localNotices,
    agentUsage,
    serverError,
    dismissServerError,
    devMode,
    authEnabled,
    ui,
    customCss,
    heicConversion,
    getHeicConversion,
    navigateHome,
    navigateToProject,
    navigateToNewTask,
    getProjectHref,
    getTaskHref,
    getByTid,
    refreshWorkspaces,
    scanState,
  } = manager;
  useLayoutEffect(() => {
    if (customCss === undefined) return;
    const style = document.createElement("style");
    style.textContent = customCss;
    const head = document.head;
    head.append(style);
    const observer = new MutationObserver(() => {
      if (head.lastElementChild !== style) head.append(style);
    });
    observer.observe(head, { childList: true });
    return () => {
      observer.disconnect();
      style.remove();
    };
  }, [customCss]);

  const taskRoutes = useMemo(
    () => ({
      getTaskHref,
      getTaskEventHref: (
        id: string,
        task: TaskRouteFields | undefined,
        event: QuestionEventRef,
      ) => withQuestionEvent(getTaskHref(id, task), event),
      taskTypes: typeInfo,
      taskTypesFor,
    }),
    [getTaskHref, typeInfo, taskTypesFor],
  );
  const browserTaskId = getActiveTaskId();
  const tasksLoading = connected && !tasksLoaded;
  const panes = useTaskIndex("panes", store);
  const previousConnectedRef = useRef(connected);
  useLayoutEffect(() => {
    const wasConnected = previousConnectedRef.current;
    previousConnectedRef.current = connected;
    if (wasConnected && !connected) {
      resetControlledImageStore(controlledImageStore);
    }
  }, [connected, controlledImageStore]);
  useEffect(() => {
    if (!window.__cydoE2e) return;
    window.__cydoE2e.fork = fork;
    window.__cydoE2e.undo = undo;
    return () => {
      delete window.__cydoE2e?.fork;
      delete window.__cydoE2e?.undo;
    };
  }, [fork, undo]);
  const protocolMismatchNotice = localNotices.protocol_mismatch;
  const mergedNotices = useMemo(
    () => ({ ...notices, ...localNotices }),
    [notices, localNotices],
  );
  const connectionOverlay = (
    <div class="connection-overlay">
      {signedOut ? (
        <main class="signed-out-screen">
          <LogoBanner />
          <h1>Your session has ended.</h1>
          <a
            class="btn"
            href={`${serverEndpoints.authLogin}?next=${encodeURIComponent(location.pathname + location.search)}`}
            onClick={(event) => {
              // Let the browser reach the server-rendered login page.
              if (isPlainLeftClick(event)) event.stopPropagation();
            }}
          >
            Log in
          </a>
        </main>
      ) : protocolMismatchNotice ? (
        <NoticeBar notices={{ protocol_mismatch: protocolMismatchNotice }} />
      ) : (
        <ConnectionWaitStatus wait={connectionWait} />
      )}
    </div>
  );

  const { theme, toggleTheme } = useTheme();
  useErrorCapture(addToast);

  const [showSearch, setShowSearch] = useState(false);
  const [sidebarOpen, setSidebarOpen] = useState(false);

  const toggleSidebar = useCallback(() => {
    setSidebarOpen((v) => !v);
  }, []);

  const accountUsageSlot = useMemo(
    () => <SidebarAccountUsage activeTaskId={activeTaskId} ui={ui} />,
    [activeTaskId, ui],
  );
  const activeTid = parseTaskId(activeTaskId);
  const active =
    (activeTid === null
      ? undefined
      : Array.from(panes.values()).find((pane) => pane.tid === activeTid)) ??
    null;
  const activeTaskPaneRenderable =
    active !== null &&
    active.tid !== null &&
    manager.isCatalogTaskConfirmed(active.tid) &&
    !active.resourceMissing &&
    !active.pendingEmpty &&
    !(draftRoute?.kind === "resolved" && draftRoute.remoteTid === active.tid);

  const { outlineOpen, closeOutline, toggleOutline } = useOutlinePane(
    activeTaskPaneRenderable && active.tid !== null,
  );

  const draftTid =
    draftRoute?.kind === "resolved" ? draftRoute.remoteTid : null;
  const draftTask = useTidProjection(draftTid, draftBannerMetadata, store);
  const draftType = draftTask && taskTypeInfo(draftTask);
  const handleDraftKill = useCallback(
    (scope: KillScope) => {
      if (draftTid === null) return;
      const task = store.getByTid(draftTid);
      if (task) kill(task.uuid, scope);
    },
    [draftTid, store, kill],
  );
  const handleDraftArchive = useCallback(() => {
    if (draftTid === null) return;
    const task = store.getByTid(draftTid);
    if (task && admits(task, "archive")) {
      setArchived(draftTid, !task.archived);
    }
  }, [draftTid, store, setArchived]);

  // Resolve active project path for attention scoping
  const activeProjectPath = useMemo(() => {
    if (!activeProject || activeWorkspace === null) return null;
    const ws = workspaces.find((w) => w.name === activeWorkspace);
    return ws?.projects.find((p) => p.name === activeProject)?.path ?? null;
  }, [activeProject, activeWorkspace, workspaces]);

  const searchScopeContext = useMemo(() => {
    if (activeWorkspace === null) return null;
    const ws = workspaces.find((w) => w.name === activeWorkspace);
    return {
      workspace: activeWorkspace,
      projectPath: activeProjectPath,
      workspaceProjectPaths: ws?.projects.map((p) => p.path) ?? [],
    };
  }, [activeWorkspace, activeProjectPath, workspaces]);

  const handleSearchClose = useCallback(() => {
    setShowSearch(false);
  }, []);

  // Ctrl+K: open search popup
  useLayoutEffect(() => {
    if (!connected) {
      setShowSearch(false);
      return;
    }

    const handler = (e: KeyboardEvent) => {
      if ((e.ctrlKey || e.metaKey) && e.key === "k") {
        e.preventDefault();
        if (showSearch) handleSearchClose();
        else setShowSearch(true);
      }
    };
    document.addEventListener("keydown", handler);
    return () => {
      document.removeEventListener("keydown", handler);
    };
  }, [connected, handleSearchClose, showSearch]);

  const handleSearchSelect = useCallback(
    (tid: number) => {
      setActiveTaskId(String(tid));
    },
    [setActiveTaskId],
  );

  const searchPopup = showSearch && (
    <SearchPopup
      readInputDraft={readInputDraft}
      scopeContext={searchScopeContext}
      tasksLoaded={tasksLoaded}
      onSelect={handleSearchSelect}
      onClose={handleSearchClose}
      getTaskHref={getTaskHref}
    />
  );

  const home = activeWorkspace === null && activeTaskId === null;

  useLayoutEffect(() => {
    const handler = (e: KeyboardEvent) => {
      if (
        !(e.ctrlKey || e.metaKey) ||
        !e.shiftKey ||
        (e.key !== "A" && e.key !== "E")
      )
        return;
      if (activeTid === null) return;
      const task = store.getByTid(activeTid);
      if (!task) return;
      if (e.key === "E") {
        if (
          task.ending ||
          (!task.alive &&
            task.status !== "sleeping" &&
            task.resourceKind === undefined) ||
          !admits(task, "stop")
        )
          return;
        e.preventDefault();
        closeStdin(task.uuid);
      } else if (admits(task, "archive")) {
        e.preventDefault();
        setArchived(activeTid, !task.archived);
      }
    };
    document.addEventListener("keydown", handler);
    return () => {
      document.removeEventListener("keydown", handler);
    };
  }, [activeTid, closeStdin, setArchived, store]);

  // Alt+Up / Alt+Down: navigate between sidebar sessions (including New Task)
  // Alt+Shift+Up / Alt+Shift+Down: jump to next/prev session with attention
  // Ctrl+Shift+H: go to home page
  // Ctrl+Shift+O: new task
  useLayoutEffect(() => {
    const handler = (e: KeyboardEvent) => {
      if (home) return;
      if ((e.ctrlKey || e.metaKey) && e.shiftKey && e.key === "H") {
        e.preventDefault();
        navigateHome();
        return;
      }
      if ((e.ctrlKey || e.metaKey) && e.shiftKey && e.key === "O") {
        e.preventDefault();
        navigateToNewTask();
        return;
      }
      if (!e.altKey || (e.key !== "ArrowUp" && e.key !== "ArrowDown")) return;
      const visual: (string | null)[] = flatTaskOrder(
        projectSidebarTasks(
          store.index("sidebar"),
          activeWorkspace,
          activeProjectPath,
        ),
        ui.sidebar,
      );
      const withNewTask = hasNewTaskRow();
      if (withNewTask) {
        if (ui.sidebar?.order === "newest_first") visual.unshift(null);
        else visual.push(null);
      }
      if (visual.length === 0) return;
      const idx = visual.indexOf(activeTaskId);
      const len = visual.length;
      const dir = e.key === "ArrowUp" ? -1 : 1;
      const start = !withNewTask && idx === -1 && dir < 0 ? len : idx;
      if (e.shiftKey) {
        // Jump to next/prev task with attention, wrapping around.
        const attention = attentionTids(store.index("attention").values());
        let next: string | undefined;
        const attentionStart = withNewTask && idx === -1 ? 0 : start;
        for (let i = 1; i <= len; i++) {
          const candidate = visual[(attentionStart + dir * i + len) % len];
          if (candidate != null && attention.has(Number(candidate))) {
            next = candidate;
            break;
          }
        }
        if (next === undefined) return;
        setActiveTaskId(next);
      } else {
        const next = visual[(start + dir + len) % len] ?? null;
        if (next !== null) {
          setActiveTaskId(next);
        } else {
          navigateToNewTask();
        }
      }
      e.preventDefault();
    };
    document.addEventListener("keydown", handler);
    return () => {
      document.removeEventListener("keydown", handler);
    };
  }, [
    ui.sidebar,
    activeTaskId,
    setActiveTaskId,
    store,
    activeWorkspace,
    activeProjectPath,
    navigateToNewTask,
    navigateHome,
    hasNewTaskRow,
    home,
  ]);

  const handleCloseSidebar = useCallback(() => {
    setSidebarOpen(false);
  }, []);

  const handleOpenSearch = useCallback(() => {
    setShowSearch(true);
  }, []);

  const handleSidebarArchive = useCallback(
    (tid: number) => {
      const task = getByTid(tid);
      if (task && admits(task, "archive")) {
        setArchived(tid, !task.archived);
      }
    },
    [getByTid, setArchived],
  );

  const handleSidebarSelect = useCallback(() => {
    setSidebarOpen(false);
  }, []);

  const handleSidebarNewTask = useCallback(() => {
    setSidebarOpen(false);
  }, []);

  const routeProjectDiscoveryFailed =
    routeProjectNotFound &&
    workspaces.find((ws) => ws.name === routeProjectNotFound.workspace)
      ?.discovery === "failed";

  const browseOnlyPlaceholder = active?.browseOnly || projectBrowseOnly;

  const placeholderContent = active?.resourceMissing ? (
    <ResourceTaskNotice task={active} missing />
  ) : activeTaskId?.startsWith("archive") ? (
    <span class="archive-placeholder">Archived tasks</span>
  ) : activeTaskId === "import" ? (
    <div class="import-placeholder">
      <span class="archive-placeholder">Importable sessions</span>
      <RefreshWorkspacesButton
        onClick={refreshWorkspaces}
        scanState={scanState}
        label="Rescan for importable sessions"
      />
    </div>
  ) : tasksLoaded && activeTaskId !== null && active === null ? (
    <>
      <span>Task {activeTaskId} not found</span>
      <a href="/">Go to home</a>
    </>
  ) : routeProjectNotFound ? (
    <>
      <span>
        {routeProjectDiscoveryFailed
          ? `Project discovery failed for workspace ${routeProjectNotFound.workspace}`
          : `Project ${routeProjectNotFound.projectName} not found in workspace ${routeProjectNotFound.workspace}`}
      </span>
      <a href="/">Go to home</a>
    </>
  ) : (
    <span>{browseOnlyPlaceholder ? BROWSE_ONLY_REASON : "Loading task…"}</span>
  );

  const unresolvedProjectMessage =
    draftRoute?.kind === "unresolved" &&
    workspaces.find((ws) => ws.name === activeWorkspace)?.discovery ===
      "pending"
      ? "Scanning projects…"
      : undefined;

  const projectHref =
    activeWorkspace !== null && activeProject
      ? getProjectHref(activeWorkspace, activeProject)
      : undefined;

  const placeholderBar = (
    <SystemBanner
      connectionStatus={connectionStatus}
      // Behind the signed-out and mismatch screens nothing is being waited for.
      connectionWait={
        signedOut || protocolMismatchNotice ? null : connectionWait
      }
      tasksLoading={!tasksLoaded}
      theme={theme}
      onToggleTheme={toggleTheme}
      onToggleSidebar={toggleSidebar}
    />
  );

  return (
    <TaskStoreContext.Provider value={store}>
      <NotificationEffects
        activeTaskId={activeTaskId}
        signedOut={signedOut}
        onDismiss={dismissAttention}
        startWorkers={startNotificationWorkers}
      />
      <DocumentTitleSync
        activeTaskId={activeTaskId}
        activeProject={activeProject}
        activeProjectPath={activeProjectPath}
      />
      <TaskRoutesContext.Provider value={taskRoutes}>
        <DevModeContext.Provider value={devMode}>
          <ThemeContext.Provider value={theme}>
            <div
              class={
                home
                  ? "app welcome-page-container"
                  : `app has-sidebar${sidebarOpen ? " sidebar-open" : ""}`
              }
            >
              {!home && sidebarOpen && (
                <div class="sidebar-backdrop" onClick={handleCloseSidebar} />
              )}
              {!home &&
                !connected &&
                (signedOut ||
                  protocolMismatchNotice ||
                  connectionWait?.stage === "delayed") &&
                connectionOverlay}
              {home && (
                <div class="welcome-corner-controls">
                  {connected && authEnabled && <AccountMenu />}
                  {connected && ui.config_editor && (
                    <button
                      class="btn"
                      type="button"
                      aria-label="Settings"
                      onClick={() => {
                        manager.clearSettingsCreateError();
                        setSettingsOpen(true);
                      }}
                    >
                      <span
                        class="action-icon"
                        dangerouslySetInnerHTML={{ __html: settingsIcon }}
                      />
                    </button>
                  )}
                  <ThemeToggle theme={theme} onToggle={toggleTheme} />
                </div>
              )}
              {home && connected && settingsOpen && ui.config_editor && (
                <SettingsDialog
                  config={ui.config_editor}
                  agentChoice={settingsAgent}
                  retargetAttempt={settingsRetargetAttempt}
                  onAgentChoice={setSettingsAgent}
                  fileChoice={settingsFile}
                  onFileChoice={setSettingsFile}
                  fileEdit={settingsEdit}
                  onEdit={setSettingsEdit}
                  onClose={() => {
                    setSettingsOpen(false);
                  }}
                  onNavigateToTask={handleSearchSelect}
                  draftImageUploads={draftImageUploads}
                  agents={agents}
                  notices={mergedNotices}
                  manager={manager}
                />
              )}
              {home &&
                (connected ? (
                  <WelcomePage
                    readInputDraft={readInputDraft}
                    workspaces={workspaces}
                    tasksLoaded={tasksLoaded}
                    notices={mergedNotices}
                    onNavigateToProject={navigateToProject}
                    getProjectHref={getProjectHref}
                    getTaskHref={getTaskHref}
                    onRefreshWorkspaces={refreshWorkspaces}
                    scanState={scanState}
                  />
                ) : (
                  connectionOverlay
                ))}
              <AgentUsageContext.Provider value={agentUsage}>
                <FreezeWhile frozen={home}>
                  <Sidebar
                    readInputDraft={readInputDraft}
                    activeWorkspace={activeWorkspace}
                    activeProjectPath={activeProjectPath}
                    tasksLoading={tasksLoading}
                    loadingOtherTasks={loadingOtherTasks}
                    activeTaskId={activeTaskId}
                    automaticSelection={automaticSelection}
                    drawerOpen={sidebarOpen}
                    onSelectTask={handleSidebarSelect}
                    onNewTask={showNewTask ? handleSidebarNewTask : undefined}
                    newTaskHref={projectHref ?? "/"}
                    showBackButton={true}
                    onBack={navigateHome}
                    backHref="/"
                    projectName={activeProject || undefined}
                    projectHref={projectHref}
                    getTaskHref={getTaskHref}
                    onOpenSearch={connected ? handleOpenSearch : undefined}
                    onArchive={handleSidebarArchive}
                    accountUsage={accountUsageSlot}
                    ui={ui}
                  />
                </FreezeWhile>
              </AgentUsageContext.Provider>
              {connected ? (
                <>
                  {draftRoute && draftComposer && (
                    <div
                      key={draftRoute.viewKey}
                      style={{ display: "contents" }}
                    >
                      <DraftSessionHost
                        heicConversion={heicConversion}
                        getHeicConversion={getHeicConversion}
                        composer={draftComposer}
                        unresolvedProjectMessage={unresolvedProjectMessage}
                        bar={draftTask}
                        taskDriver={draftTask?.driver}
                        taskError={draftTask?.error}
                        draftReturn={draftTask?.draftReturn}
                        savedTask={draftTask}
                        savedAgentName={draftTask?.agentName}
                        savedTypeAllowedAgents={draftType?.allowed_agents}
                        savedTypeRetainedAgents={draftType?.retained_agents}
                        createdByTid={draftTask?.creatorTid}
                        killScope={draftTask?.killScope}
                        onKill={draftTask ? handleDraftKill : undefined}
                        sendRefusal={draftTask?.sendRefusal}
                        settingsRefusal={draftTask?.settingsRefusal}
                        onSetArchived={
                          draftTask ? handleDraftArchive : undefined
                        }
                        connectionStatus={connectionStatus}
                        tasksLoading={tasksLoading}
                        entryPoints={entryPoints}
                        agents={agents}
                        notices={mergedNotices}
                        theme={theme}
                        onToggleTheme={toggleTheme}
                        onToggleSidebar={toggleSidebar}
                        imageStore={controlledImageStore}
                        draftImageUploads={draftImageUploads}
                        serverDraftImages={draftTask?.serverDraftImages}
                      />
                    </div>
                  )}
                  <TaskPaneHost
                    panes={panes}
                    activeTaskId={activeTaskId}
                    browserTaskId={browserTaskId}
                    retainHistory={retainHistory}
                    isCatalogTaskConfirmed={manager.isCatalogTaskConfirmed}
                    draftTid={draftTid}
                    ui={ui}
                    retention={paneRetention}
                    renderPane={(
                      pane,
                      isActive,
                      loadingRemount,
                      finishRemount,
                    ) => {
                      if (pane.tid === null) {
                        throw new Error("Task pane requires a numeric tid");
                      }
                      return (
                        <TaskPane
                          key={pane.uuid}
                          uuid={pane.uuid}
                          tasksLoaded={tasksLoaded}
                          isActive={isActive}
                          retention={paneRetention}
                          loadingRemount={loadingRemount}
                          onFinishRemount={finishRemount}
                          importWorkspace={
                            pane.tid === activeTid ? activeWorkspace : undefined
                          }
                          importWorkspaceLinks={
                            pane.tid === activeTid
                              ? importWorkspaceLinks
                              : undefined
                          }
                          addToast={addToast}
                          heicConversion={heicConversion}
                          getHeicConversion={getHeicConversion}
                          connectionStatus={connectionStatus}
                          tasksLoading={tasksLoading}
                          canActivateSuggestion={canActivateSuggestion}
                          onSend={send}
                          draftImageUploads={draftImageUploads}
                          outlineOpen={outlineOpen && isActive}
                          onToggleOutline={toggleOutline}
                          onCloseOutline={closeOutline}
                          onInterrupt={interrupt}
                          onKill={kill}
                          onSetPaused={setPaused}
                          onCheckConditionWait={checkConditionWait}
                          onCloseStdin={closeStdin}
                          onResume={resume}
                          onPromote={promote}
                          onFork={fork}
                          onUndo={undoPreview}
                          onExpandHistory={expandHistory}
                          locateQuestionEvent={locateQuestionEvent}
                          questionEventLocation={
                            isActive ? questionEventLocation : null
                          }
                          questionEventSearch={
                            isActive ? questionEventSearch : undefined
                          }
                          consumeQuestionEvent={consumeQuestionEvent}
                          onLoadMoreHistory={loadMoreHistory}
                          onLoadAllHistory={loadAllHistory}
                          onUnsend={unsendMessage}
                          onSendNow={sendNow}
                          pendingSendNow={pendingSendNow}
                          onRecall={recallOutboxItem}
                          onBackgroundToolCall={backgroundToolCall}
                          onCompactTask={compactTask}
                          onApproveRetry={approveRetry}
                          onUndoConfirm={undoConfirm}
                          onUndoDismiss={undoDismiss}
                          ordinaryDraftStore={ordinaryDraftStore}
                          onSaveDraft={saveDraft}
                          theme={theme}
                          onToggleTheme={toggleTheme}
                          onToggleSidebar={toggleSidebar}
                          titleSavePending={pendingTitleSaves.has(pane.tid)}
                          onSetTaskTitle={setTaskTitle}
                          settings={taskSettings.get(pane.tid)}
                          settingsPrompts={taskPrompts[pane.tid]}
                          requestTaskSettings={requestTaskSettings}
                          requestDiskUsage={requestDiskUsage}
                          requestDiskCleanup={requestDiskCleanup}
                          requestMcpStatus={requestMcpStatus}
                          mcpReconnect={mcpReconnect}
                          mcpToggle={mcpToggle}
                          onExistingOverridesChange={onExistingOverridesChange}
                          onExistingAgentChange={onExistingAgentChange}
                          onExistingTaskTypeChange={onExistingTaskTypeChange}
                          settingsAgents={agents}
                          taskTypeInfo={taskTypeInfo}
                          onSetArchived={setArchived}
                          onAskUserDraftEdit={editAskUserDraft}
                          onAskUserDraftSave={saveAskUserDraft}
                          onAgentDialogResponse={sendAgentDialogResponse}
                          onAgentDialogDraftEdit={editAgentDialogDraft}
                          onAgentDialogDraftSave={saveAgentDialogDraft}
                          onAgentDialogCancelTimeout={
                            sendAgentDialogCancelTimeout
                          }
                          onAskUserResponse={sendAskUserResponse}
                          onPermissionDraftEdit={editPermissionDraft}
                          onPermissionDraftSave={savePermissionDraft}
                          onPermissionPromptResponse={
                            sendPermissionPromptResponse
                          }
                          onPermissionPromptCancelTimeout={
                            sendPermissionPromptCancelTimeout
                          }
                          onEditMessage={editMessage}
                          onEditRawEvent={editRawEvent}
                        />
                      );
                    }}
                  />
                  {!home && !draftRoute && !activeTaskPaneRenderable && (
                    <>
                      {placeholderBar}
                      <div class="session-empty">
                        <div class="session-empty-inner">
                          {placeholderContent}
                        </div>
                      </div>
                    </>
                  )}
                </>
              ) : (
                !home && placeholderBar
              )}
              {/* The disconnect effect runs after render, when the catalog is already stale. */}
              {connected && searchPopup}
              {serverError && (
                <CommandErrorDialog
                  message={serverError.message}
                  onDismiss={dismissServerError}
                />
              )}
              <Toast
                toasts={toasts}
                onDismiss={dismissToast}
                onClearAll={clearToasts}
              />
            </div>
          </ThemeContext.Provider>
        </DevModeContext.Provider>
      </TaskRoutesContext.Provider>
    </TaskStoreContext.Provider>
  );
}

function CommandErrorDialog({
  message,
  onDismiss,
}: {
  message: string;
  onDismiss: () => void;
}) {
  const headerId = useId();
  return (
    <Modal
      class="command-error-dialog"
      aria-labelledby={headerId}
      onClose={onDismiss}
    >
      <div class="modal-dialog-header" id={headerId}>
        Command failed
      </div>
      <div class="command-error-message">{message}</div>
      <div class="modal-dialog-actions">
        <button class="btn" autofocus onClick={onDismiss}>
          Dismiss
        </button>
      </div>
    </Modal>
  );
}

function NotFound() {
  return (
    <div class="not-found">
      <h1>Page not found</h1>
      <p>The URL you requested does not match any known route.</p>
      <a href="/">Go to home</a>
    </div>
  );
}

export function App() {
  const { task, archive, importSessions } = workspaceRouteSegments;
  return (
    <ErrorBoundary>
      <OverlayProvider>
        <Router>
          <Route path={`/${task}/:tid`} component={AppContent} />
          <Route
            path={`/:workspace/:project/${task}/:tid`}
            component={AppContent}
          />
          <Route
            path={`/:workspace/:project/${archive}/:parentTid`}
            component={AppContent}
          />
          <Route
            path={`/:workspace/:project/${archive}`}
            component={AppContent}
          />
          <Route
            path={`/:workspace/:project/${importSessions}`}
            component={AppContent}
          />
          <Route
            path="/:workspace/:project/session/:sid"
            component={AppContent}
          />
          <Route path={`/${archive}/:parentTid`} component={AppContent} />
          <Route path={`/${archive}`} component={AppContent} />
          <Route path="/:workspace/:project" component={AppContent} />
          <Route path={`/${importSessions}`} component={AppContent} />
          <Route path="/" component={AppContent} />
          <Route default component={NotFound} />
        </Router>
      </OverlayProvider>
    </ErrorBoundary>
  );
}
