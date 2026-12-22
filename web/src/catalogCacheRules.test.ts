import { describe, expect, it } from "vitest";
import {
  appendVerdict,
  applyCatalogChange,
  checkpointAllowed,
  compactionAllowed,
  discardAllowed,
  forwardRoots,
  liveManifest,
  purgeableKeyId,
  rootRecord,
  type CatalogChange,
  type LiveManifest,
  type Manifest,
} from "./catalogCacheRules";
import type { TaskCatalogRow } from "./protocol";

const manifest: LiveManifest = {
  epoch: "epoch",
  keyId: "key",
  snapshotRev: 10,
  rev: 20,
  journalEntries: 2,
};
const owner = { epoch: "epoch", keyId: "key" };
const otherEpoch = { epoch: "other", keyId: "key" };
const otherKey = { epoch: "epoch", keyId: "other" };
const purged: Manifest = { purged: "key" };

describe("appending a journal entry", () => {
  const append = (from: number, to: number) =>
    appendVerdict(manifest, { ...owner, from, to });

  it.each([
    ["continues the cache", 20, 25, "write"],
    ["overlaps another tab's batch", 15, 25, "write"],
    ["is already covered", 12, 20, "drop"],
    ["is older than the cache", 10, 18, "drop"],
    ["leaves a gap", 21, 25, "stop"],
  ] as const)("when the batch %s", (_name, from, to, verdict) => {
    expect(append(from, to)).toBe(verdict);
  });

  it.each([
    ["there is no cache", undefined, owner],
    ["the key was purged", purged, owner],
    ["the epoch differs", manifest, otherEpoch],
    ["the key differs", manifest, otherKey],
  ])("stops when %s", (_name, current, target) => {
    expect(appendVerdict(current, { ...target, from: 20, to: 25 })).toBe(
      "stop",
    );
  });
});

describe("writing a checkpoint", () => {
  it.each([
    ["there is no cache", undefined, owner, 1, true],
    ["it is newer than the cache", manifest, owner, 21, true],
    ["the cache has its revision", manifest, owner, 20, false],
    ["the cache is newer", manifest, owner, 19, false],
    ["the server restarted", manifest, otherEpoch, 1, true],
    ["the key changed", manifest, otherKey, 1, true],
    ["its key was purged", purged, owner, 100, false],
    // A stale tab's logout must not block a newer sign-in.
    ["another key was purged", purged, otherKey, 1, true],
  ] as const)("when %s", (_name, current, target, rev, allowed) => {
    expect(checkpointAllowed(current, { ...target, rev })).toBe(allowed);
  });
});

describe("compacting and discarding", () => {
  const appended = { ...manifest, rev: 25, journalEntries: 3 };
  const checkpointed = {
    ...manifest,
    snapshotRev: 30,
    rev: 30,
    journalEntries: 0,
  };

  it("lets a compaction land although an append raced it", () => {
    expect(compactionAllowed(appended, manifest)).toBe(true);
  });

  it.each([
    ["another snapshot replaced the one read", checkpointed],
    ["the cache was purged", purged],
    ["the cache is gone", undefined],
    ["another key owns the cache", { ...manifest, keyId: "other" }],
    ["another epoch owns the cache", { ...manifest, epoch: "other" }],
  ])("neither compacts nor discards when %s", (_name, current) => {
    expect(compactionAllowed(current, manifest)).toBe(false);
    const iv = new Uint8Array([1]);
    expect(discardAllowed({ manifest: current, iv }, { manifest, iv })).toBe(
      false,
    );
  });

  it("discards an unreadable cache only while it is the one read", () => {
    const read = { manifest, iv: new Uint8Array([1, 2]) };
    const current = { manifest, iv: new Uint8Array([1, 2]) };
    expect(discardAllowed(current, read)).toBe(true);
    expect(discardAllowed({ ...current, manifest: appended }, read)).toBe(
      false,
    );
    // Another tab repaired the cache at the same revision.
    const repaired = { manifest, iv: new Uint8Array([1, 3]) };
    expect(discardAllowed(repaired, read)).toBe(false);
  });
});

it("purges only the cache of a given key, and never twice", () => {
  expect(purgeableKeyId(manifest, ["key"])).toBe("key");
  expect(purgeableKeyId(manifest, ["other", "key"])).toBe("key");
  expect(purgeableKeyId(manifest, ["key", "other"])).toBe("key");
  expect(purgeableKeyId(manifest, ["other", undefined])).toBeUndefined();
  expect(purgeableKeyId(purged, ["key"])).toBeUndefined();
  expect(purgeableKeyId(undefined, ["key", undefined])).toBeUndefined();
  expect(liveManifest(purged)).toBeUndefined();
});

it("folds overlapping batches into the same catalog as a direct replay", () => {
  for (let seed = 1; seed <= 200; seed++) {
    let state = seed;
    const next = (bound: number) => {
      state = (state * 48271) % 0x7fffffff;
      return state % bound;
    };
    // One change per revision; a deleted tid never returns.
    const catalog = new Map<number, TaskCatalogRow>();
    const history = [new Map(catalog)];
    let nextTid = 1;
    for (let rev = 1; rev <= 30; rev++) {
      const tids = [...catalog.keys()];
      const kind = tids.length ? next(3) : 0;
      const tid = kind === 0 ? nextTid++ : tids[next(tids.length)]!;
      if (kind === 2) catalog.delete(tid);
      else
        catalog.set(tid, {
          tid,
          title: `rev ${rev}`,
        } as TaskCatalogRow);
      history.push(new Map(catalog));
    }
    // A batch holds the state at `to` of every tid changed in (from, to].
    const batch = (from: number, to: number): CatalogChange => {
      const after = history[to]!;
      const changed = new Set<number>();
      for (let rev = from + 1; rev <= to; rev++) {
        const [previous, current] = [history[rev - 1]!, history[rev]!];
        for (const tid of new Set([...previous.keys(), ...current.keys()]))
          if (previous.get(tid) !== current.get(tid)) changed.add(tid);
      }
      return {
        rows: [...changed].flatMap((tid) => after.get(tid) ?? []),
        deleted: [...changed].filter((tid) => !after.has(tid)),
      };
    };
    const start = next(10);
    const rows = new Map(history[start]);
    let rev = start;
    while (rev < 30) {
      const to = Math.min(30, rev + 1 + next(6));
      // As appendVerdict allows: from at or before the covered revision.
      applyCatalogChange(rows, batch(rev - next(rev - start + 1), to));
      rev = to;
    }
    expect(rows, `seed ${seed}`).toEqual(history[30]);
  }
});

const task = (tid: number, fields: Partial<TaskCatalogRow> = {}) =>
  ({
    tid,
    status: "completed",
    child_count: 0,
    workspace: "w",
    project_path: "/p",
    ...fields,
  }) as TaskCatalogRow;

const counts = (rows: readonly TaskCatalogRow[]) =>
  Object.fromEntries(rows.map((row) => [row.tid, row.child_count]));

it("records the unarchived top-level tasks and every top-level child count", () => {
  const rows = [
    task(1, { child_count: 9 }),
    task(2, { parent_tid: 1 }),
    task(3, { parent_tid: 1, archived: true }),
    // Not counted: a grandchild, and children in another project.
    task(4, { parent_tid: 2 }),
    task(5, { parent_tid: 1, project_path: "/other" }),
    task(6, { archived: true }),
    task(7, { parent_tid: 6 }),
    task(8, { status: "importable" }),
    // Not counted: the parent has no project.
    task(9, { project_path: undefined }),
    task(10, { parent_tid: 9, project_path: undefined }),
  ];
  const record = rootRecord(new Map(rows.map((row) => [row.tid, row])));
  expect(counts(record.rows)).toEqual({ 1: 0, 9: 0 });
  expect(record.childCounts).toEqual([
    [1, 2],
    [6, 1],
  ]);
  expect(counts(forwardRoots(record, []))).toEqual({ 1: 2, 9: 0 });
  // Unarchived since the snapshot, and arriving without a child count.
  const unarchived = forwardRoots(record, [
    { rows: [task(6)], deleted: [] },
    { rows: [task(11), task(12, { parent_tid: 11 })], deleted: [1] },
  ]);
  expect(counts(unarchived)).toEqual({ 6: 1, 9: 0, 11: 1 });
});

it("brings the recorded tasks forward to the top-level tasks of a replay", () => {
  for (let seed = 1; seed <= 300; seed++) {
    let state = seed;
    const next = (bound: number) => {
      state = (state * 48271) % 0x7fffffff;
      return state % bound;
    };
    const catalog = new Map<number, TaskCatalogRow>();
    let nextTid = 1;
    const changes: CatalogChange[] = [];
    const mutate = () => {
      const tids = [...catalog.keys()];
      const kind = tids.length ? next(5) : 0;
      if (kind <= 1) {
        const parent = next(2) ? tids[next(tids.length)] : undefined;
        const row = task(nextTid++, { parent_tid: parent });
        catalog.set(row.tid, row);
        return { rows: [row], deleted: [] };
      }
      const tid = tids[next(tids.length)]!;
      if (kind === 2) {
        catalog.delete(tid);
        return { rows: [], deleted: [tid] };
      }
      const old = catalog.get(tid)!;
      const row =
        kind === 3
          ? { ...old, archived: !old.archived }
          : { ...old, title: `rev ${nextTid}` };
      catalog.set(tid, row);
      return { rows: [row], deleted: [] };
    };
    for (let count = next(15); count > 0; count--) mutate();
    const record = rootRecord(catalog);
    for (let count = next(15); count > 0; count--) changes.push(mutate());

    const expected = rootRecord(catalog);
    const forwarded = forwardRoots(record, changes);
    expect(
      new Map(forwarded.map((row) => [row.tid, { ...row, child_count: 0 }])),
      `seed ${seed}`,
    ).toEqual(new Map(expected.rows.map((row) => [row.tid, row])));
    // Never too low; a deletion can leave a count too high.
    const actual = new Map(expected.childCounts);
    for (const row of forwarded)
      if (actual.has(row.tid))
        expect(row.child_count, `seed ${seed}`).toBeGreaterThan(0);
  }
});
