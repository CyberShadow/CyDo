import type { TaskRouteFields } from "./routing";
import type { SidebarUiConfig } from "./protocol";
import { isFoldEligible, taskIndexKeys } from "./taskProjections";
import { taskInProject } from "./taskScope";

export type SidebarTask = NonNullable<ReturnType<typeof taskIndexKeys.sidebar>>;

export function projectSidebarTasks(
  index: ReadonlyMap<string, SidebarTask>,
  workspace: string | null,
  projectPath: string | null,
): SidebarTask[] {
  return [...index.values()]
    .filter(
      (task) =>
        workspace === null ||
        (projectPath !== null && taskInProject(task, workspace, projectPath)),
    )
    .sort((a, b) => a.tid - b.tid);
}

interface TreeNode {
  id: string;
  task: Pick<SidebarTask, "tid" | "childCount"> & Partial<SidebarTask>;
  group?: "Archive" | "Import";
  routeTask?: TaskRouteFields;
  children: TreeNode[];
  knownChildCount: number;
}

// Walk the expanded tree so keyboard navigation can reach hidden tasks.
// Summary rows select their oldest folded child and are omitted from this order.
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
      routeTask: node.task,
      group: "Archive",
      task: { tid: 0, childCount: 0 },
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
    return list.flatMap((t) => {
      const children = childMap.get(t.tid) || [];
      const node = {
        id: String(t.tid),
        task: t,
        children: toNodes(children),
        knownChildCount: children.length,
      };
      // A virtual row's archive bit does not apply to its descendants.
      if (t.archived && t.resourceKind)
        return [{ ...node, children: [] }, ...node.children];
      return [node];
    });
  }

  let tree = toNodes(roots);
  // Sort real siblings before grouping so archived descendants count
  // toward their ancestors and the synthetic groups keep their positions.
  if (config?.sort === "activity") sortByActivity(tree);
  else sortByCreation(tree);
  tree = insertArchiveNodes(tree);

  // Handle archived roots
  const archivedRoots = tree.filter((n) => n.task.archived);
  const activeRoots = tree.filter((n) => !n.task.archived);
  if (archivedRoots.length > 0) {
    const archiveRoot: TreeNode = {
      id: "archive",
      group: "Archive",
      task: { tid: 0, childCount: 0 },
      children: archivedRoots,
      knownChildCount: 0,
    };
    tree = [archiveRoot, ...activeRoots];
  }

  // Handle importable roots — group under "Import" node
  const importableRoots = tree.filter((n) => n.task.status === "importable");
  if (importableRoots.length > 0) {
    // Separate archive/group nodes from non-importable regular tasks
    const groupNodes = tree.filter((n) => n.group);
    const regularNonImportable = tree.filter(
      (n) => !n.group && n.task.status !== "importable",
    );
    const importRoot: TreeNode = {
      id: "import",
      group: "Import",
      task: { tid: 0, childCount: 0 },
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

function sortByCreation(nodes: TreeNode[]): void {
  nodes.sort((a, b) => a.task.tid - b.task.tid);
  for (const node of nodes) sortByCreation(node.children);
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
  isArchive: boolean;
  routeTask: TaskRouteFields | undefined;
  summary?: {
    title: string;
    iconName?: string;
    statusClass: string;
  };
  // The summary row navigates to the oldest folded real child, unfolding
  // the level. Attention and draft markers aggregate over the hidden tids.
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

function collectTasks(
  node: TreeNode,
  skipArchived: boolean,
): TreeNode["task"][] {
  const out: TreeNode["task"][] = [];
  function walk(n: TreeNode) {
    if (n.group) {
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
function hasIncompleteChildren(node: TreeNode, tasksLoading: boolean): boolean {
  return tasksLoading && node.task.childCount > node.knownChildCount;
}

function subtreeCollapsible(node: TreeNode, tasksLoading: boolean): boolean {
  if (node.group) return true;
  return (
    !hasIncompleteChildren(node, tasksLoading) &&
    node.task.status !== undefined &&
    isFoldEligible(node.task.status, node.task.statusClass) &&
    node.children.every((child) => subtreeCollapsible(child, tasksLoading))
  );
}

export function flattenTree(
  tree: TreeNode[],
  activeTaskId: string | null,
  tasksLoading: boolean,
  newestFirst = false,
): FlatItem[] {
  const items: FlatItem[] = [];

  function walk(node: TreeNode, depth: number, guides: number) {
    const t = node.task;

    if (node.group) {
      const groupLabel = `${node.group} (${node.children.length})`;
      items.push({
        kind: "ordinary",
        id: node.id,
        tid: t.tid,
        depth,
        guides,
        summary: {
          title: groupLabel,
          statusClass: "",
        },
        isArchive: true,
        routeTask: node.routeTask,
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

    items.push({
      kind: "ordinary",
      id: node.id,
      tid: t.tid,
      depth,
      guides,
      relationType: t.relationType,
      isArchive: false,
      routeTask: t,
    });

    const hasLoadingChild = hasIncompleteChildren(node, tasksLoading);

    // Fold the least recent run in the current sort, stopping before running
    // work and before the child that is or contains the selection, so the
    // selection's ancestors and everything newer stay visible.
    const children = node.children;
    let count = 0;
    while (count < children.length) {
      const child =
        children[newestFirst ? children.length - 1 - count : count]!;
      if (
        !subtreeCollapsible(child, tasksLoading) ||
        (activeTaskId !== null &&
          (child.id === activeTaskId || hasDescendant(child, activeTaskId)))
      )
        break;
      count++;
    }
    const run = newestFirst
      ? children.slice(children.length - count)
      : children.slice(0, count);
    const realCount = run.filter((c) => !c.group).length;
    const collapsed = realCount >= 2 ? run : [];
    const shown = newestFirst
      ? children.slice(0, children.length - collapsed.length)
      : children.slice(collapsed.length);
    function pushSummary(isLast: boolean) {
      const oldestIndex = newestFirst ? collapsed.length - 1 : 0;
      const target = collapsed[oldestIndex]!.group
        ? collapsed[newestFirst ? oldestIndex - 1 : oldestIndex + 1]!
        : collapsed[oldestIndex]!;
      const hidden = collapsed.flatMap((c) => collectTasks(c, false));
      // Color the summary icon by the hidden tasks' shared status, gray when
      // mixed. Archived tasks don't vote: they stay hidden even on expand.
      const statuses = new Set(
        collapsed
          .flatMap((c) => collectTasks(c, true))
          .map((h) => h.statusClass ?? ""),
      );
      items.push({
        kind: "ordinary",
        id: `subtasks:${t.tid}`,
        selectId: target.id,
        tid: t.tid,
        depth: depth + 1,
        guides: isLast ? guides : guides | (1 << depth),
        summary: {
          statusClass: statuses.size === 1 ? [...statuses][0]! : "",
          title: `(${realCount} subtasks)`,
          iconName: "subtasks",
        },
        isArchive: false,
        routeTask: target.task,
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
