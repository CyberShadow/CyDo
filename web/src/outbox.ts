import type { ContentBlock } from "./protocol";

// The shared outbox owns each unresolved send until acceptance, a claimed
// rejection, or task deletion. A recovered draft remains until acknowledged.
// Shared storage is the only record. Sends carrying image refs must be
// stored before transmission.

const STORAGE_KEY = "cydo.outbox.v1";
const ACCEPTED_IMAGES_KEY = "cydo.outbox.accepted-draft-images.v1";

export interface OutboxEntry {
  tid: number;
  nonce: string;
  content: unknown;
  createdAt: number;
  recoveredDraft?: string;
  attachmentNames?: string[];
  cancelledWithAttachments?: true;
}

export function isPendingSend(entry: OutboxEntry): boolean {
  return entry.recoveredDraft === undefined && !entry.cancelledWithAttachments;
}

type Listener = () => void;
const listeners = new Set<Listener>();
type AcceptedImages = Record<number, string[]>;

function readStorageValue(key: string): string | null {
  try {
    return localStorage.getItem(key);
  } catch {
    return null;
  }
}

function readStorage<T>(key: string, empty: T, raw = readStorageValue(key)): T {
  try {
    if (raw) return JSON.parse(raw) as T;
  } catch {
    // Storage can be unavailable.
  }
  return empty;
}

function writeStorage(key: string, record: unknown): boolean {
  try {
    localStorage.setItem(key, JSON.stringify(record));
    return true;
  } catch (e) {
    console.warn("[outbox] localStorage write failed:", e);
    return false;
  }
}

function storedEntries(raw?: string | null) {
  const entries = readStorage<OutboxEntry[]>(STORAGE_KEY, [], raw);
  return Array.isArray(entries) ? entries : [];
}

export function displayedSendContent<Block extends Pick<ContentBlock, "type">>(
  content: Block[],
): Block[] {
  return content.filter((block) => block.type !== "draft_image");
}

function draftImageIds(entry: OutboxEntry): string[] {
  if (!Array.isArray(entry.content)) return [];
  return (entry.content as ContentBlock[]).flatMap((block) =>
    block.type === "draft_image" ? [block.id!] : [],
  );
}

const emptyEntries: readonly OutboxEntry[] = [];
let snapshotSource: string | null = null;
interface OutboxSnapshot {
  entries: readonly OutboxEntry[];
  byNonce: ReadonlyMap<string, { entry: OutboxEntry; json: string }>;
}

let snapshots = new Map<number, OutboxSnapshot>();

function byTidSnapshot(tid: number): readonly OutboxEntry[] {
  const raw = readStorageValue(STORAGE_KEY);
  if (raw !== snapshotSource) {
    const groups = new Map<number, OutboxEntry[]>();
    for (const entry of storedEntries(raw)) {
      const group = groups.get(entry.tid);
      if (group) group.push(entry);
      else groups.set(entry.tid, [entry]);
    }
    const next = new Map<number, OutboxSnapshot>();
    for (const [tid, group] of groups) {
      const previous = snapshots.get(tid);
      const byNonce = new Map<string, { entry: OutboxEntry; json: string }>();
      const entries = group.map((entry) => {
        const json = JSON.stringify(entry);
        const old = previous?.byNonce.get(entry.nonce);
        const snapshot = old?.json === json ? old : { entry, json };
        byNonce.set(entry.nonce, snapshot);
        return snapshot.entry;
      });
      next.set(
        tid,
        previous?.entries.length === entries.length &&
          entries.every((entry, index) => entry === previous.entries[index])
          ? previous
          : { entries, byNonce },
      );
    }
    snapshots = next;
    snapshotSource = raw;
  }
  return snapshots.get(tid)?.entries ?? emptyEntries;
}

function notify(): void {
  for (const fn of listeners) fn();
}

function removeMatching(matches: (entry: OutboxEntry) => boolean): void {
  const entries = storedEntries();
  const remaining = entries.filter((entry) => !matches(entry));
  if (remaining.length === entries.length) return;
  writeStorage(STORAGE_KEY, remaining);
  notify();
}

function forgetAcceptedImages(missing: (tid: number) => boolean): boolean {
  const stored = Object.entries(
    readStorage<AcceptedImages>(ACCEPTED_IMAGES_KEY, {}),
  );
  const remaining = stored.filter(([tid]) => !missing(Number(tid)));
  if (remaining.length === stored.length) return false;
  writeStorage(ACCEPTED_IMAGES_KEY, Object.fromEntries(remaining));
  return true;
}

export const outbox = {
  all: storedEntries,

  add(...additions: OutboxEntry[]): boolean {
    let entries = storedEntries();
    for (const entry of additions) {
      entries = entries.filter(
        (e) =>
          e.nonce !== entry.nonce &&
          !(
            e.tid === entry.tid &&
            e.recoveredDraft !== undefined &&
            entry.recoveredDraft !== undefined
          ),
      );
      entries.push(entry);
    }
    const saved = writeStorage(STORAGE_KEY, entries);
    notify();
    return saved;
  },

  remove(nonce: string): void {
    const entries = storedEntries().filter((entry) => entry.nonce !== nonce);
    writeStorage(STORAGE_KEY, entries);
    notify();
  },

  acceptSend(tid: number, nonce: string): void {
    const matches = (entry: OutboxEntry) =>
      entry.tid === tid && entry.nonce === nonce && isPendingSend(entry);
    const entry = storedEntries().find(matches);
    if (!entry) return;
    const ids = draftImageIds(entry);
    if (ids.length > 0) {
      // Keep accepted IDs for peers with older published image lists.
      const ledger = readStorage<AcceptedImages>(ACCEPTED_IMAGES_KEY, {});
      ledger[tid] = [...new Set([...(ledger[tid] ?? []), ...ids])];
      if (!writeStorage(ACCEPTED_IMAGES_KEY, ledger)) return;
    }
    removeMatching(matches);
  },

  acknowledgeDraft(tid: number, nonce: string): void {
    removeMatching(
      (entry) =>
        entry.tid === tid &&
        entry.nonce === nonce &&
        entry.recoveredDraft !== undefined,
    );
  },

  removeForTask(tid: number, keepRecoveredDraft = false): void {
    const entries = storedEntries().filter(
      (entry) =>
        entry.tid !== tid ||
        (keepRecoveredDraft && entry.recoveredDraft !== undefined),
    );
    writeStorage(STORAGE_KEY, entries);
    if (!keepRecoveredDraft) forgetAcceptedImages((key) => key === tid);
    notify();
  },

  forgetAcceptedDraftImages(missing: (tid: number) => boolean): void {
    if (forgetAcceptedImages(missing)) notify();
  },

  byTid(tid: number): OutboxEntry[] {
    return storedEntries().filter((e) => e.tid === tid);
  },

  hasTask(tid: number): boolean {
    return (
      storedEntries().some((entry) => entry.tid === tid) ||
      readStorage<AcceptedImages>(ACCEPTED_IMAGES_KEY, {})[tid] !== undefined
    );
  },

  hiddenDraftImageIds(tid: number): ReadonlySet<string> {
    // Acceptance writes the ledger before removing the entry. Read entries
    // first so either the pending entry or the updated ledger hides each ID.
    const hidden = new Set<string>();
    for (const entry of storedEntries()) {
      if (entry.tid !== tid || !isPendingSend(entry)) continue;
      for (const id of draftImageIds(entry)) hidden.add(id);
    }
    const ledger = readStorage<AcceptedImages>(ACCEPTED_IMAGES_KEY, {});
    for (const id of ledger[tid] ?? []) hidden.add(id);
    return hidden;
  },

  byTidSnapshot,

  subscribe: (fn: Listener): (() => void) => {
    listeners.add(fn);
    const onStorage = (event: StorageEvent) => {
      if (
        event.key === STORAGE_KEY ||
        event.key === ACCEPTED_IMAGES_KEY ||
        event.key === null
      )
        fn();
    };
    const browser = typeof window === "undefined" ? undefined : window;
    browser?.addEventListener("storage", onStorage);
    return () => {
      listeners.delete(fn);
      browser?.removeEventListener("storage", onStorage);
    };
  },
};
