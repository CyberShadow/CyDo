import { DraftIndicator } from "./TaskTypeIcon";
import type { TaskHref } from "../routing";
import { Modal } from "../overlay";
import { useState, useRef, useEffect, useMemo } from "preact/hooks";
import type { TaskState } from "../types";
import { taskDisplayTitle, type TaskSummary } from "../taskProjections";
import { useTaskIndex } from "../useTaskStore";
import {
  compareTasksByAttention,
  taskAttentionTier,
  TaskAttentionIcon,
} from "../taskAttention";
import {
  taskInProject,
  taskInWorkspace,
  type ScopeContext,
  type SearchScope,
} from "../taskScope";

const MAX_RESULTS = 99;
const INCLUDE_SUBTASKS_KEY = "searchIncludeSubtasks";

const INCLUDE_ARCHIVED_KEY = "searchIncludeArchived";
const SCOPE_KEY = "searchScope";

const scopeOptions = [
  { scope: "project", label: "Project", shortcut: "P" },
  { scope: "workspace", label: "Workspace", shortcut: "W" },
  { scope: "global", label: "Global", shortcut: "G" },
] as const;

interface Props {
  readInputDraft: (tid: number) => string;
  tasksLoaded: boolean;
  scopeContext: ScopeContext | null;
  onSelect: (tid: number) => void;
  onClose: () => void;
  getTaskHref: TaskHref;
}

function isPlainLeftClick(e: MouseEvent): boolean {
  return (
    e.button === 0 &&
    !e.defaultPrevented &&
    !e.metaKey &&
    !e.ctrlKey &&
    !e.shiftKey &&
    !e.altKey
  );
}

// Match the typed letter so that shortcuts follow the keyboard layout. Use the
// key position when Alt types a symbol (macOS) or the layout is not Latin.
function shortcutLetter(e: KeyboardEvent): string {
  return /^[a-z]$/i.test(e.key)
    ? e.key.toUpperCase()
    : e.code.replace(/^Key/, "");
}

export function selectSearchResults<
  TaskWithTid extends Pick<
    TaskState,
    | "tid"
    | "agent_session_id"
    | "title"
    | "status"
    | "serverDraft"
    | "parentTid"
    | "archived"
    | "workspace"
    | "projectPath"
  > & { tid: number; hasMessages: boolean },
>(
  sortedTasks: readonly TaskWithTid[],
  {
    query,
    includeSubtasks,
    includeArchived,
    scope,
    context,
  }: {
    query: string;
    includeSubtasks: boolean;
    includeArchived: boolean;
    scope: SearchScope;
    context: ScopeContext | null;
  },
): { shown: TaskWithTid[]; hiddenCount: number } {
  if (scope !== "global" && context === null)
    throw new Error("Scoped search requires a workspace");
  if (scope === "project" && context!.projectPath === null)
    throw new Error("Project search requires a project path");

  const trimmedQuery = query.trim();
  const q = trimmedQuery.toLowerCase();
  const exactTid = /^\d+$/.test(trimmedQuery) ? Number(trimmedQuery) : null;
  const exact: TaskWithTid[] = [];
  const shown: TaskWithTid[] = [];
  let total = 0;
  for (const task of sortedTasks) {
    if (
      task.tid === exactTid ||
      (trimmedQuery && task.agent_session_id === trimmedQuery)
    ) {
      exact.push(task);
      continue;
    }
    if (task.parentTid && !includeSubtasks) continue;
    if (task.archived && !includeArchived) continue;
    if (
      scope === "project" &&
      !taskInProject(task, context!.workspace, context!.projectPath!)
    )
      continue;
    if (
      scope === "workspace" &&
      !taskInWorkspace(task, context!.workspace, context!.workspaceProjectPaths)
    )
      continue;
    if (
      q &&
      !(
        taskDisplayTitle(task)?.toLowerCase().includes(q) ||
        String(task.tid).includes(q)
      )
    )
      continue;
    total++;
    if (shown.length < MAX_RESULTS) shown.push(task);
  }
  const results = [
    ...exact,
    ...shown.slice(0, Math.max(0, MAX_RESULTS - exact.length)),
  ];
  return { shown: results, hiddenCount: total + exact.length - results.length };
}

export function SearchPopup({
  tasksLoaded,
  scopeContext,
  onSelect,
  onClose,
  readInputDraft,
  getTaskHref,
}: Props) {
  const [query, setQuery] = useState("");
  const [selectedIdx, setSelectedIdx] = useState(0);
  const [includeSubtasks, setIncludeSubtasks] = useState(
    () => localStorage.getItem(INCLUDE_SUBTASKS_KEY) === "true",
  );
  const [includeArchived, setIncludeArchived] = useState(
    () => localStorage.getItem(INCLUDE_ARCHIVED_KEY) === "true",
  );
  const [scope, setScope] = useState<SearchScope>(() => {
    const saved = localStorage.getItem(SCOPE_KEY);
    return saved === "project" || saved === "workspace" ? saved : "global";
  });
  const [altHeld, setAltHeld] = useState(false);
  const inputRef = useRef<HTMLInputElement>(null);
  const listRef = useRef<HTMLDivElement>(null);

  const tasks = useTaskIndex("catalog");
  // Exclude virtual drafts from the searchable tasks.
  const sortedTasks = useMemo(
    () =>
      Array.from(tasks.values())
        .filter((t): t is TaskSummary & { tid: number } => t.tid !== null)
        .sort(compareTasksByAttention),
    [tasks],
  );

  const effectiveScope = !scopeContext
    ? "global"
    : scope === "project" && scopeContext.projectPath === null
      ? "workspace"
      : scope;
  const { shown, hiddenCount } = useMemo(
    () =>
      selectSearchResults(sortedTasks, {
        query,
        includeSubtasks,
        includeArchived,
        scope: effectiveScope,
        context: scopeContext,
      }),
    [
      sortedTasks,
      query,
      includeSubtasks,
      includeArchived,
      effectiveScope,
      scopeContext,
    ],
  );

  const sel = Math.min(selectedIdx, shown.length - 1);

  // The Alt keyup never arrives if the window loses focus while it is held.
  useEffect(() => {
    const releaseAlt = () => {
      setAltHeld(false);
    };
    window.addEventListener("blur", releaseAlt);
    return () => {
      window.removeEventListener("blur", releaseAlt);
    };
  }, []);

  useEffect(() => {
    const item = listRef.current?.children[sel];
    item?.scrollIntoView({ block: "nearest" });
  }, [sel, shown]);

  const toggleIncludeSubtasks = () => {
    const next = !includeSubtasks;
    localStorage.setItem(INCLUDE_SUBTASKS_KEY, String(next));
    setIncludeSubtasks(next);
    setSelectedIdx(0);
    inputRef.current?.focus();
  };

  const toggleIncludeArchived = () => {
    const next = !includeArchived;
    localStorage.setItem(INCLUDE_ARCHIVED_KEY, String(next));
    setIncludeArchived(next);
    setSelectedIdx(0);
    inputRef.current?.focus();
  };

  const chooseScope = (next: SearchScope) => {
    if (
      !scopeContext ||
      (next === "project" && scopeContext.projectPath === null)
    )
      return;
    localStorage.setItem(SCOPE_KEY, next);
    setScope(next);
    setSelectedIdx(0);
    inputRef.current?.focus();
  };

  const handlePopupKeyDown = (e: KeyboardEvent) => {
    if (e.key === "Alt") setAltHeld(true);
    if (e.altKey && !e.ctrlKey && !e.metaKey && !e.shiftKey) {
      const letter = shortcutLetter(e);
      const option = scopeOptions.find(({ shortcut }) => shortcut === letter);
      if (letter === "S") {
        e.preventDefault();
        toggleIncludeSubtasks();
        return;
      }
      if (letter === "A") {
        e.preventDefault();
        toggleIncludeArchived();
        return;
      }
      if (option) {
        e.preventDefault();
        chooseScope(option.scope);
        return;
      }
    }
  };

  const handleInputKeyDown = (e: KeyboardEvent) => {
    if (e.key === "ArrowDown") {
      e.preventDefault();
      setSelectedIdx((i) => Math.min(i + 1, Math.max(0, shown.length - 1)));
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      setSelectedIdx((i) => Math.max(Math.min(i, shown.length - 1) - 1, 0));
    } else if (
      (e.key === "PageDown" || e.key === "PageUp") &&
      !e.altKey &&
      !e.ctrlKey &&
      !e.metaKey &&
      !e.shiftKey
    ) {
      e.preventDefault();
      if (shown.length === 0) return;
      const list = listRef.current!;
      const rowHeight = list.children[0]!.getBoundingClientRect().height;
      const step =
        rowHeight > 0
          ? Math.max(1, Math.floor(list.clientHeight / rowHeight))
          : 1;
      const dir = e.key === "PageDown" ? 1 : -1;
      const next = Math.max(0, Math.min(sel + dir * step, shown.length - 1));
      if (next !== sel) {
        list.scrollTop = Math.max(0, list.scrollTop + (next - sel) * rowHeight);
        setSelectedIdx(next);
      }
    } else if (e.key === "Enter" && shown.length > 0) {
      e.preventDefault();
      onSelect(shown[sel]!.tid);
      onClose();
    }
  };

  return (
    <Modal
      class={`search-popup${altHeld ? " alt-held" : ""}`}
      aria-label="Search sessions"
      onClose={onClose}
      onFocusOut={(e) => {
        if (!e.currentTarget.contains(e.relatedTarget as Node | null)) {
          setAltHeld(false);
        }
      }}
      onKeyDown={handlePopupKeyDown}
      onKeyUp={(e) => {
        if (e.key === "Alt") setAltHeld(false);
      }}
    >
      <input
        ref={inputRef}
        autofocus
        class="search-input"
        type="text"
        placeholder="Search sessions..."
        value={query}
        onInput={(e) => {
          setQuery(e.currentTarget.value);
          setSelectedIdx(0);
        }}
        onKeyDown={handleInputKeyDown}
      />
      <div class="search-results" ref={listRef}>
        {shown.map((t, i) => {
          const tier = taskAttentionTier(t);
          return (
            <a
              key={t.uuid}
              href={getTaskHref(String(t.tid), t)}
              class={`search-result-item${i === sel ? " selected" : ""}${tier ? ` ${tier}` : ""}`}
              onClick={(e: MouseEvent) => {
                if (!isPlainLeftClick(e)) return;
                e.preventDefault();
                onSelect(t.tid);
                onClose();
              }}
              onMouseMove={() => {
                setSelectedIdx(i);
              }}
            >
              <TaskAttentionIcon task={t} />
              <span class="search-result-title">
                {taskDisplayTitle(t) || `Task ${t.tid}`}
              </span>
              {t.hasOrdinaryDraft && (
                <DraftIndicator tid={t.tid} readInputDraft={readInputDraft} />
              )}
              {t.archived && (
                <span
                  class="task-type-icon task-type-icon-archive search-result-archived"
                  title="Archived"
                />
              )}
              {t.workspace && (
                <span class="search-result-meta">{t.workspace}</span>
              )}
            </a>
          );
        })}
        {hiddenCount > 0 && (
          <div class="search-more">…and {hiddenCount} more</div>
        )}
        {shown.length === 0 && (
          <div class="search-no-results">
            {tasksLoaded
              ? "No matching sessions"
              : "More sessions are loading…"}
          </div>
        )}
      </div>
      <div class="search-footer">
        <div class="search-options">
          <label class="search-option" title="Include sub-tasks (Alt+S)">
            <input
              type="checkbox"
              class="checkbox"
              checked={includeSubtasks}
              onChange={toggleIncludeSubtasks}
            />
            <span>
              Include <span class="search-mnemonic">s</span>
              ub-tasks
            </span>
          </label>
          <label class="search-option" title="Include archived (Alt+A)">
            <input
              type="checkbox"
              class="checkbox"
              checked={includeArchived}
              onChange={toggleIncludeArchived}
            />
            <span>
              Include <span class="search-mnemonic">a</span>
              rchived
            </span>
          </label>
        </div>
        {scopeContext && (
          <div class="search-scope" role="group" aria-label="Search scope">
            {scopeOptions.map(({ scope, label, shortcut }) => (
              <button
                key={scope}
                type="button"
                class="btn"
                aria-pressed={effectiveScope === scope}
                disabled={
                  scope === "project" && scopeContext.projectPath === null
                }
                title={`${label} (Alt+${shortcut})`}
                onClick={() => {
                  chooseScope(scope);
                }}
              >
                <span class="search-mnemonic">{label[0]}</span>
                {label.slice(1)}
              </button>
            ))}
          </div>
        )}
      </div>
    </Modal>
  );
}
