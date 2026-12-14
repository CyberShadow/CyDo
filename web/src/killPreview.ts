import type { taskIndexKeys } from "./taskProjections";

type Entry = ReturnType<typeof taskIndexKeys.kill>;
type Descendant = Entry & { tid: number };
type Snapshot = ReadonlyMap<string, Entry>;
type Preview = {
  running: number;
  paused: number;
  notStarted: number;
  total: number;
};

const lookups = new WeakMap<
  Snapshot,
  { children: Map<number, Descendant[]>; previews: Map<number, Preview> }
>();

export function killSubtreePreview(
  rootTid: number,
  snapshot: Snapshot,
): Preview {
  let lookup = lookups.get(snapshot);
  if (!lookup) {
    const children = new Map<number, Descendant[]>();
    for (const entry of snapshot.values()) {
      if (entry.parentTid == null || entry.tid === null) continue;
      const descendant = { ...entry, tid: entry.tid };
      const siblings = children.get(entry.parentTid);
      if (siblings) siblings.push(descendant);
      else children.set(entry.parentTid, [descendant]);
    }
    lookup = { children, previews: new Map() };
    lookups.set(snapshot, lookup);
  }

  const cached = lookup.previews.get(rootTid);
  if (cached) return cached;
  const preview = { running: 0, paused: 0, notStarted: 0, total: 0 };
  const pending = [...(lookup.children.get(rootTid) ?? [])];
  while (pending.length) {
    const entry = pending.pop()!;
    for (const child of lookup.children.get(entry.tid) ?? [])
      pending.push(child);
    if (!entry.canKill) continue;
    preview.total++;
    if (entry.paused) preview.paused++;
    else if (entry.alive) preview.running++;
    else preview.notStarted++;
  }
  lookup.previews.set(rootTid, preview);
  return preview;
}
