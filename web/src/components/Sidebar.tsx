const resourceIcons = {
  claude_subagent: "subtasks",
  claude_pre_undo: "archive",
  codex_thread: "conversation",
  copilot_subagent: "work",
  agy_subagent: "subtasks",
  opencode_session: "subtasks",
} as const;

import { DraftIndicator } from "./TaskTypeIcon";
import { createContext } from "preact";
import type { AgentUsageMessage, UiConfig } from "../protocol";
import { AccountUsage } from "./AccountUsage";
import { buildTree, flattenTree, projectSidebarTasks } from "../sidebarLayout";
import { memo } from "preact/compat";
import {
  useCallback,
  useContext,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "preact/hooks";
import {
  captureSidebarScroll,
  revealSidebarSelection,
} from "../sidebarScroll.js";
import { parseTaskId, type TaskHref } from "../routing";
import { useTaskRoutes } from "./TaskLink";
import { useTaskIndex, useTidProjection } from "../useTaskStore";
import {
  attentionTids,
  sidebarRow,
  taskUsageModel,
  taskUsageAgent,
  type AttentionKey,
} from "../taskProjections";
import { ensureIconStyles } from "./TaskTypeIcon";
import { isPlainLeftClick } from "../utils";
import relSubtaskIcon from "../icons/rel-subtask.svg?raw";
import relForkIcon from "../icons/rel-fork.svg?raw";
import relUndoBackupIcon from "../icons/rel-undo-backup.svg?raw";
import relNativeSubagentIcon from "../icons/rel-native-subagent.svg?raw";
import relContinuationIcon from "../icons/rel-continuation.svg?raw";
import cydoIcon from "../icons/cydo.svg?raw";

export {
  buildTree,
  flattenTree,
  flatTaskOrder,
  type FlatItem,
  type SidebarTask,
} from "../sidebarLayout";

const relationIcons: Record<string, string> = {
  subtask: relSubtaskIcon,
  fork: relForkIcon,
  "undo-backup": relUndoBackupIcon,
  "native-subagent": relNativeSubagentIcon,
  continuation: relContinuationIcon,
};

function toMaskUri(raw: string): string {
  const mask = raw.replace(/currentColor/g, "black");
  return `url("data:image/svg+xml,${encodeURIComponent(mask)}")`;
}

let relationStylesInjected = false;
function ensureRelationIconStyles() {
  if (relationStylesInjected) return;
  relationStylesInjected = true;
  const rules = Object.entries(relationIcons)
    .map(([name, raw]) => {
      const uri = toMaskUri(raw);
      return `.relation-icon-${CSS.escape(
        name,
      )}{mask-image:${uri};-webkit-mask-image:${uri}}`;
    })
    .join("\n");
  const style = document.createElement("style");
  style.textContent = rules;
  document.head.appendChild(style);
}

const ROW_HEIGHT = 31;
const COL_WIDTH = 20;
const LINE_X = 8;
const JUNCTION_Y = ROW_HEIGHT / 2;

export function shouldHandleSidebarAltArchive(
  altKey: boolean,
  hasArchiveHandler: boolean,
  archiving: boolean,
): boolean {
  return altKey && hasArchiveHandler && !archiving;
}

function TreeGuide({ hasLine }: { hasLine: boolean }) {
  return (
    <svg
      viewBox={`0 0 ${COL_WIDTH} ${ROW_HEIGHT}`}
      width={COL_WIDTH}
      height={ROW_HEIGHT}
    >
      {hasLine && (
        <line
          x1={LINE_X + 0.5}
          y1={0}
          x2={LINE_X + 0.5}
          y2={ROW_HEIGHT}
          stroke="var(--border)"
          stroke-width={1}
        />
      )}
    </svg>
  );
}

function TreeJunction({
  isLast,
  relationType,
}: {
  isLast: boolean;
  relationType?: string;
}) {
  const hasIcon = relationType != null && relationType in relationIcons;
  return (
    <span
      style={{
        position: "relative",
        width: COL_WIDTH,
        height: ROW_HEIGHT,
        flexShrink: 0,
      }}
    >
      <svg
        viewBox={`0 0 ${COL_WIDTH} ${ROW_HEIGHT}`}
        width={COL_WIDTH}
        height={ROW_HEIGHT}
        style={{ position: "absolute", top: 0, left: 0 }}
      >
        <line
          x1={LINE_X + 0.5}
          y1={0}
          x2={LINE_X + 0.5}
          y2={isLast ? JUNCTION_Y : ROW_HEIGHT}
          stroke="var(--border)"
          stroke-width={1}
        />
        <line
          x1={LINE_X + 0.5}
          y1={JUNCTION_Y}
          x2={COL_WIDTH}
          y2={JUNCTION_Y}
          stroke="var(--border)"
          stroke-width={1}
        />
      </svg>
      {hasIcon && (
        <span
          class={`relation-icon relation-icon-${relationType}`}
          style={{
            position: "absolute",
            left: LINE_X - 7,
            top: "50%",
            transform: "translateY(-50%)",
          }}
          title={relationType}
        />
      )}
    </span>
  );
}

function TreeConnectors({
  depth,
  guides,
  relationType,
}: {
  depth: number;
  guides: number;
  relationType?: string;
}) {
  if (depth === 0) return null;
  return (
    <span class="tree-connectors">
      {Array.from({ length: depth - 1 }, (_, i) => (
        <TreeGuide key={i} hasLine={(guides & (1 << i)) !== 0} />
      ))}
      <TreeJunction
        isLast={(guides & (1 << (depth - 1))) === 0}
        relationType={relationType}
      />
    </span>
  );
}

type EdgeGlow = "none" | "attention" | "asking";

export type GlobalAttention = "question" | "attention" | null;

export function computeGlobalAttention(
  tasks: Iterable<
    Pick<AttentionKey, "projectPath" | "hasPendingQuestion" | "needsAttention">
  >,
  excludedProjectPath?: string,
): GlobalAttention {
  let result: GlobalAttention = null;
  for (const task of tasks) {
    if (
      excludedProjectPath !== undefined &&
      task.projectPath === excludedProjectPath
    )
      continue;
    if (task.hasPendingQuestion) return "question";
    if (task.needsAttention) result = "attention";
  }
  return result;
}

// --- Memoized sidebar item ---

const SidebarItem = memo(function SidebarItem({
  id,
  depth,
  guides,
  relationType,
  tid,
  summaryDraftTid,
  readInputDraft,
  summaryTitle,
  summaryStatusClass,
  summaryIconName,
  summaryHasPendingQuestion,
  isArchive,
  isActive,
  hasAttention,
  href,
  selectId,
  onSelect,
  onArchive,
}: {
  id: string;
  depth: number;
  guides: number;
  relationType?: string;
  tid: number;
  summaryDraftTid?: number;
  readInputDraft: (tid: number) => string;
  summaryTitle?: string;
  summaryStatusClass?: string;
  summaryIconName?: string;
  summaryHasPendingQuestion?: boolean;
  isArchive: boolean;
  isActive: boolean;
  hasAttention: boolean;
  href: string;
  selectId?: string;
  onSelect: (id: string) => void;
  onArchive?: (tid: number) => void;
}) {
  const row = useTidProjection(
    summaryTitle === undefined ? tid : null,
    sidebarRow,
  );
  const draftTid = row?.hasOrdinaryDraft ? tid : summaryDraftTid;
  const { taskTypes } = useTaskRoutes();
  const title = summaryTitle ?? (row?.title || `Task ${tid}`);
  const statusClass = summaryStatusClass ?? row?.statusClass;
  const hasPendingQuestion =
    summaryHasPendingQuestion ?? row?.hasPendingQuestion;
  const taskType = row?.taskType;
  const archiving = !!row?.archiving;
  const iconName = row?.resourceKind
    ? resourceIcons[row.resourceKind]
    : row
      ? (taskTypes.find((type) => type.name === row.taskType)?.icon ??
        row.taskType)
      : summaryIconName;
  const treeConnectors = (
    <TreeConnectors
      depth={depth}
      guides={guides}
      relationType={isArchive ? undefined : relationType}
    />
  );

  if (isArchive) {
    return (
      <a
        href={href}
        class={`sidebar-item sidebar-archive-node${isActive ? " active" : ""}${
          depth === 0 ? " top-level" : ""
        }`}
        data-tid={id}
        onClick={(e: MouseEvent) => {
          if (!isPlainLeftClick(e)) return;
          onSelect(id);
        }}
      >
        {treeConnectors}
        <span
          class={`task-type-icon ${
            title.startsWith("Import")
              ? "task-type-icon-import"
              : "task-type-icon-archive"
          }`}
        />
        <span class="sidebar-label">{title}</span>
      </a>
    );
  }

  return (
    <a
      href={href}
      class={`sidebar-item${isActive ? " active" : ""}${
        hasPendingQuestion ? " asking" : hasAttention ? " attention" : ""
      }${depth === 0 ? " top-level" : ""}${
        selectId !== undefined ? " sidebar-subtasks-summary" : ""
      }`}
      data-tid={id}
      onClick={(e: MouseEvent) => {
        if (
          selectId === undefined &&
          shouldHandleSidebarAltArchive(
            e.altKey,
            !!onArchive && !!row?.canManage,
            archiving,
          )
        ) {
          e.preventDefault();
          onArchive?.(parseInt(id, 10));
          return;
        }
        if (!isPlainLeftClick(e)) return;
        onSelect(selectId ?? id);
      }}
    >
      {treeConnectors}
      {statusClass === "paused" ? (
        <span
          class="task-type-icon task-type-icon-pause paused"
          title="Paused"
        />
      ) : archiving ? (
        <span
          class="task-type-icon spinner"
          title={taskType && `${taskType} — archiving`}
        />
      ) : statusClass === "starting" ? (
        <span class="task-type-icon spinner" title="Starting…" />
      ) : hasPendingQuestion ? (
        <span
          class="task-type-icon task-type-icon-question asking"
          title={taskType && `${taskType} — asking a question`}
        />
      ) : hasAttention ? (
        <span
          class="task-type-icon task-type-icon-check alive"
          title={taskType && `${taskType} — needs attention`}
        />
      ) : iconName ? (
        <span
          title={taskType}
          class={`task-type-icon task-type-icon-${iconName}${
            statusClass ? ` ${statusClass}` : ""
          }`}
        />
      ) : (
        <span
          title={taskType}
          class={`task-type-icon task-type-icon-dot${
            statusClass ? ` ${statusClass}` : ""
          }`}
        />
      )}
      <span
        class={`sidebar-label${statusClass === "draft" ? " draft-label" : ""}`}
        title={title}
      >
        {title}
      </span>
      {draftTid !== undefined && (
        <DraftIndicator tid={draftTid} readInputDraft={readInputDraft} />
      )}
    </a>
  );
});

// --- Sidebar component ---

interface Props {
  readInputDraft: (tid: number) => string;
  activeWorkspace?: string | null;
  activeProjectPath?: string | null;
  tasksLoading: boolean;
  activeTaskId: string | null;
  /**
   * The selection change in this render came from a backend focus_hint.
   * Reveal it only when the old selection was visible or the list is newly
   * shown or has no previous selection row.
   */
  automaticSelection: boolean;
  /**
   * The mobile drawer is open. Opening it reveals the selection even when the
   * browser coalesces the CSS hide and show that the layout observer relies on.
   */
  drawerOpen: boolean;
  onSelectTask: (id: string) => void;
  onNewTask?: () => void;
  newTaskHref?: string;
  showBackButton?: boolean;
  onBack?: () => void;
  backHref?: string;
  projectName?: string;
  projectHref?: string;
  getTaskHref: TaskHref;
  onOpenSearch?: () => void;
  onArchive?: (tid: number) => void;
  ui?: UiConfig;
}

export const AgentUsageContext = createContext<
  Readonly<Record<string, AgentUsageMessage>>
>({});

function SidebarAccountUsage({
  activeTaskId,
  ui,
}: Pick<Props, "activeTaskId" | "ui">) {
  const agentUsage = useContext(AgentUsageContext);
  const usageAgent = useTidProjection(
    parseTaskId(activeTaskId),
    taskUsageAgent,
  );
  const usageModel = useTidProjection(
    parseTaskId(activeTaskId),
    taskUsageModel,
  );
  return (
    <AccountUsage
      accountUsage={usageAgent ? agentUsage[usageAgent] : undefined}
      usageModel={usageModel ?? ""}
      ui={ui}
    />
  );
}

export const Sidebar = memo(function Sidebar({
  readInputDraft,
  activeWorkspace = null,
  activeProjectPath = null,
  tasksLoading,
  activeTaskId,
  automaticSelection,
  drawerOpen,
  onSelectTask,
  onNewTask,
  newTaskHref,
  showBackButton,
  onBack,
  backHref,
  projectName,
  projectHref,
  getTaskHref,
  onOpenSearch,
  onArchive,
  ui,
}: Props) {
  const structure = useTaskIndex("sidebar");
  const draftTids = useMemo(
    () =>
      new Set(
        Array.from(structure.values())
          .filter((task) => task.hasOrdinaryDraft)
          .map((task) => task.tid),
      ),
    [structure],
  );
  const attentionIndex = useTaskIndex("attention");
  const attention = useMemo(
    () => attentionTids(attentionIndex.values()),
    [attentionIndex],
  );
  const asking = useMemo(() => {
    const tids = new Set<number>();
    for (const task of attentionIndex.values()) {
      if (task.tid !== null && task.hasPendingQuestion) tids.add(task.tid);
    }
    return tids;
  }, [attentionIndex]);
  const globalAttention = useMemo(
    () =>
      activeProjectPath
        ? computeGlobalAttention(attentionIndex.values(), activeProjectPath)
        : null,
    [attentionIndex, activeProjectPath],
  );
  const config = ui?.sidebar;
  const newestFirst = config?.order === "newest_first";
  const tree = useMemo(
    () =>
      buildTree(
        projectSidebarTasks(structure, activeWorkspace, activeProjectPath),
        config,
      ),
    [structure, activeWorkspace, activeProjectPath, config],
  );
  const flatItems = useMemo(
    () => flattenTree(tree, activeTaskId, tasksLoading, newestFirst),
    [tree, activeTaskId, tasksLoading, newestFirst],
  );
  const listRef = useRef<HTMLDivElement>(null);

  // Stable callback via ref — survives parent re-renders
  const onSelectRef = useRef(onSelectTask);
  onSelectRef.current = onSelectTask;
  const handleSelect = useCallback((id: string) => {
    onSelectRef.current(id);
  }, []);

  const onArchiveRef = useRef(onArchive);
  onArchiveRef.current = onArchive;
  const handleArchive = useCallback((tid: number) => {
    onArchiveRef.current?.(tid);
  }, []);

  // Ensure icon styles are injected once
  ensureIconStyles();
  ensureRelationIconStyles();

  const drawerWasOpen = useRef(false);
  const hasNewTask = onNewTask !== undefined;
  const rendered = useMemo(() => {
    const ids = new Set<string | null>();
    for (const item of flatItems) {
      if (item.kind === "ordinary") ids.add(item.id);
    }
    if (hasNewTask) ids.add(null);
    return ids;
  }, [flatItems, hasNewTask]);
  const minExtent = captureSidebarScroll(
    listRef.current,
    activeTaskId,
    automaticSelection,
    rendered,
  );
  useLayoutEffect(() => {
    const openingDrawer = drawerOpen && !drawerWasOpen.current;
    drawerWasOpen.current = drawerOpen;
    revealSidebarSelection(
      listRef.current!,
      openingDrawer ? Infinity : minExtent,
    );
  });
  useLayoutEffect(() => {
    const list = listRef.current!;
    const isLaidOut = () => list.getBoundingClientRect().height > 0;
    let wasLaidOut = isLaidOut();
    // CSS can hide and show the list without committing Sidebar.
    const observer = new ResizeObserver(() => {
      const laidOut = isLaidOut();
      if (laidOut && !wasLaidOut) revealSidebarSelection(list, Infinity);
      wasLaidOut = laidOut;
    });
    observer.observe(list);
    return () => {
      observer.disconnect();
    };
  }, []);

  // Track off-screen attention/asking items for edge glow indicators.
  const [glowAbove, setGlowAbove] = useState<EdgeGlow>("none");
  const [glowBelow, setGlowBelow] = useState<EdgeGlow>("none");

  useEffect(() => {
    const container = listRef.current;
    if (!container) return;

    const attentionEls = container.querySelectorAll<HTMLElement>(
      ".sidebar-item.attention, .sidebar-item.asking",
    );

    if (attentionEls.length === 0) {
      setGlowAbove("none");
      setGlowBelow("none");
      return;
    }

    type EntryState = {
      above: boolean;
      isAsking: boolean;
      isIntersecting: boolean;
    };
    const stateMap = new Map<Element, EntryState>();

    const updateGlow = () => {
      let above: EdgeGlow = "none";
      let below: EdgeGlow = "none";
      for (const [, s] of stateMap) {
        if (s.isIntersecting) continue;
        if (s.above) {
          if (s.isAsking) above = "asking";
          else if (above === "none") above = "attention";
        } else {
          if (s.isAsking) below = "asking";
          else if (below === "none") below = "attention";
        }
      }
      setGlowAbove(above);
      setGlowBelow(below);
    };

    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          const isAsking = entry.target.classList.contains("asking");
          let above = false;
          if (!entry.isIntersecting && entry.rootBounds) {
            // Compare actual pixel positions: above means item's bottom edge
            // is above the container's top edge.
            above = entry.boundingClientRect.bottom < entry.rootBounds.top + 1;
          }
          stateMap.set(entry.target, {
            isIntersecting: entry.isIntersecting,
            above,
            isAsking,
          });
        }
        updateGlow();
      },
      { root: container, threshold: 0 },
    );

    for (const el of attentionEls) {
      stateMap.set(el, {
        isIntersecting: true,
        above: false,
        isAsking: el.classList.contains("asking"),
      });
      observer.observe(el);
    }

    return () => {
      observer.disconnect();
    };
  }, [flatItems, attention, asking, newestFirst]);

  return (
    <div class="sidebar">
      <div class="sidebar-header">
        <div class="sidebar-header-left">
          {showBackButton && onBack && backHref && (
            <a
              href={backHref}
              class={`sidebar-back-btn${globalAttention ? ` has-${globalAttention}` : ""}`}
              title={
                globalAttention === "question"
                  ? "Home — sessions need an answer (Ctrl+Shift+H)"
                  : globalAttention === "attention"
                    ? "Home — sessions need attention (Ctrl+Shift+H)"
                    : "Home (Ctrl+Shift+H)"
              }
            >
              {globalAttention === "question" ? (
                <span class="task-type-icon task-type-icon-question asking" />
              ) : globalAttention === "attention" ? (
                <span class="task-type-icon task-type-icon-check alive" />
              ) : (
                <span
                  class="action-icon"
                  dangerouslySetInnerHTML={{ __html: cydoIcon }}
                />
              )}
            </a>
          )}
        </div>
        {projectHref ? (
          <a
            href={projectHref}
            class="sidebar-title"
            title={projectName || "Tasks"}
            onClick={(e: MouseEvent) => {
              if (!isPlainLeftClick(e)) return;
              onNewTask?.();
            }}
          >
            {(() => {
              const name = projectName || "Tasks";
              const slash = name.lastIndexOf("/");
              if (slash === -1) return name;
              return (
                <>
                  <span class="sidebar-title-prefix">
                    {name.slice(0, slash)}
                  </span>
                  <span class="sidebar-title-leaf">
                    /{name.slice(slash + 1)}
                  </span>
                </>
              );
            })()}
          </a>
        ) : (
          <span class="sidebar-title" title={projectName || "Tasks"}>
            {(() => {
              const name = projectName || "Tasks";
              const slash = name.lastIndexOf("/");
              if (slash === -1) return name;
              return (
                <>
                  <span class="sidebar-title-prefix">
                    {name.slice(0, slash)}
                  </span>
                  <span class="sidebar-title-leaf">
                    /{name.slice(slash + 1)}
                  </span>
                </>
              );
            })()}
          </span>
        )}
        <div class="sidebar-header-right">
          {onOpenSearch && (
            <button
              class="sidebar-search-btn"
              onClick={onOpenSearch}
              title="Search (Ctrl+K)"
            >
              <svg
                width="14"
                height="14"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="2.5"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <circle cx="11" cy="11" r="8" />
                <line x1="21" y1="21" x2="16.65" y2="16.65" />
              </svg>
            </button>
          )}
        </div>
      </div>
      <SidebarAccountUsage activeTaskId={activeTaskId} ui={ui} />
      <div
        class="sidebar-list-wrapper"
        data-glow-above={glowAbove === "none" ? undefined : glowAbove}
        data-glow-below={glowBelow === "none" ? undefined : glowBelow}
      >
        <div
          class={`sidebar-list${newestFirst ? " newest-first" : ""}`}
          ref={listRef}
        >
          {onNewTask && (
            <a
              href={newTaskHref}
              class={`sidebar-item sidebar-new-task${
                activeTaskId === null ? " active" : ""
              }`}
              title="New Task (Ctrl+Shift+O)"
              onClick={(e: MouseEvent) => {
                if (!isPlainLeftClick(e)) return;
                onNewTask();
              }}
            >
              <span class="task-type-icon task-type-icon-plus" />
              <span class="sidebar-label">New Task</span>
            </a>
          )}
          {(newestFirst ? flatItems : [...flatItems].reverse()).map((item) => {
            if (item.kind === "loading") {
              return (
                <div key={item.key} class="sidebar-loading-item">
                  <TreeConnectors depth={item.depth} guides={item.guides} />
                  <span class="sidebar-loading-label">(loading…)</span>
                </div>
              );
            }
            return (
              <SidebarItem
                key={item.id}
                id={item.id}
                depth={item.depth}
                guides={item.guides}
                relationType={item.relationType}
                tid={item.tid}
                readInputDraft={readInputDraft}
                summaryDraftTid={item.attentionTids?.find((tid) =>
                  draftTids.has(tid),
                )}
                summaryTitle={item.summary?.title}
                summaryStatusClass={item.summary?.statusClass}
                summaryIconName={item.summary?.iconName}
                summaryHasPendingQuestion={item.attentionTids?.some((tid) =>
                  asking.has(tid),
                )}
                isArchive={item.isArchive}
                isActive={item.id === activeTaskId}
                hasAttention={
                  item.attentionTids
                    ? item.attentionTids.some((tid) => attention.has(tid))
                    : attention.has(item.tid)
                }
                href={getTaskHref(item.selectId ?? item.id, item.routeTask)}
                selectId={item.selectId}
                onSelect={handleSelect}
                onArchive={onArchive ? handleArchive : undefined}
              />
            );
          })}
        </div>
      </div>
    </div>
  );
});
