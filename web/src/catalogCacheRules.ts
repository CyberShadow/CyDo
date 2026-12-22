import type { TaskCatalogRow } from "./generated/protocol";

export type LiveManifest = Readonly<{
  epoch: string;
  keyId: string;
  snapshotRev: number;
  rev: number;
  journalEntries: number;
}>;

/** A purged manifest keeps the key ID, refusing writes under it while it stands. */
export type Manifest = LiveManifest | Readonly<{ purged: string }>;

export type CatalogChange = Readonly<{
  rows: readonly TaskCatalogRow[];
  deleted: readonly number[];
}>;

type Target = Readonly<{ epoch: string; keyId: string }>;

export function liveManifest(
  manifest: Manifest | undefined,
): LiveManifest | undefined {
  return manifest && !("purged" in manifest) ? manifest : undefined;
}

function sameOwner(manifest: LiveManifest, target: Target) {
  return manifest.epoch === target.epoch && manifest.keyId === target.keyId;
}

/**
 * Whether a journal entry covering (from, to] may be written. "stop" means the
 * cache can no longer follow this tab.
 */
export function appendVerdict(
  manifest: Manifest | undefined,
  entry: Target & Readonly<{ from: number; to: number }>,
): "write" | "drop" | "stop" {
  const live = liveManifest(manifest);
  if (!live || !sameOwner(live, entry)) return "stop";
  if (entry.to <= live.rev) return "drop";
  return entry.from <= live.rev ? "write" : "stop";
}

export function checkpointAllowed(
  manifest: Manifest | undefined,
  snapshot: Target & Readonly<{ rev: number }>,
) {
  if (!manifest) return true;
  if ("purged" in manifest) return manifest.purged !== snapshot.keyId;
  return !sameOwner(manifest, snapshot) || manifest.rev < snapshot.rev;
}

/** A compaction may only replace the snapshot it was folded from. */
export function compactionAllowed(
  manifest: Manifest | undefined,
  read: LiveManifest,
) {
  const live = liveManifest(manifest);
  return (
    !!live && sameOwner(live, read) && live.snapshotRev === read.snapshotRev
  );
}

type Stored = Readonly<{
  manifest: Manifest | undefined;
  /** The snapshot record's IV, which no rewrite repeats. */
  iv: Uint8Array | undefined;
}>;

/** An unreadable cache is discarded only while it is still the one read. */
export function discardAllowed(current: Stored, read: Stored) {
  const manifest = liveManifest(read.manifest);
  return (
    !!manifest &&
    compactionAllowed(current.manifest, manifest) &&
    liveManifest(current.manifest)!.rev === manifest.rev &&
    current.iv?.join() === read.iv?.join()
  );
}

/** The key ID of a live cache that a purge of `keyIds` removes. */
export function purgeableKeyId(
  manifest: Manifest | undefined,
  keyIds: readonly (string | undefined)[],
) {
  const keyId = liveManifest(manifest)?.keyId;
  return keyIds.includes(keyId) ? keyId : undefined;
}

/** Rows are full states and tids never return, so changes fold in order. */
export function applyCatalogChange(
  rows: Map<number, TaskCatalogRow>,
  change: CatalogChange,
) {
  for (const tid of change.deleted) rows.delete(tid);
  for (const row of change.rows) rows.set(row.tid, row);
}

/** What the sidebar can show of the cache before the whole of it is decoded. */
export type RootRecord = Readonly<{
  /** The unarchived top-level tasks. */
  rows: readonly TaskCatalogRow[];
  /**
   * [tid, child count] for every top-level task with children, the others
   * included: one can be unarchived before the next snapshot.
   */
  childCounts: readonly (readonly [number, number])[];
}>;

const isTopLevel = (row: TaskCatalogRow) => (row.parent_tid ?? 0) <= 0;

/** What the server's first tasks_list packet holds without a focus. */
const isShownRoot = (row: TaskCatalogRow) =>
  isTopLevel(row) && !row.archived && row.status !== "importable";

/** The top-level parent that counts `row` as its child, as the server does. */
function countingParent(
  rows: ReadonlyMap<number, TaskCatalogRow>,
  row: TaskCatalogRow,
) {
  const parent = rows.get(row.parent_tid ?? 0);
  return parent &&
    isTopLevel(parent) &&
    !!parent.project_path &&
    row.workspace === parent.workspace &&
    row.project_path === parent.project_path
    ? parent.tid
    : undefined;
}

export function rootRecord(
  rows: ReadonlyMap<number, TaskCatalogRow>,
): RootRecord {
  const childCounts = new Map<number, number>();
  for (const row of rows.values()) {
    const tid = countingParent(rows, row);
    if (tid !== undefined)
      childCounts.set(tid, (childCounts.get(tid) ?? 0) + 1);
  }
  return {
    // A cached child_count can be any age.
    rows: [...rows.values()]
      .filter(isShownRoot)
      .map((row) => ({ ...row, child_count: 0 })),
    childCounts: [...childCounts],
  };
}

/** The record's rows, brought forward by the changes since its snapshot. */
export function forwardRoots(
  { rows, childCounts }: RootRecord,
  changes: readonly CatalogChange[],
): TaskCatalogRow[] {
  const forwarded = new Map(rows.map((row) => [row.tid, row]));
  for (const change of changes) applyCatalogChange(forwarded, change);
  const counts = new Map(childCounts);
  // A change can bring a first child. A deletion does not name the parent, so
  // a count can stay too high until the full list.
  for (const row of forwarded.values()) {
    const tid = countingParent(forwarded, row);
    if (tid !== undefined && !counts.get(tid)) counts.set(tid, 1);
  }
  return [...forwarded.values()].filter(isShownRoot).map((row) => ({
    ...row,
    child_count: Math.max(row.child_count, counts.get(row.tid) ?? 0),
  }));
}
