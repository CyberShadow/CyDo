import {
  appendVerdict,
  applyCatalogChange,
  checkpointAllowed,
  compactionAllowed,
  discardAllowed,
  liveManifest,
  purgeableKeyId,
  rootRecord,
  type CatalogChange,
  type LiveManifest,
  type Manifest,
  type RootRecord,
} from "./catalogCacheRules";
import type { TaskCatalogRow } from "./generated/protocol";

const DATABASE = "cydo-catalog";
const STORES = ["manifest", "snapshot", "roots", "journal"];
/** Serializes checkpoints and compaction across tabs. */
export const CATALOG_LOCK = "cydo-catalog";

type Sealed = { iv: Uint8Array<ArrayBuffer>; data: ArrayBuffer };
type JournalRecord = Sealed & { from: number; to: number };

export type CatalogRead = {
  manifest: LiveManifest | undefined;
  snapshot: Sealed | undefined;
  /** The top-level tasks of the snapshot, to be shown before it is decoded. */
  roots: Sealed | undefined;
  journal: JournalRecord[];
};

export type CatalogKeyRef = { keyId: string; key: CryptoKey };

/** Resolves to null when the browser offers no usable database. */
export function openCatalogDatabase(): Promise<IDBDatabase | null> {
  return new Promise((resolve) => {
    let request: IDBOpenDBRequest;
    try {
      request = indexedDB.open(DATABASE, 1);
    } catch (error) {
      console.warn("Catalog cache is unavailable", error);
      resolve(null);
      return;
    }
    request.onupgradeneeded = () => {
      for (const store of STORES) request.result.createObjectStore(store);
    };
    request.onsuccess = () => {
      const db = request.result;
      db.onversionchange = () => {
        db.close();
      };
      resolve(db);
    };
    request.onerror = () => {
      console.warn("Catalog cache is unavailable", request.error);
      resolve(null);
    };
    request.onblocked = () => {
      resolve(null);
    };
  });
}

function committed(tx: IDBTransaction): Promise<void> {
  return new Promise((resolve, reject) => {
    tx.oncomplete = () => {
      resolve();
    };
    tx.onabort = () => {
      reject(tx.error ?? new Error("Catalog cache transaction aborted"));
    };
  });
}

/**
 * Run `write` against the current manifest, in one transaction, and resolve to
 * that manifest.
 */
function withManifest(
  db: IDBDatabase,
  write: (manifest: Manifest | undefined, tx: IDBTransaction) => void,
): Promise<Manifest | undefined> {
  const tx = db.transaction(STORES, "readwrite");
  const request = tx.objectStore("manifest").get("manifest");
  request.onsuccess = () => {
    write(request.result as Manifest | undefined, tx);
  };
  return committed(tx).then(() => request.result as Manifest | undefined);
}

function putManifest(tx: IDBTransaction, manifest: Manifest) {
  tx.objectStore("manifest").put(manifest, "manifest");
}

function clearStores(tx: IDBTransaction) {
  for (const store of STORES) tx.objectStore(store).clear();
}

/**
 * Read the whole cache in one transaction, reporting the manifest as soon as it
 * arrives so the socket can open while the payload is still being read.
 */
export async function readCatalog(
  db: IDBDatabase,
  onManifest: (manifest: LiveManifest | undefined) => void,
): Promise<CatalogRead> {
  const tx = db.transaction(STORES, "readonly");
  const manifest = tx.objectStore("manifest").get("manifest");
  const snapshot = tx.objectStore("snapshot").get("snapshot");
  const roots = tx.objectStore("roots").get("roots");
  const journal = tx.objectStore("journal").getAll();
  manifest.onsuccess = () => {
    onManifest(liveManifest(manifest.result as Manifest | undefined));
  };
  return committed(tx).then(() => ({
    manifest: liveManifest(manifest.result as Manifest | undefined),
    snapshot: snapshot.result as Sealed | undefined,
    roots: roots.result as Sealed | undefined,
    journal: journal.result as JournalRecord[],
  }));
}

export async function importCatalogKey(base64: string): Promise<CryptoKey> {
  const raw = Uint8Array.from(atob(base64), (char) => char.charCodeAt(0));
  try {
    return await crypto.subtle.importKey("raw", raw, "AES-GCM", false, [
      "encrypt",
      "decrypt",
    ]);
  } finally {
    raw.fill(0);
  }
}

/** Binds a record to its role, so a record moved elsewhere cannot be read. */
function additionalData(...parts: (string | number)[]) {
  return new TextEncoder().encode(parts.join("/"));
}

async function seal(
  key: CryptoKey,
  aad: Uint8Array<ArrayBuffer>,
  bytes: Uint8Array<ArrayBuffer>,
): Promise<Sealed> {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const data = await crypto.subtle.encrypt(
    { name: "AES-GCM", iv, additionalData: aad },
    key,
    bytes,
  );
  return { iv, data };
}

function unseal(
  key: CryptoKey,
  aad: Uint8Array<ArrayBuffer>,
  { iv, data }: Sealed,
) {
  return crypto.subtle.decrypt(
    { name: "AES-GCM", iv, additionalData: aad },
    key,
    data,
  );
}

function transform(
  bytes: BufferSource,
  stream: CompressionStream | DecompressionStream,
) {
  return new Response(new Blob([bytes]).stream().pipeThrough(stream));
}

async function sealCompressed(
  key: CryptoKey,
  aad: Uint8Array<ArrayBuffer>,
  value: unknown,
) {
  const json = new TextEncoder().encode(JSON.stringify(value));
  const compressed = await transform(
    json,
    new CompressionStream("gzip"),
  ).arrayBuffer();
  return seal(key, aad, new Uint8Array(compressed));
}

async function unsealCompressed(
  key: CryptoKey,
  aad: Uint8Array<ArrayBuffer>,
  sealed: Sealed,
): Promise<unknown> {
  const compressed = await unseal(key, aad, sealed);
  return transform(compressed, new DecompressionStream("gzip")).json();
}

/** The snapshot record and the roots record taken from the same rows. */
function sealSnapshot(
  key: CryptoKey,
  epoch: string,
  rev: number,
  rows: Map<number, TaskCatalogRow>,
) {
  return Promise.all([
    sealCompressed(key, additionalData("snapshot", epoch, rev), [
      ...rows.values(),
    ]),
    sealCompressed(key, additionalData("roots", epoch, rev), rootRecord(rows)),
  ]);
}

function decodeJournal(
  key: CryptoKey,
  epoch: string,
  journal: readonly JournalRecord[],
): Promise<CatalogChange[]> {
  // getAll returns entries in the order of their `to` keys.
  return Promise.all(
    journal.map(async (entry) => {
      const bytes = await unseal(
        key,
        additionalData("journal", epoch, entry.from, entry.to),
        entry,
      );
      return JSON.parse(new TextDecoder().decode(bytes)) as CatalogChange;
    }),
  );
}

/** The catalog at the read manifest's revision. */
export async function decodeCatalog(
  key: CryptoKey,
  { manifest, snapshot, journal }: CatalogRead,
): Promise<Map<number, TaskCatalogRow>> {
  if (!manifest || !snapshot)
    throw new Error("Catalog cache has no snapshot to decode");
  const { epoch, snapshotRev } = manifest;
  const base = (await unsealCompressed(
    key,
    additionalData("snapshot", epoch, snapshotRev),
    snapshot,
  )) as TaskCatalogRow[];
  const rows = new Map(base.map((row) => [row.tid, row]));
  for (const change of await decodeJournal(key, epoch, journal))
    applyCatalogChange(rows, change);
  return rows;
}

/** The roots record and the changes up to the read manifest's revision. */
export type CachedRoots = Readonly<{
  record: RootRecord;
  changes: readonly CatalogChange[];
}>;

export async function decodeRoots(
  key: CryptoKey,
  { manifest, roots, journal }: CatalogRead,
): Promise<CachedRoots> {
  if (!manifest || !roots)
    throw new Error("Catalog cache has no roots record to decode");
  const { epoch, snapshotRev } = manifest;
  const [record, changes] = await Promise.all([
    unsealCompressed(
      key,
      additionalData("roots", epoch, snapshotRev),
      roots,
    ) as Promise<RootRecord>,
    decodeJournal(key, epoch, journal),
  ]);
  return { record, changes };
}

export async function writeCheckpoint(
  db: IDBDatabase,
  { keyId, key }: CatalogKeyRef,
  epoch: string,
  rev: number,
  rows: () => Map<number, TaskCatalogRow>,
) {
  const target = { epoch, keyId, rev };
  // Checked again in the writing transaction; this one only saves the work.
  const current = await withManifest(db, () => {});
  if (!checkpointAllowed(current, target)) return;
  const [snapshot, roots] = await sealSnapshot(key, epoch, rev, rows());
  await withManifest(db, (manifest, tx) => {
    if (!checkpointAllowed(manifest, target)) return;
    tx.objectStore("snapshot").put(snapshot, "snapshot");
    tx.objectStore("roots").put(roots, "roots");
    tx.objectStore("journal").clear();
    putManifest(tx, {
      epoch,
      keyId,
      snapshotRev: rev,
      rev,
      journalEntries: 0,
    });
  });
}

export async function appendJournal(
  db: IDBDatabase,
  { keyId, key }: CatalogKeyRef,
  entry: { epoch: string; from: number; to: number },
  change: CatalogChange & { imagesSeq: number },
  live: () => boolean,
) {
  const { epoch, from, to } = entry;
  const sealed = await seal(
    key,
    additionalData("journal", epoch, from, to),
    new TextEncoder().encode(JSON.stringify(change)),
  );
  let verdict: ReturnType<typeof appendVerdict> = "stop";
  let journalEntries = 0;
  await withManifest(db, (manifest, tx) => {
    if (!live()) return;
    verdict = appendVerdict(manifest, { keyId, ...entry });
    if (verdict !== "write") return;
    const current = liveManifest(manifest)!;
    journalEntries = current.journalEntries + 1;
    tx.objectStore("journal").put({ from, to, ...sealed }, to);
    putManifest(tx, { ...current, rev: to, journalEntries });
  });
  return { verdict: verdict as "write" | "drop" | "stop", journalEntries };
}

/** Fold the journal into a new snapshot. Later appends survive. */
export async function compactCatalog(
  db: IDBDatabase,
  { keyId, key }: CatalogKeyRef,
) {
  const read = await readCatalog(db, () => {});
  const manifest = read.manifest;
  if (!manifest || manifest.keyId !== keyId) return;
  const [snapshot, roots] = await sealSnapshot(
    key,
    manifest.epoch,
    manifest.rev,
    await decodeCatalog(key, read),
  );
  await withManifest(db, (current, tx) => {
    if (!compactionAllowed(current, manifest)) return;
    const journal = tx.objectStore("journal");
    const folded = IDBKeyRange.upperBound(manifest.rev);
    const count = journal.count(folded);
    count.onsuccess = () => {
      const live = liveManifest(current)!;
      tx.objectStore("snapshot").put(snapshot, "snapshot");
      tx.objectStore("roots").put(roots, "roots");
      journal.delete(folded);
      putManifest(tx, {
        ...live,
        snapshotRev: manifest.rev,
        journalEntries: live.journalEntries - count.result,
      });
    };
  });
}

/** Purge the cache if it is sealed for one of `keyIds`. */
export async function purgeCatalog(
  db: IDBDatabase,
  keyIds: readonly (string | undefined)[],
) {
  await withManifest(db, (manifest, tx) => {
    const keyId = purgeableKeyId(manifest, keyIds);
    if (keyId === undefined) return;
    clearStores(tx);
    putManifest(tx, { purged: keyId });
  });
}

/** Remove an unreadable cache, leaving no marker: this key stays usable. */
export async function discardCatalog(db: IDBDatabase, read: CatalogRead) {
  await withManifest(db, (manifest, tx) => {
    const snapshot = tx.objectStore("snapshot").get("snapshot");
    snapshot.onsuccess = () => {
      const iv = (snapshot.result as Sealed | undefined)?.iv;
      if (
        discardAllowed(
          { manifest, iv },
          { manifest: read.manifest, iv: read.snapshot?.iv },
        )
      )
        clearStores(tx);
    };
  });
}

type LogoutTarget = {
  db: IDBDatabase;
  /** Stops this tab's own writes. */
  stopWriting: () => void;
  keyId?: string;
};

let logout: LogoutTarget | undefined;

export function setLogoutPurgeTarget(target: LogoutTarget) {
  logout = target;
}

/**
 * Purge from a logout form's submit handler. The page navigates away as soon as
 * the handler returns, so every request is issued and committed here, without
 * reading the manifest first.
 */
export function purgeCatalogForLogout() {
  if (!logout) return;
  logout.stopWriting();
  const tx = logout.db.transaction(STORES, "readwrite");
  clearStores(tx);
  if (logout.keyId !== undefined) putManifest(tx, { purged: logout.keyId });
  tx.commit();
}
