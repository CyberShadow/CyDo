import { taskUuid } from "./taskProjections";
import { TaskStoreContext, useTidProjection } from "./useTaskStore";
import { OverlayProvider } from "./overlay";
import { TaskRoutesContext } from "./components/TaskLink";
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
    store,
    activeTaskId,
    setActiveTaskId,
    typeInfo,
    taskTypesFor,
    getTaskHref,
    exportLoadError,
    ordinaryDraftStore,
    heicConversion,
    getHeicConversion,
    readInputDraft,
  } = useExportedTaskManager();

  const taskRoutes = useMemo(
    () => ({ getTaskHref, taskTypes: typeInfo, taskTypesFor }),
    [getTaskHref, typeInfo, taskTypesFor],
  );
  const { theme, toggleTheme } = useTheme();
  const [sidebarOpen, setSidebarOpen] = useState(false);

  const activeTid = activeTaskId !== null ? parseInt(activeTaskId, 10) : NaN;
  const uuid = useTidProjection(
    Number.isNaN(activeTid) ? null : activeTid,
    taskUuid,
    store,
  );

  const { outlineOpen, closeOutline, toggleOutline } = useOutlinePane(
    uuid !== undefined,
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
      <TaskRoutesContext.Provider value={taskRoutes}>
        <ThemeContext.Provider value={theme}>
          <div class={`app has-sidebar${sidebarOpen ? " sidebar-open" : ""}`}>
            {sidebarOpen && (
              <div class="sidebar-backdrop" onClick={handleCloseSidebar} />
            )}
            <Sidebar
              readInputDraft={readInputDraft}
              tasksLoading={false}
              activeTaskId={activeTaskId}
              automaticSelection={false}
              drawerOpen={sidebarOpen}
              onSelectTask={handleSidebarSelect}
              showBackButton={false}
              getTaskHref={getTaskHref}
            />
            {uuid !== undefined ? (
              <OverlayProvider>
                <SessionView
                  heicConversion={heicConversion}
                  getHeicConversion={getHeicConversion}
                  uuid={uuid}
                  connectionStatus="disconnected"
                  tasksLoading={false}
                  isActive={true}
                  onSend={() => false}
                  onInterrupt={noop}
                  onKill={noop}
                  onCloseStdin={noop}
                  onResume={noop}
                  onSetPaused={noop}
                  onSetArchived={noop}
                  outlineOpen={outlineOpen}
                  onToggleOutline={toggleOutline}
                  onCloseOutline={closeOutline}
                  onFork={noop}
                  onUndo={noop}
                  onUndoConfirm={noop}
                  onUndoDismiss={noop}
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
      </TaskRoutesContext.Provider>
    </TaskStoreContext.Provider>
  );
}
