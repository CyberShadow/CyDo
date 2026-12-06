import type { TypeInfo } from "./useSessionManager";
import type { SidebarUiConfig } from "./protocol";
import { computeStatusClass } from "./taskStatus";

export interface SidebarTask {
  tid: number;
  lastActive?: number;
  alive: boolean;
  canKill: boolean;
  resumable: boolean;
  isProcessing: boolean;
  ending?: boolean;
  endRequested?: boolean;
  title?: string;
  parentTid?: number;
  childCount: number;
  relationType?: string;
  status?: string;
  archived?: boolean;
  archiving?: boolean;
  isArchiveNode?: boolean;
  taskType?: string;
  hasPendingQuestion?: boolean;
  hasMessages?: boolean;
}

interface TreeNode {
  id: string;
  task: SidebarTask;
  children: TreeNode[];
  knownChildCount: number;
}

// Walk the expanded tree so keyboard navigation can reach hidden tasks.
// Summary rows select their parent and are omitted from this order.
export function flatTaskOrder(
  tasks: SidebarTask[],
  config?: SidebarUiConfig,
): string[] {
  const ids: string[] = [];
  function walk(nodes: TreeNode[]) {
    for (const n of nodes) {
      ids.push(n.id);
      walk(n.children);
    }
  }
  walk(buildTree(tasks, config));
  return ids;
}

function insertArchiveNodes(nodes: TreeNode[]): TreeNode[] {
  return nodes.map((node) => {
    const processed = insertArchiveNodes(node.children);
    const archived = processed.filter((c) => c.task.archived);
    const active = processed.filter((c) => !c.task.archived);
    if (archived.length === 0) {
      return { ...node, children: active };
    }
    const archiveNode: TreeNode = {
      id: `archive:${node.task.tid}`,
      task: {
        tid: 0,
        alive: false,
        canKill: false,
        resumable: false,
        isProcessing: false,
        title: "Archive",
        childCount: 0,
        status: "completed",
        isArchiveNode: true,
      },
      children: archived,
      knownChildCount: 0,
    };
    return { ...node, children: [archiveNode, ...active] };
  });
}

export function buildTree(
  tasks: SidebarTask[],
  config?: SidebarUiConfig,
): TreeNode[] {
  const tidSet = new Set(tasks.map((t) => t.tid));
  const childMap = new Map<number, SidebarTask[]>();
  const roots: SidebarTask[] = [];

  for (const t of tasks) {
    if (t.parentTid && tidSet.has(t.parentTid)) {
      const children = childMap.get(t.parentTid) || [];
      children.push(t);
      childMap.set(t.parentTid, children);
    } else {
      roots.push(t);
    }
  }

  function toNodes(list: SidebarTask[]): TreeNode[] {
    return list.map((t) => {
      const children = childMap.get(t.tid) || [];
      return {
        id: String(t.tid),
        task: t,
        children: toNodes(children),
        knownChildCount: children.length,
      };
    });
  }

  let tree = toNodes(roots);
  // Sort real siblings before grouping so archived descendants count
  // toward their ancestors and the synthetic groups keep their positions.
  if (config?.sort === "activity") sortByActivity(tree);
  tree = insertArchiveNodes(tree);

  // Handle archived roots
  const archivedRoots = tree.filter((n) => n.task.archived);
  const activeRoots = tree.filter((n) => !n.task.archived);
  if (archivedRoots.length > 0) {
    const archiveRoot: TreeNode = {
      id: "archive",
      task: {
        tid: 0,
        alive: false,
        canKill: false,
        resumable: false,
        isProcessing: false,
        title: "Archive",
        childCount: 0,
        status: "completed",
        isArchiveNode: true,
      },
      children: archivedRoots,
      knownChildCount: 0,
    };
    tree = [archiveRoot, ...activeRoots];
  }

  // Handle importable roots — group under "Import" node
  const importableRoots = tree.filter((n) => n.task.status === "importable");
  if (importableRoots.length > 0) {
    // Separate archive/group nodes from non-importable regular tasks
    const groupNodes = tree.filter((n) => n.task.isArchiveNode);
    const regularNonImportable = tree.filter(
      (n) => !n.task.isArchiveNode && n.task.status !== "importable",
    );
    const importRoot: TreeNode = {
      id: "import",
      task: {
        tid: 0,
        alive: false,
        canKill: false,
        resumable: false,
        isProcessing: false,
        title: "Import",
        childCount: 0,
        status: "completed",
        isArchiveNode: true,
      },
      children: importableRoots,
      knownChildCount: 0,
    };
    tree = [...groupNodes, importRoot, ...regularNonImportable];
  }

  // Mirror every sibling level, keeping Archive and Import at the older
  // end so current tasks stay closest to New Task.
  if (config?.order === "newest_first") reverseLevels(tree);
  return tree;
}

function sortByActivity(nodes: TreeNode[]): number {
  const activity = new Map<TreeNode, number>();
  let latest = -Infinity;
  for (const node of nodes) {
    // Missing timestamps use zero. Persisted drafts start with their
    // creation time as the activity timestamp. The TID breaks ties.
    const key = Math.max(
      node.task.lastActive ?? 0,
      sortByActivity(node.children),
    );
    activity.set(node, key);
    latest = Math.max(latest, key);
  }
  nodes.sort(
    (a, b) => activity.get(a)! - activity.get(b)! || a.task.tid - b.task.tid,
  );
  return latest;
}

function reverseLevels(nodes: TreeNode[]): void {
  nodes.reverse();
  for (const node of nodes) reverseLevels(node.children);
}

function hasDescendant(node: TreeNode, id: string): boolean {
  for (const c of node.children) {
    if (c.id === id || hasDescendant(c, id)) return true;
  }
  return false;
}

interface OrdinaryFlatItem {
  kind: "ordinary";
  id: string;
  tid: number;
  depth: number;
  guides: number; // bitmask: bit i set = vertical line at depth i
  relationType?: string;
  statusClass: string;
  title: string;
  iconName?: string;
  taskType?: string;
  isArchive: boolean;
  hasPendingQuestion: boolean;
  archiving: boolean;
  // Collapsed "(X subtasks)" summary row: selecting it navigates to this
  // task id (the parent), and attention and draft markers aggregate over these hidden tids.
  selectId?: string;
  attentionTids?: number[];
}

interface LoadingFlatItem {
  kind: "loading";
  key: string;
  depth: number;
  guides: number;
}

export type FlatItem = OrdinaryFlatItem | LoadingFlatItem;

function collectTasks(node: TreeNode, skipArchived: boolean): SidebarTask[] {
  const out: SidebarTask[] = [];
  function walk(n: TreeNode) {
    if (n.task.isArchiveNode) {
      if (skipArchived) return;
    } else {
      out.push(n.task);
    }
    for (const c of n.children) walk(c);
  }
  walk(node);
  return out;
}

// Statuses safe to fold away: finished work and never-started tasks.
// Anything in flight (alive, processing, waiting, asking, interrupted) is not.
function isCollapsible(t: SidebarTask): boolean {
  return (
    t.status === "completed" || t.status === "failed" || t.status === "pending"
  );
}

function hasIncompleteChildren(node: TreeNode, tasksLoading: boolean): boolean {
  return tasksLoading && node.task.childCount > node.knownChildCount;
}

function subtreeCollapsible(node: TreeNode, tasksLoading: boolean): boolean {
  if (node.task.isArchiveNode) return true;
  return (
    !hasIncompleteChildren(node, tasksLoading) &&
    isCollapsible(node.task) &&
    node.children.every((child) => subtreeCollapsible(child, tasksLoading))
  );
}

export function flattenTree(
  tree: TreeNode[],
  activeTaskId: string | null,
  taskTypes: TypeInfo[],
  tasksLoading: boolean,
  newestFirst = false,
): FlatItem[] {
  const items: FlatItem[] = [];

  function walk(node: TreeNode, depth: number, guides: number) {
    const t = node.task;

    if (t.isArchiveNode) {
      const groupLabel =
        t.title === "Import"
          ? `Import (${node.children.length})`
          : `Archive (${node.children.length})`;
      items.push({
        kind: "ordinary",
        id: node.id,
        tid: t.tid,
        depth,
        guides,
        statusClass: "",
        title: groupLabel,
        isArchive: true,
        hasPendingQuestion: false,
        archiving: false,
      });
      const isExpanded =
        node.id === activeTaskId ||
        (activeTaskId !== null && hasDescendant(node, activeTaskId));
      if (isExpanded) {
        for (let i = 0; i < node.children.length; i++) {
          const isLast = i === node.children.length - 1;
          walk(
            node.children[i]!,
            depth + 1,
            isLast ? guides : guides | (1 << depth),
          );
        }
      }
      return;
    }

    const typeInfo = taskTypes.find((tt) => tt.name === t.taskType);
    items.push({
      kind: "ordinary",
      id: node.id,
      tid: t.tid,
      depth,
      guides,
      relationType: t.relationType,
      statusClass: computeStatusClass(t),
      title: t.title || `Task ${t.tid}`,
      iconName: typeInfo?.icon ?? t.taskType,
      taskType: typeInfo?.name ?? t.taskType,
      isArchive: false,
      hasPendingQuestion: !!t.hasPendingQuestion,
      archiving: !!t.archiving,
    });

    const hasLoadingChild = hasIncompleteChildren(node, tasksLoading);

    // Fold the least recent run in the current sort unless the selection is
    // the parent or inside that run. Running work always stays visible.
    const children = node.children;
    let collapsed: TreeNode[] = [];
    if (node.id !== activeTaskId) {
      let count = 0;
      while (
        count < children.length &&
        subtreeCollapsible(
          children[newestFirst ? children.length - 1 - count : count]!,
          tasksLoading,
        )
      )
        count++;
      const run = newestFirst
        ? children.slice(children.length - count)
        : children.slice(0, count);
      const selectionInRun =
        activeTaskId !== null &&
        run.some(
          (c) => c.id === activeTaskId || hasDescendant(c, activeTaskId),
        );
      const realCount = run.filter((c) => !c.task.isArchiveNode).length;
      if (realCount >= 2 && !selectionInRun) collapsed = run;
    }
    const shown = newestFirst
      ? children.slice(0, children.length - collapsed.length)
      : children.slice(collapsed.length);
    function pushSummary(isLast: boolean) {
      const hidden = collapsed.flatMap((c) => collectTasks(c, false));
      // Color the summary icon by the hidden tasks' shared status, gray when
      // mixed. Archived tasks don't vote: they stay hidden even on expand.
      const statuses = new Set(
        collapsed
          .flatMap((c) => collectTasks(c, true))
          .map((h) => computeStatusClass(h)),
      );
      items.push({
        kind: "ordinary",
        id: `subtasks:${t.tid}`,
        selectId: node.id,
        tid: t.tid,
        depth: depth + 1,
        guides: isLast ? guides : guides | (1 << depth),
        statusClass: statuses.size === 1 ? [...statuses][0]! : "",
        title: `(${collapsed.filter((c) => !c.task.isArchiveNode).length} subtasks)`,
        iconName: "subtasks",
        isArchive: false,
        hasPendingQuestion: hidden.some((h) => h.hasPendingQuestion),
        archiving: false,
        attentionTids: hidden.map((h) => h.tid),
      });
    }
    const summaryLast = newestFirst && collapsed.length > 0;
    if (!newestFirst && collapsed.length > 0)
      pushSummary(shown.length === 0 && !hasLoadingChild);
    for (let i = 0; i < shown.length; i++) {
      const isLast = i === shown.length - 1 && !summaryLast && !hasLoadingChild;
      walk(shown[i]!, depth + 1, isLast ? guides : guides | (1 << depth));
    }
    if (summaryLast) pushSummary(!hasLoadingChild);
    if (hasLoadingChild) {
      items.push({
        kind: "loading",
        key: `loading:${node.id}`,
        depth: depth + 1,
        guides,
      });
    }
  }

  for (const node of tree) walk(node, 0, 0);
  return items;
}
