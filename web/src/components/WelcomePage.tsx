import closeIcon from "../icons/close-14.svg?raw";
import { iconHtml } from "../icons/iconHtml";
import plusIcon from "../icons/plus.svg?raw";
import type { TaskHref } from "../routing";
import { BROWSE_ONLY_REASON, workspaceAcceptsTasks } from "../browseOnly";
import { useOverlayOpen } from "../overlay";
import { useEffect, useMemo, useRef, useState } from "preact/hooks";
import { catalogStatusClass, type TaskSummary } from "../taskProjections";
import { useTaskIndex } from "../useTaskStore";
import { taskPath } from "../routing";
import type { WorkspaceInfo } from "../useSessionManager";
import type { Notice } from "../protocol";
import { DraftIndicator, TaskIcon, ensureIconStyles } from "./TaskTypeIcon";
import {
  compareTasksByAttention,
  taskAttentionTier,
  TaskAttentionIcon,
} from "../taskAttention";
import { isInteractiveTarget, relativeTime } from "../utils";
import { DisclosureIcon } from "./DisclosureIcon";
import { NoticeBar } from "./NoticeBar";
import { LogoBanner } from "./LogoBanner";
import { RefreshWorkspacesButton } from "./RefreshWorkspacesButton";

interface Props {
  readInputDraft: (tid: number) => string;
  workspaces: WorkspaceInfo[];
  tasksLoaded: boolean;
  onNavigateToProject: (workspace: string, projectName: string) => void;
  getProjectHref: (workspace: string, projectName: string) => string;
  getTaskHref: TaskHref;
  notices: Record<string, Notice>;
  onRefreshWorkspaces: () => void;
  scanState: "idle" | "requested" | "scanning";
}

const ungroupedKey = Symbol("Ungrouped");
const idleSessionsKey = Symbol("Idle sessions");
const runningSessionsKey = Symbol("Running sessions");

function projectKey(workspace: string, path: string): string {
  return JSON.stringify([workspace, path]);
}

type ProjectMatch = {
  project: WorkspaceInfo["projects"][number];
  tasks: TaskSummary[];
  active: boolean;
  maxLastActive: number;
};

type FilteredWorkspaceGroup = {
  workspace: WorkspaceInfo;
  projects: ProjectMatch[];
};

function compareProjectMatches(a: ProjectMatch, b: ProjectMatch): number {
  if (a.active !== b.active) return a.active ? -1 : 1;
  if (a.maxLastActive !== b.maxLastActive) {
    return b.maxLastActive - a.maxLastActive;
  }
  return a.project.name.localeCompare(b.project.name);
}

export function sortFilteredWorkspaceGroups(
  filteredWorkspaces: FilteredWorkspaceGroup[],
  filterLower: string,
): FilteredWorkspaceGroup[] {
  if (!filterLower) return filteredWorkspaces;

  return filteredWorkspaces.sort((a, b) => {
    const aFirstProject = a.projects[0];
    const bFirstProject = b.projects[0];
    if (!aFirstProject || !bFirstProject) {
      if (aFirstProject && !bFirstProject) return -1;
      if (!aFirstProject && bFirstProject) return 1;
      return a.workspace.name.localeCompare(b.workspace.name);
    }

    const projectOrder = compareProjectMatches(aFirstProject, bFirstProject);
    if (projectOrder !== 0) return projectOrder;
    return a.workspace.name.localeCompare(b.workspace.name);
  });
}

type WelcomeFilterHistoryState = {
  cydoWelcomeFilter?: unknown;
} & Record<string, unknown>;

function isWelcomeFilterHistoryState(
  state: unknown,
): state is WelcomeFilterHistoryState {
  return !!state && typeof state === "object" && !Array.isArray(state);
}

function readWelcomeFilterHistoryValue(state: unknown): string {
  if (!isWelcomeFilterHistoryState(state)) return "";
  const value = state.cydoWelcomeFilter;
  return typeof value === "string" ? value : "";
}

function writeWelcomeFilterHistoryValue(filter: string): void {
  const currentState: unknown = window.history.state;
  const baseState = isWelcomeFilterHistoryState(currentState)
    ? currentState
    : {};
  const { cydoWelcomeFilter: _ignoredFilter, ...restState } = baseState;
  const nextState = filter
    ? { ...restState, cydoWelcomeFilter: filter }
    : restState;

  window.history.replaceState(nextState, "");
}

type ActiveTask = TaskSummary & { tid: number };

function ActiveSessionsSection({
  title,
  activeTasks,
  collapsed,
  onToggleCollapsed,
  readInputDraft,
  workspaces,
  getTaskHref,
}: {
  title: string;
  activeTasks: ActiveTask[];
  collapsed: boolean;
  onToggleCollapsed: () => void;
  readInputDraft: (tid: number) => string;
  workspaces: WorkspaceInfo[];
  getTaskHref: TaskHref;
}) {
  return (
    <section class="workspace-group">
      <h2 class="workspace-group-title" onClick={onToggleCollapsed}>
        <DisclosureIcon class="workspace-group-chevron" open={!collapsed} />
        {title} ({activeTasks.length})
      </h2>
      {!collapsed && (
        <div class="active-sessions-table">
          {activeTasks.map((t) => {
            const taskTitle = t.title || `Task ${t.tid}`;
            const tier = taskAttentionTier(t);
            const projName =
              workspaces
                .find((w) => w.name === t.workspace)
                ?.projects.find((p) => p.path === t.projectPath)?.name ||
              t.projectPath ||
              "";
            return (
              <a
                key={t.uuid}
                href={getTaskHref(String(t.tid), t)}
                class={`active-sessions-row${tier ? ` ${tier}` : ""}`}
              >
                <span class="active-sessions-icon">
                  <TaskAttentionIcon task={t} />
                </span>
                <span class="active-sessions-title" title={taskTitle}>
                  {taskTitle}
                </span>
                {t.hasOrdinaryDraft && (
                  <DraftIndicator tid={t.tid} readInputDraft={readInputDraft} />
                )}
                <span class="active-sessions-meta">
                  {t.workspace && (
                    <span class="active-sessions-workspace">{t.workspace}</span>
                  )}
                  {projName && (
                    <span class="active-sessions-project">{projName}</span>
                  )}
                  <span class="active-sessions-time">
                    {relativeTime(t.lastActive ?? Date.now())}
                  </span>
                </span>
              </a>
            );
          })}
        </div>
      )}
    </section>
  );
}

function ActiveSessions({
  readInputDraft,
  tasks,
  filter,
  workspaces,
  getTaskHref,
  collapsed,
  onToggleCollapsed,
}: {
  tasks: ReadonlyMap<string, TaskSummary>;
  filter: string;
  readInputDraft: (tid: number) => string;

  workspaces: WorkspaceInfo[];
  getTaskHref: TaskHref;
  collapsed: ReadonlySet<string | symbol>;
  onToggleCollapsed: (key: string | symbol) => void;
}) {
  const filterLower = filter.toLowerCase();
  const { idle, running } = useMemo(() => {
    const idle: ActiveTask[] = [];
    const running: ActiveTask[] = [];
    for (const t of tasks.values()) {
      const includeInActiveSessions =
        t.alive ||
        t.isProcessing ||
        t.needsAttention ||
        t.hasPendingQuestion ||
        t.status === "waiting" ||
        t.status === "sleeping" ||
        t.startingDraft;
      if (!includeInActiveSessions) continue;
      if (filterLower) {
        const title = (t.title || `Task ${t.tid}`).toLowerCase();
        const ws = (t.workspace || "").toLowerCase();
        const proj = (t.projectPath || "").toLowerCase();
        if (
          !title.includes(filterLower) &&
          !ws.includes(filterLower) &&
          !proj.includes(filterLower)
        )
          continue;
      }
      const { tid } = t;
      if (tid === null) throw new Error(`Active task ${t.uuid} has no tid`);
      // Running: the agent is starting, working, waiting on something or
      // ending. Idle: it is the user's turn (including a pending question).
      const isRunning =
        !t.hasPendingQuestion &&
        (t.isProcessing ||
          t.status === "waiting" ||
          t.status === "sleeping" ||
          (t.alive && (t.ending || t.endRequested)) ||
          t.startingDraft);
      (isRunning ? running : idle).push({ ...t, tid });
    }
    idle.sort(compareTasksByAttention);
    running.sort(compareTasksByAttention);
    return { idle, running };
  }, [tasks, filterLower]);

  if (idle.length === 0 && running.length === 0) return null;

  return (
    <div class="active-sessions-columns">
      {(
        [
          ["Idle", idle, idleSessionsKey],
          ["Running", running, runningSessionsKey],
        ] as const
      ).map(
        ([title, sectionTasks, key]) =>
          sectionTasks.length > 0 && (
            <ActiveSessionsSection
              key={title}
              title={title}
              activeTasks={sectionTasks}
              collapsed={collapsed.has(key)}
              onToggleCollapsed={() => {
                onToggleCollapsed(key);
              }}
              readInputDraft={readInputDraft}
              workspaces={workspaces}
              getTaskHref={getTaskHref}
            />
          ),
      )}
    </div>
  );
}

function newTaskDisabledReason(
  ws: WorkspaceInfo,
  project: ProjectMatch["project"],
) {
  if (project.virtual && !project.exists)
    return "Project directory no longer exists";
  if (!workspaceAcceptsTasks(ws.name)) return BROWSE_ONLY_REASON;
  return null;
}

export function WelcomePage({
  readInputDraft,
  workspaces,
  tasksLoaded,
  onNavigateToProject,
  getProjectHref,
  getTaskHref,
  notices,
  onRefreshWorkspaces,
  scanState,
}: Props) {
  const tasks = useTaskIndex("catalog");
  ensureIconStyles();
  const [filter, setFilter] = useState(() =>
    typeof window === "undefined"
      ? ""
      : readWelcomeFilterHistoryValue(window.history.state),
  );
  const [collapsed, setCollapsed] = useState<Set<string | symbol>>(new Set());
  const { isOverlayOpen } = useOverlayOpen();
  const filterRef = useRef<HTMLInputElement>(null);
  const filterLower = filter.toLowerCase();

  function updateFilter(nextFilter: string) {
    setFilter(nextFilter);
    writeWelcomeFilterHistoryValue(nextFilter);
  }

  function toggleCollapsed(key: string | symbol) {
    setCollapsed((prev) => {
      const next = new Set(prev);
      if (next.has(key)) next.delete(key);
      else next.add(key);
      return next;
    });
  }

  // Type anywhere to focus the filter input
  useEffect(() => {
    const handler = (e: KeyboardEvent) => {
      if (isOverlayOpen() || isInteractiveTarget(e.target)) return;
      if (e.ctrlKey || e.metaKey || e.altKey) return;
      if (e.key.length !== 1) return;
      filterRef.current?.focus();
    };
    document.addEventListener("keydown", handler);
    return () => {
      document.removeEventListener("keydown", handler);
    };
  }, [isOverlayOpen]);

  const { filteredWorkspaces, filteredUngrouped } = useMemo(() => {
    // Build path → workspace+project index from the workspaces list
    const pathToProjectKeys = new Map<string, string[]>();
    const listedPairs = new Set<string>();
    for (const ws of workspaces) {
      for (const proj of ws.projects) {
        const key = projectKey(ws.name, proj.path);
        listedPairs.add(key);
        const list = pathToProjectKeys.get(proj.path);
        if (list) list.push(key);
        else pathToProjectKeys.set(proj.path, [key]);
      }
    }

    // Group tasks by workspace and project path.
    // Tasks with a stored workspace are pinned to that workspace.
    // Tasks without (importable/legacy) appear in all matching workspaces.
    const tasksByProject = new Map<string | symbol, TaskSummary[]>();
    for (const t of tasks.values()) {
      if (t.parentTid) continue;

      let placed = false;

      if (t.workspace && t.projectPath) {
        const key = projectKey(t.workspace, t.projectPath);
        if (listedPairs.has(key)) {
          const list = tasksByProject.get(key);
          if (list) list.push(t);
          else tasksByProject.set(key, [t]);
          placed = true;
        }
      } else if (t.projectPath) {
        // No workspace — resolve from project lists (may appear in multiple)
        const matches = pathToProjectKeys.get(t.projectPath);
        if (matches && matches.length > 0) {
          for (const key of matches) {
            const list = tasksByProject.get(key);
            if (list) list.push(t);
            else tasksByProject.set(key, [t]);
          }
          placed = true;
        }
      }

      if (!placed) {
        const list = tasksByProject.get(ungroupedKey);
        if (list) list.push(t);
        else tasksByProject.set(ungroupedKey, [t]);
      }
    }

    const projectStats = new Map<
      string | symbol,
      { tasks: TaskSummary[]; active: boolean; maxLastActive: number }
    >();
    for (const [key, projectTasks] of tasksByProject) {
      projectTasks.sort(
        (a, b) =>
          (b.lastActive ?? 0) - (a.lastActive ?? 0) ||
          (b.tid ?? 0) - (a.tid ?? 0),
      );
      let active = false;
      let maxLastActive = 0;
      for (const task of projectTasks) {
        if (!active && (task.isProcessing || task.alive)) active = true;
        const lastActive = task.lastActive ?? 0;
        if (lastActive > maxLastActive) maxLastActive = lastActive;
      }
      projectStats.set(key, { tasks: projectTasks, active, maxLastActive });
    }

    let filteredWorkspaces = workspaces
      .map((ws) => {
        const matchingProjects = (
          filterLower
            ? ws.projects.filter((p) =>
                p.name.toLowerCase().includes(filterLower),
              )
            : ws.projects
        )
          .map((project) => ({
            project,
            ...(projectStats.get(projectKey(ws.name, project.path)) || {
              tasks: [],
              active: false,
              maxLastActive: 0,
            }),
          }))
          .sort(compareProjectMatches);

        return { workspace: ws, projects: matchingProjects };
      })
      .filter(
        ({ workspace, projects }) =>
          projects.length > 0 || (!filterLower && workspace.name !== ""),
      );
    filteredWorkspaces = sortFilteredWorkspaceGroups(
      filteredWorkspaces,
      filterLower,
    );

    const ungrouped = projectStats.get(ungroupedKey)?.tasks || [];
    const filteredUngrouped = filterLower
      ? ungrouped.filter((t) =>
          (t.title || `Task ${t.tid}`).toLowerCase().includes(filterLower),
        )
      : ungrouped;

    return { filteredWorkspaces, filteredUngrouped };
  }, [workspaces, tasks, filterLower]);

  function handleFilterKeyDown(e: KeyboardEvent) {
    if (e.key === "Enter") {
      e.preventDefault();
      const firstWorkspace = filteredWorkspaces.find(
        ({ projects }) => projects.length > 0,
      );
      const firstProject = firstWorkspace?.projects[0];
      if (firstWorkspace && firstProject) {
        onNavigateToProject(
          firstWorkspace.workspace.name,
          firstProject.project.name,
        );
      }
    }
  }

  function renderTaskDot(t: TaskSummary) {
    const statusClass = catalogStatusClass(t);
    return (
      <TaskIcon
        workspace={t.workspace}
        projectPath={t.projectPath}
        taskType={t.taskType}
        class={statusClass || undefined}
      />
    );
  }

  return (
    <div class="welcome-page">
      <header class="welcome-page-header">
        <LogoBanner />
      </header>
      <NoticeBar notices={notices} />
      <div class="welcome-filter-row">
        <div class="welcome-filter-wrapper">
          <input
            ref={filterRef}
            class="text-input welcome-filter-input"
            type="text"
            placeholder="Filter projects..."
            value={filter}
            onInput={(e) => {
              updateFilter((e.target as HTMLInputElement).value);
            }}
            onKeyDown={handleFilterKeyDown}
          />
          {filter && (
            <button
              class="close-btn welcome-filter-clear"
              aria-label="Clear project filter"
              onClick={() => {
                updateFilter("");
              }}
            >
              <span
                class="action-icon"
                aria-hidden="true"
                dangerouslySetInnerHTML={{ __html: closeIcon }}
              />
            </button>
          )}
        </div>
        <RefreshWorkspacesButton
          onClick={onRefreshWorkspaces}
          scanState={scanState}
          label="Refresh project list"
        />
      </div>
      {!tasksLoaded && (
        <div class="welcome-tasks-loading" role="status">
          Loading tasks…
        </div>
      )}
      <ActiveSessions
        tasks={tasks}
        filter={filter}
        readInputDraft={readInputDraft}
        workspaces={workspaces}
        getTaskHref={getTaskHref}
        collapsed={collapsed}
        onToggleCollapsed={toggleCollapsed}
      />
      {filteredWorkspaces.map(({ workspace: ws, projects }) => {
        const isCollapsed = collapsed.has(ws.name);
        let discoveryMessage: string | undefined;
        switch (ws.discovery) {
          case "pending":
            discoveryMessage = "Scanning projects…";
            break;
          case "failed":
            discoveryMessage = "Project discovery failed";
            break;
          case "ready":
            if (ws.projects.length === 0)
              discoveryMessage = "No projects found";
            break;
        }
        return (
          <section class="workspace-group" key={ws.name}>
            <h2
              class="workspace-group-title"
              onClick={() => {
                toggleCollapsed(ws.name);
              }}
            >
              <DisclosureIcon
                class="workspace-group-chevron"
                open={!isCollapsed}
              />
              {ws.name || "Other locations"}
            </h2>
            {!isCollapsed && (
              <div class="project-cards">
                {projects.map(({ project: proj, tasks: projTasks }) => {
                  const disabledReason = newTaskDisabledReason(ws, proj);
                  return (
                    <div
                      class={`project-card${
                        proj.virtual ? " project-card-virtual" : ""
                      }`}
                      key={proj.path}
                    >
                      <div class="project-card-header">
                        <a
                          href={getProjectHref(ws.name, proj.name)}
                          class="project-card-title"
                          title={proj.name}
                        >
                          {(() => {
                            const slash = proj.name.lastIndexOf("/");
                            if (slash === -1) return proj.name;
                            return (
                              <>
                                <span class="project-card-prefix">
                                  {proj.name.slice(0, slash)}
                                </span>
                                <span class="project-card-leaf">
                                  /{proj.name.slice(slash + 1)}
                                </span>
                              </>
                            );
                          })()}
                        </a>
                        {disabledReason !== null ? (
                          <span
                            class="sidebar-new-btn"
                            aria-disabled="true"
                            title={disabledReason}
                          >
                            <span
                              class="action-icon"
                              aria-hidden="true"
                              dangerouslySetInnerHTML={iconHtml(plusIcon)}
                            />
                          </span>
                        ) : (
                          <a
                            class="sidebar-new-btn"
                            href={getProjectHref(ws.name, proj.name)}
                            title="New task"
                          >
                            <span
                              class="action-icon"
                              aria-hidden="true"
                              dangerouslySetInnerHTML={iconHtml(plusIcon)}
                            />
                          </a>
                        )}
                      </div>
                      <div class="project-card-sessions">
                        {projTasks.map((t) => (
                          <a
                            key={t.uuid}
                            href={taskPath(ws.name, proj.name, String(t.tid))}
                            class={`sidebar-item${
                              t.needsAttention ? " attention" : ""
                            }`}
                          >
                            {t.needsAttention ? (
                              <span
                                class="task-type-icon task-type-icon-check alive"
                                title={
                                  t.taskType &&
                                  `${t.taskType} — needs attention`
                                }
                              />
                            ) : (
                              renderTaskDot(t)
                            )}
                            <span
                              class="sidebar-label"
                              title={t.title || `Task ${t.tid}`}
                            >
                              {t.title || `Task ${t.tid}`}
                            </span>
                            {t.tid !== null && t.hasOrdinaryDraft && (
                              <DraftIndicator
                                tid={t.tid}
                                readInputDraft={readInputDraft}
                              />
                            )}
                          </a>
                        ))}
                        {tasksLoaded && projTasks.length === 0 && (
                          <div class="project-card-empty">No tasks yet</div>
                        )}
                      </div>
                    </div>
                  );
                })}
              </div>
            )}
            {!isCollapsed && discoveryMessage && (
              <div
                class="project-card-empty"
                role={ws.discovery === "pending" ? "status" : undefined}
              >
                {discoveryMessage}
              </div>
            )}
          </section>
        );
      })}
      {filteredUngrouped.length > 0 && (
        <section class="workspace-group">
          <h2
            class="workspace-group-title"
            onClick={() => {
              toggleCollapsed(ungroupedKey);
            }}
          >
            <DisclosureIcon
              class="workspace-group-chevron"
              open={!collapsed.has(ungroupedKey)}
            />
            Ungrouped
          </h2>
          {!collapsed.has(ungroupedKey) && (
            <div class="project-cards">
              <div class="project-card">
                <div class="project-card-header">
                  <span class="project-card-title">Legacy tasks</span>
                </div>
                <div class="project-card-sessions">
                  {filteredUngrouped.map((t) => (
                    <a
                      key={t.uuid}
                      href={getTaskHref(String(t.tid), t)}
                      class={`sidebar-item${
                        t.needsAttention ? " attention" : ""
                      }`}
                    >
                      {t.needsAttention ? (
                        <span
                          class="task-type-icon task-type-icon-check alive"
                          title={
                            t.taskType && `${t.taskType} — needs attention`
                          }
                        />
                      ) : (
                        renderTaskDot(t)
                      )}
                      <span
                        class="sidebar-label"
                        title={t.title || `Task ${t.tid}`}
                      >
                        {t.title || `Task ${t.tid}`}
                      </span>
                      {t.tid !== null && t.hasOrdinaryDraft && (
                        <DraftIndicator
                          tid={t.tid}
                          readInputDraft={readInputDraft}
                        />
                      )}
                    </a>
                  ))}
                </div>
              </div>
            </div>
          )}
        </section>
      )}
    </div>
  );
}
