import { TaskStoreContext } from "./useTaskStore";
import { OverlayProvider } from "./overlay";
import { TaskLinkContext } from "./components/TaskLink";
import { useCallback, useMemo, useState } from "preact/hooks";
import { useExportedTaskManager } from "./useExportedTaskManager";
import { useOutlinePane } from "./useOutlinePane";
import { useTheme, ThemeContext } from "./useTheme";
import { Sidebar } from "./components/Sidebar";
import { SessionView } from "./components/SessionView";

const noop = () => {
  // no-op for read-only export
};

export function ExportApp() {
  const {
    tasks,
    store,
    activeTaskId,
    setActiveTaskId,
    sidebarTasks,
    typeInfo,
    getTaskHref,
    getByTid,
    exportLoadError,
    ordinaryDraftStore,
    heicConversion,
    getHeicConversion,
    inputDraftTids,
    readInputDraft,
  } = useExportedTaskManager();

  const taskLinks = useMemo(
    () => ({ tasks, getTask: getByTid, getTaskHref, taskTypes: typeInfo }),
    [tasks, getByTid, getTaskHref, typeInfo],
  );
  const { theme, toggleTheme } = useTheme();
  const [sidebarOpen, setSidebarOpen] = useState(false);

  const activeTid = activeTaskId !== null ? parseInt(activeTaskId, 10) : NaN;
  const active = !isNaN(activeTid) ? (getByTid(activeTid) ?? null) : null;

  const { outlineOpen, closeOutline, toggleOutline } = useOutlinePane(
    active !== null && active.tid !== null,
  );

  const handleSidebarSelect = useCallback(
    (id: string) => {
      setActiveTaskId(id);
      setSidebarOpen(false);
    },
    [setActiveTaskId],
  );

  const handleCloseSidebar = useCallback(() => {
    setSidebarOpen(false);
  }, []);

  const handleToggleSidebar = useCallback(() => {
    setSidebarOpen((v) => !v);
  }, []);

  return (
    <TaskStoreContext.Provider value={store}>
      <TaskLinkContext.Provider value={taskLinks}>
        <ThemeContext.Provider value={theme}>
          <div class={`app has-sidebar${sidebarOpen ? " sidebar-open" : ""}`}>
            {sidebarOpen && (
              <div class="sidebar-backdrop" onClick={handleCloseSidebar} />
            )}
            <Sidebar
              tasks={sidebarTasks}
              tasksLoading={false}
              activeTaskId={activeTaskId}
              attention={new Set()}
              inputDraftTids={inputDraftTids}
              readInputDraft={readInputDraft}
              onSelectTask={handleSidebarSelect}
              showBackButton={false}
              getTaskHref={getTaskHref}
              taskTypes={typeInfo}
              visible={sidebarOpen}
            />
            {active ? (
              <OverlayProvider>
                <SessionView
                  heicConversion={heicConversion}
                  getHeicConversion={getHeicConversion}
                  task={active}
                  connectionStatus="disconnected"
                  tasksLoading={false}
                  isActive={true}
                  onSend={noop}
                  onInterrupt={noop}
                  onKill={noop}
                  onCloseStdin={noop}
                  onResume={noop}
                  outlineOpen={outlineOpen}
                  onToggleOutline={toggleOutline}
                  onCloseOutline={closeOutline}
                  onFork={noop}
                  onUndo={noop}
                  onUndoConfirm={noop}
                  onUndoDismiss={noop}
                  onAcknowledgeRecoveredDrafts={noop}
                  ordinaryDraftStore={ordinaryDraftStore}
                  onAskUserDraftEdit={noop}
                  onAskUserDraftSave={noop}
                  onAskUserResponse={noop}
                  onPermissionDraftEdit={noop}
                  onPermissionDraftSave={noop}
                  onPermissionPromptResponse={noop}
                  onPermissionPromptCancelTimeout={noop}
                  theme={theme}
                  onToggleTheme={toggleTheme}
                  onToggleSidebar={handleToggleSidebar}
                  exportMode={true}
                />
              </OverlayProvider>
            ) : (
              <div class="session-empty">
                <div class="session-empty-inner">
                  {exportLoadError ? (
                    <>
                      <span>Failed to load exported task data</span>
                      <details>
                        <summary>Details</summary>
                        <pre>{exportLoadError}</pre>
                      </details>
                    </>
                  ) : (
                    <span>Select a task from the sidebar</span>
                  )}
                </div>
              </div>
            )}
          </div>
        </ThemeContext.Provider>
      </TaskLinkContext.Provider>
    </TaskStoreContext.Provider>
  );
}
