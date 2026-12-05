import { TaskStoreContext } from "./useTaskStore";
import { createDraftImageUploads } from "./draftImageUploads";
import { uploadDraftImage } from "./draftImages";
import { Modal, OverlayProvider } from "./overlay";
import { TaskLinkContext } from "./components/TaskLink";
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
import { parseTaskId, useTaskManager } from "./useSessionManager";
import { useNotifications } from "./useNotifications";
import { useToast } from "./useToast";
import { useErrorCapture } from "./useErrorOverlay";
import { useOutlinePane } from "./useOutlinePane";
import { useTheme, ThemeContext } from "./useTheme";
import { DevModeContext } from "./devMode";
import {
  Sidebar,
  computeGlobalAttention,
  flatTaskOrder,
} from "./components/Sidebar";
import { DraftSessionView, SessionView } from "./components/SessionView";
import { SystemBanner } from "./components/SystemBanner";
import { WelcomePage } from "./components/WelcomePage";
import { RefreshWorkspacesButton } from "./components/RefreshWorkspacesButton";
import { SearchPopup } from "./components/SearchPopup";
import { ErrorBoundary } from "./components/ErrorBoundary";
import { Toast } from "./components/Toast";
import { LogoBanner } from "./components/LogoBanner";
import { NoticeBar } from "./components/NoticeBar";
import { isPlainLeftClick } from "./utils";
import { subtaskResultParent } from "./subtaskResultParent";
import {
  createControlledImageStore,
  resetControlledImageStore,
} from "./controlledImageStore";
import "./e2e";

function shortProjectName(projectName: string): string {
  const slash = projectName.lastIndexOf("/");
  return slash === -1 ? projectName : projectName.slice(slash + 1);
}

function AppContent() {
  const [controlledImageStore] = useState(createControlledImageStore);
  const [draftImageUploads] = useState(() =>
    createDraftImageUploads(uploadDraftImage),
  );
  const { toasts, addToast, dismissToast, clearToasts } = useToast();
  const {
    tasks,
    store,
    activeTaskId,
    getActiveTaskId,
    setActiveTaskId,
    connected,
    connectionStatus,
    signedOut,
    tasksLoaded,
    send,
    interrupt,
    kill,
    closeStdin,
    resume,
    promote,
    fork,
    undo,
    undoPreview,
    loadMoreHistory,
    loadAllHistory,
    unsendMessage,
    backgroundToolCall,
    approveRetry,
    undoConfirm,
    undoDismiss,
    dismissAttention,
    acknowledgeRecoveredDrafts,
    ordinaryDraftStore,
    pendingTitleSaves,
    taskSettings,
    taskPrompts,
    requestTaskSettings,
    onExistingOverridesChange,
    onExistingAgentChange,
    onExistingTaskTypeChange,
    setTaskTitle,
    setArchived,
    saveDraft,
    editAskUserDraft,
    saveAskUserDraft,
    sendAskUserResponse,
    editPermissionDraft,
    savePermissionDraft,
    sendPermissionPromptResponse,
    sendPermissionPromptCancelTimeout,
    editMessage,
    sendSuggestionFeedback,
    editRawEvent,
    draftView,
    routeProjectNotFound,
    sidebarTasks,
    inputDraftTids,
    readInputDraft,
    workspaces,
    entryPoints,
    typeInfo,
    taskAllowedAgents,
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
    getProjectHref,
    getTaskHref,
    getByTid,
    refreshWorkspaces,
    scanState,
  } = useTaskManager(addToast, controlledImageStore, draftImageUploads);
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

  const taskLinks = useMemo(
    () => ({ tasks, getTask: getByTid, getTaskHref, taskTypes: typeInfo }),
    [tasks, getByTid, getTaskHref, typeInfo],
  );
  const browserTaskId = getActiveTaskId();
  const tasksLoading = connected && !tasksLoaded;
  const continuationPredecessors = useMemo(() => {
    const predecessors = new Set<number>();
    for (const task of tasks.values()) {
      if (task.relationType === "continuation" && task.parentTid) {
        predecessors.add(task.parentTid);
      }
    }
    return predecessors;
  }, [tasks]);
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
  const connectionNotice = localNotices.protocol_mismatch;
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
            href={`/auth/login?next=${encodeURIComponent(location.pathname + location.search)}`}
            onClick={(event) => {
              // Let the browser reach the server-rendered login page.
              if (isPlainLeftClick(event)) event.stopPropagation();
            }}
          >
            Log in
          </a>
        </main>
      ) : connectionNotice ? (
        <NoticeBar notices={{ protocol_mismatch: connectionNotice }} />
      ) : (
        <span>Connecting…</span>
      )}
    </div>
  );

  const { theme, toggleTheme } = useTheme();
  const attention = useNotifications(
    activeTaskId,
    tasks,
    dismissAttention,
    getByTid,
  );
  useErrorCapture(addToast);

  const [showSearch, setShowSearch] = useState(false);
  const [sidebarOpen, setSidebarOpen] = useState(false);

  const toggleSidebar = useCallback(() => {
    setSidebarOpen((v) => !v);
  }, []);

  const activeTid = parseTaskId(activeTaskId);
  const active = activeTid !== null ? (getByTid(activeTid) ?? null) : null;
  const activeTaskPaneRenderable =
    active !== null &&
    !(
      active.status === "pending" &&
      active.messages.length === 0 &&
      !active.isProcessing
    ) &&
    !(draftView?.kind === "resolved" && draftView.remoteTid === active.tid);

  const { outlineOpen, closeOutline, toggleOutline } = useOutlinePane(
    activeTaskPaneRenderable && active.tid !== null,
  );

  const draftTid = draftView?.kind === "resolved" ? draftView.remoteTid : null;
  const draftTask = draftTid !== null ? getByTid(draftTid) : undefined;
  const setDraftArchived =
    draftTid !== null && draftTask
      ? () => {
          setArchived(draftTid, !draftTask.archived);
        }
      : undefined;

  // Resolve active project path for attention scoping
  const activeProjectPath = useMemo(() => {
    if (!activeProject || !activeWorkspace) return null;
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

  const globalAttention = useMemo(
    () => computeGlobalAttention(tasks.values()),
    [tasks],
  );
  const otherProjectAttention = useMemo(
    () =>
      activeProjectPath
        ? computeGlobalAttention(tasks.values(), activeProjectPath)
        : null,
    [tasks, activeProjectPath],
  );

  useEffect(() => {
    let count: number;
    if (activeProjectPath) {
      count = 0;
      for (const t of tasks.values()) {
        if (t.needsAttention && t.projectPath === activeProjectPath) count++;
      }
    } else {
      count = attention.size;
    }
    const prefix = count > 0 ? `(${count}) ` : "";
    const scopedTitle = active?.title
      ? active.title
      : activeTaskId === null && activeProject
        ? shortProjectName(activeProject)
        : null;
    document.title = scopedTitle
      ? `${prefix}${scopedTitle} — CyDo`
      : `${prefix}CyDo`;
    if ("setAppBadge" in navigator) {
      // App badge is optional and may be blocked by browser/OS policy.
      void navigator.setAppBadge(count).catch(() => {});
    }
  }, [
    active?.title,
    activeProject,
    activeProjectPath,
    activeTaskId,
    attention.size,
    tasks,
  ]);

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
      inputDraftTids={inputDraftTids}
      readInputDraft={readInputDraft}
      scopeContext={searchScopeContext}
      tasks={tasks}
      tasksLoaded={tasksLoaded}
      taskTypes={typeInfo}
      onSelect={handleSearchSelect}
      onClose={handleSearchClose}
      getTaskHref={(tid) => getTaskHref(String(tid))}
    />
  );

  // Welcome page: no workspace selected (on /)
  if (activeWorkspace === null && activeTaskId === null) {
    return (
      <TaskStoreContext.Provider value={store}>
        <TaskLinkContext.Provider value={taskLinks}>
          <DevModeContext.Provider value={devMode}>
            <ThemeContext.Provider value={theme}>
              <div class="app welcome-page-container">
                <div class="welcome-corner-controls">
                  {connected && authEnabled && <AccountMenu />}
                  <ThemeToggle theme={theme} onToggle={toggleTheme} />
                </div>
                {connected ? (
                  <WelcomePage
                    workspaces={workspaces}
                    tasks={tasks}
                    tasksLoaded={tasksLoaded}
                    attention={attention}
                    inputDraftTids={inputDraftTids}
                    readInputDraft={readInputDraft}
                    taskTypes={typeInfo}
                    notices={mergedNotices}
                    onNavigateToProject={navigateToProject}
                    getProjectHref={getProjectHref}
                    getTaskHref={getTaskHref}
                    onRefreshWorkspaces={refreshWorkspaces}
                    scanState={scanState}
                  />
                ) : (
                  connectionOverlay
                )}
                {searchPopup}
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
        </TaskLinkContext.Provider>
      </TaskStoreContext.Provider>
    );
  }

  const handleNewTask = useCallback(() => {
    if (activeWorkspace && activeProject) {
      navigateToProject(activeWorkspace, activeProject);
    } else {
      navigateHome();
    }
  }, [activeWorkspace, activeProject, navigateToProject, navigateHome]);

  // Ctrl+Shift+A: archive/unarchive active task
  useEffect(() => {
    const handler = (e: KeyboardEvent) => {
      if ((e.ctrlKey || e.metaKey) && e.shiftKey && e.key === "A") {
        e.preventDefault();
        if (active && active.tid !== null) {
          setArchived(active.tid, !active.archived);
        }
      }
    };
    document.addEventListener("keydown", handler);
    return () => {
      document.removeEventListener("keydown", handler);
    };
  }, [active, setArchived]);

  // Ctrl+Shift+E: end session (close stdin)
  useEffect(() => {
    const handler = (e: KeyboardEvent) => {
      if ((e.ctrlKey || e.metaKey) && e.shiftKey && e.key === "E") {
        e.preventDefault();
        if (active?.alive) {
          closeStdin(active.uuid);
        }
      }
    };
    document.addEventListener("keydown", handler);
    return () => {
      document.removeEventListener("keydown", handler);
    };
  }, [active, closeStdin]);

  // Alt+Up / Alt+Down: navigate between sidebar sessions (including New Task)
  // Alt+Shift+Up / Alt+Shift+Down: jump to next/prev session with attention
  // Ctrl+Shift+H: go to home page
  // Ctrl+Shift+O: new task
  useEffect(() => {
    const handler = (e: KeyboardEvent) => {
      if ((e.ctrlKey || e.metaKey) && e.shiftKey && e.key === "H") {
        e.preventDefault();
        navigateHome();
        return;
      }
      if ((e.ctrlKey || e.metaKey) && e.shiftKey && e.key === "O") {
        e.preventDefault();
        handleNewTask();
        return;
      }
      if (!e.altKey || (e.key !== "ArrowUp" && e.key !== "ArrowDown")) return;
      const order = flatTaskOrder(sidebarTasks, ui.sidebar);
      const visual =
        ui.sidebar?.order === "newest_first"
          ? [null, ...order]
          : [...order, null];
      const idx = visual.indexOf(activeTaskId);
      const len = visual.length;
      const dir = e.key === "ArrowUp" ? -1 : 1;
      if (e.shiftKey) {
        // Jump to next/prev task with attention, wrapping around.
        let next: string | undefined;
        for (let i = 1; i <= len; i++) {
          const candidate =
            visual[((idx === -1 ? 0 : idx) + dir * i + len) % len];
          if (candidate != null && attention.has(Number(candidate))) {
            next = candidate;
            break;
          }
        }
        if (next === undefined) return;
        setActiveTaskId(next);
        document
          .querySelector(`.sidebar-item[data-tid="${next}"]`)
          ?.scrollIntoView({ block: "nearest" });
      } else {
        const next = visual[(idx + dir + len) % len] ?? null;
        if (next !== null) {
          setActiveTaskId(next);
          document
            .querySelector(`.sidebar-item[data-tid="${next}"]`)
            ?.scrollIntoView({ block: "nearest" });
        } else {
          handleNewTask();
          document
            .querySelector(".sidebar-new-task")
            ?.scrollIntoView({ block: "nearest" });
        }
      }
      e.preventDefault();
    };
    document.addEventListener("keydown", handler);
    return () => {
      document.removeEventListener("keydown", handler);
    };
  }, [
    sidebarTasks,
    ui.sidebar,
    activeTaskId,
    setActiveTaskId,
    attention,
    handleNewTask,
    navigateHome,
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
      if (task) setArchived(tid, !task.archived);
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

  const placeholderContent = activeTaskId?.startsWith("archive") ? (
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
    <span>Loading task…</span>
  );

  const unresolvedProjectMessage =
    draftView?.kind === "unresolved" &&
    workspaces.find((ws) => ws.name === activeWorkspace)?.discovery ===
      "pending"
      ? "Scanning projects…"
      : undefined;

  const placeholderBar = (
    <SystemBanner
      connectionStatus={connectionStatus}
      tasksLoading={!tasksLoaded}
      theme={theme}
      onToggleTheme={toggleTheme}
      onToggleSidebar={toggleSidebar}
      globalAttention={globalAttention}
    />
  );

  return (
    <TaskStoreContext.Provider value={store}>
      <TaskLinkContext.Provider value={taskLinks}>
        <DevModeContext.Provider value={devMode}>
          <ThemeContext.Provider value={theme}>
            <div class={`app has-sidebar${sidebarOpen ? " sidebar-open" : ""}`}>
              {sidebarOpen && (
                <div class="sidebar-backdrop" onClick={handleCloseSidebar} />
              )}
              {!connected &&
                (signedOut || connectionNotice) &&
                connectionOverlay}
              <Sidebar
                tasks={sidebarTasks}
                tasksLoading={tasksLoading}
                activeTaskId={activeTaskId}
                attention={attention}
                inputDraftTids={inputDraftTids}
                readInputDraft={readInputDraft}
                onSelectTask={handleSidebarSelect}
                onNewTask={handleSidebarNewTask}
                newTaskHref={
                  activeWorkspace && activeProject
                    ? getProjectHref(activeWorkspace, activeProject)
                    : "/"
                }
                showBackButton={true}
                onBack={navigateHome}
                backHref="/"
                projectName={activeProject || undefined}
                projectHref={
                  activeWorkspace && activeProject
                    ? getProjectHref(activeWorkspace, activeProject)
                    : undefined
                }
                getTaskHref={getTaskHref}
                taskTypes={typeInfo}
                visible={sidebarOpen}
                onOpenSearch={connected ? handleOpenSearch : undefined}
                onArchive={handleSidebarArchive}
                globalAttention={otherProjectAttention}
                claudeUsage={
                  active?.usageProfile
                    ? agentUsage[active.usageProfile]
                    : undefined
                }
                ui={ui}
              />
              {connected ? (
                <>
                  {draftView && (
                    <div
                      key={draftView.viewKey}
                      style={{ display: "contents" }}
                    >
                      <DraftSessionView
                        heicConversion={heicConversion}
                        getHeicConversion={getHeicConversion}
                        draftView={draftView}
                        unresolvedProjectMessage={unresolvedProjectMessage}
                        taskDriver={draftTask?.driver}
                        savedTypeAllowedAgents={
                          draftTask && taskAllowedAgents(draftTask)
                        }
                        createdByTid={draftTask?.creatorTid}
                        archived={draftTask?.archived}
                        archiving={draftTask?.archiving}
                        onSetArchived={setDraftArchived}
                        connectionStatus={connectionStatus}
                        tasksLoading={tasksLoading}
                        entryPoints={entryPoints}
                        agents={agents}
                        notices={mergedNotices}
                        theme={theme}
                        onToggleTheme={toggleTheme}
                        onToggleSidebar={toggleSidebar}
                        globalAttention={globalAttention}
                        imageStore={controlledImageStore}
                        draftImageUploads={draftImageUploads}
                        serverDraftImages={
                          draftView.remoteTid === null
                            ? undefined
                            : getByTid(draftView.remoteTid)?.serverDraftImages
                        }
                      />
                    </div>
                  )}
                  {Array.from(tasks.values())
                    .filter((t) => {
                      if (
                        draftView?.kind === "resolved" &&
                        draftView.remoteTid === t.tid
                      )
                        return false;
                      if (
                        t.status === "pending" &&
                        t.messages.length === 0 &&
                        !t.isProcessing
                      )
                        return false;
                      return (
                        t.everLoaded ||
                        t.historyLoaded ||
                        String(t.tid) === activeTaskId ||
                        String(t.tid) === browserTaskId
                      );
                    })
                    .map((task) => {
                      if (task.tid === null) {
                        throw new Error("Task pane requires a numeric tid");
                      }
                      const isActive =
                        String(task.tid) === activeTaskId ||
                        String(task.tid) === browserTaskId;
                      const resultParentTid = tasksLoaded
                        ? subtaskResultParent(
                            {
                              tid: task.tid,
                              status: task.status,
                              parentTid: task.parentTid,
                              relationType: task.relationType,
                            },
                            continuationPredecessors,
                            getByTid,
                          )
                        : undefined;
                      const agent = agents.find(
                        ({ name }) =>
                          name ===
                          (task.agentName || task.sessionInfo?.agent_name),
                      );
                      return (
                        <div
                          key={task.uuid}
                          data-tid={task.tid}
                          style={{ display: isActive ? "contents" : "none" }}
                        >
                          <SessionView
                            addToast={addToast}
                            heicConversion={heicConversion}
                            getHeicConversion={getHeicConversion}
                            task={task}
                            createdByTid={task.creatorTid}
                            connectionStatus={connectionStatus}
                            tasksLoading={tasksLoading}
                            isActive={isActive}
                            onSend={send}
                            draftImageUploads={draftImageUploads}
                            onInterrupt={interrupt}
                            onKill={kill}
                            onCloseStdin={closeStdin}
                            onResume={resume}
                            onPromote={promote}
                            onFork={fork}
                            onUndo={undoPreview}
                            onLoadMoreHistory={loadMoreHistory}
                            onLoadAllHistory={loadAllHistory}
                            outlineOpen={outlineOpen}
                            onToggleOutline={toggleOutline}
                            onCloseOutline={closeOutline}
                            onUnsend={unsendMessage}
                            onBackgroundToolCall={backgroundToolCall}
                            onApproveRetry={approveRetry}
                            onUndoConfirm={undoConfirm}
                            onUndoDismiss={undoDismiss}
                            onAcknowledgeRecoveredDrafts={
                              acknowledgeRecoveredDrafts
                            }
                            ordinaryDraftStore={ordinaryDraftStore}
                            onSaveDraft={saveDraft}
                            theme={theme}
                            onToggleTheme={toggleTheme}
                            onToggleSidebar={toggleSidebar}
                            globalAttention={globalAttention}
                            titleSavePending={pendingTitleSaves.has(task.tid)}
                            onSetTaskTitle={setTaskTitle}
                            settingsAgent={agent}
                            settings={taskSettings.get(task.tid)}
                            settingsPrompts={taskPrompts[task.tid]}
                            requestTaskSettings={requestTaskSettings}
                            onExistingOverridesChange={
                              onExistingOverridesChange
                            }
                            onExistingAgentChange={onExistingAgentChange}
                            onExistingTaskTypeChange={onExistingTaskTypeChange}
                            settingsAgents={agents}
                            settingsAllowedAgents={taskAllowedAgents(task)}
                            onSetArchived={setArchived}
                            onAskUserDraftEdit={editAskUserDraft}
                            onAskUserDraftSave={saveAskUserDraft}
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
                            onSuggestionFeedback={sendSuggestionFeedback}
                            onEditRawEvent={editRawEvent}
                            agentDisplayName={
                              agent?.display_name ?? agent?.driver
                            }
                            subtaskEnd={
                              resultParentTid === undefined
                                ? undefined
                                : {
                                    parentTid: resultParentTid,
                                    failed: task.status === "failed",
                                  }
                            }
                          />
                        </div>
                      );
                    })}
                  {!draftView && !activeTaskPaneRenderable && (
                    <>
                      {placeholderBar}
                      <div class="session-empty">
                        <div class="session-empty-inner">
                          {placeholderContent}
                        </div>
                      </div>
                    </>
                  )}
                  {searchPopup}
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
                </>
              ) : (
                placeholderBar
              )}
            </div>
          </ThemeContext.Provider>
        </DevModeContext.Provider>
      </TaskLinkContext.Provider>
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
  return (
    <ErrorBoundary>
      <OverlayProvider>
        <Router>
          <Route path="/task/:tid" component={AppContent} />
          <Route path="/:workspace/:project/task/:tid" component={AppContent} />
          <Route
            path="/:workspace/:project/archive/:parentTid"
            component={AppContent}
          />
          <Route path="/:workspace/:project/archive" component={AppContent} />
          <Route path="/:workspace/:project/import" component={AppContent} />
          <Route
            path="/:workspace/:project/session/:sid"
            component={AppContent}
          />
          <Route path="/archive/:parentTid" component={AppContent} />
          <Route path="/archive" component={AppContent} />
          <Route path="/:workspace/:project" component={AppContent} />
          <Route path="/import" component={AppContent} />
          <Route path="/" component={AppContent} />
          <Route default component={NotFound} />
        </Router>
      </OverlayProvider>
    </ErrorBoundary>
  );
}
