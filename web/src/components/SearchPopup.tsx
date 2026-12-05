import { useOverlay } from "../overlay";
import {
  useState,
  useRef,
  useEffect,
  useLayoutEffect,
  useMemo,
} from "preact/hooks";
import type { TaskState } from "../types";
import type { TypeInfo } from "../useSessionManager";
import {
  compareTasksByAttention,
  taskAttentionTier,
  TaskAttentionIcon,
  type TaskWithTid,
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
  tasks: Map<string, TaskState>;
  tasksLoaded: boolean;
  scopeContext: ScopeContext | null;
  onSelect: (tid: number) => void;
  onClose: () => void;
  taskTypes: TypeInfo[];
  getTaskHref: (tid: number) => string;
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

export function selectSearchResults(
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

  const q = query.toLowerCase();
  const exactTid = /^\d+$/.test(query) ? Number(query) : null;
  let exact: TaskWithTid | undefined;
  const shown: TaskWithTid[] = [];
  let total = 0;
  for (const task of sortedTasks) {
    if (task.tid === exactTid) {
      exact = task;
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
      !(task.title?.toLowerCase().includes(q) || String(task.tid).includes(q))
    )
      continue;
    total++;
    if (shown.length < MAX_RESULTS) shown.push(task);
  }
  if (exact) {
    shown.unshift(exact);
    total++;
    if (shown.length > MAX_RESULTS) shown.pop();
  }
  return { shown, hiddenCount: total - shown.length };
}

export function SearchPopup({
  tasks,
  tasksLoaded,
  scopeContext,
  onSelect,
  onClose,
  taskTypes,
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
  const overlayRef = useOverlay();
  const inputRef = useRef<HTMLInputElement>(null);
  const listRef = useRef<HTMLDivElement>(null);

  // Exclude virtual drafts from the searchable tasks.
  const sortedTasks = useMemo(
    () =>
      Array.from(tasks.values())
        .filter((t): t is TaskWithTid => t.tid !== null)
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

  // Move focus before the browser dispatches any queued key event.
  useLayoutEffect(() => {
    inputRef.current?.focus();
  }, []);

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
      const option = scopeOptions.find(
        ({ shortcut }) => e.code === `Key${shortcut}`,
      );
      if (e.code === "KeyS") {
        e.preventDefault();
        toggleIncludeSubtasks();
        return;
      }
      if (e.code === "KeyA") {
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

    if (e.key === "Escape") {
      // Search owns Escape so overlays underneath do not close too.
      e.stopPropagation();
      onClose();
    }
  };

  const handleInputKeyDown = (e: KeyboardEvent) => {
    if (e.key === "ArrowDown") {
      e.preventDefault();
      setSelectedIdx((i) => Math.min(i + 1, Math.max(0, shown.length - 1)));
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      setSelectedIdx((i) => Math.max(Math.min(i, shown.length - 1) - 1, 0));
    } else if (e.key === "Enter" && shown.length > 0) {
      e.preventDefault();
      onSelect(shown[sel]!.tid);
      onClose();
    }
  };

  return (
    <div class="search-overlay" onClick={onClose} ref={overlayRef}>
      <div
        class={`search-popup${altHeld ? " alt-held" : ""}`}
        onKeyDown={handlePopupKeyDown}
        onKeyUp={(e) => {
          if (e.key === "Alt") setAltHeld(false);
        }}
        onClick={(e) => {
          e.stopPropagation();
        }}
      >
        <input
          ref={inputRef}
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
                href={getTaskHref(t.tid)}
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
                <TaskAttentionIcon task={t} taskTypes={taskTypes} />
                <span class="search-result-title">
                  {t.title || `Task ${t.tid}`}
                </span>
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
      </div>
    </div>
  );
}
