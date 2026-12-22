import { appendJournal } from "./catalogCache";
import type {
  CatalogWorkerReply,
  CatalogWorkerRequest,
} from "./catalogCache.worker";
import type { TaskCatalogRow } from "./generated/protocol";
import type { ControlMessage } from "./protocol";

export const CATALOG_APPEND_DELAY_MS = 10_000;
export const CATALOG_COMPACT_ENTRIES = 64;

type Key = { keyId: string; key: Promise<CryptoKey> };
type Batch = {
  epoch: string;
  key: Key;
  from: number;
  to: number;
  rows: Map<number, TaskCatalogRow>;
  deleted: Set<number>;
  imagesSeq: number;
};

/**
 * Keeps this tab's cache up to date with the catalog it has applied. A full
 * bootstrap writes a snapshot in a worker; later changes are batched into the
 * journal. A failed or refused write stops persisting until the next bootstrap.
 * Nothing is written for a snapshot or batch that stopped persisting.
 */
export class CatalogWriter {
  private key: Key | undefined;
  private frames: (string | ArrayBuffer)[] = [];
  /** How far the cache has been handed this tab's catalog. */
  private handed: { epoch: string; rev: number } | undefined;
  private pending: Batch | undefined;
  private writes: Promise<void> = Promise.resolve();
  private generation = 0;
  private timer: ReturnType<typeof setTimeout> | undefined;
  private worker: Worker | undefined;
  private nextRequest = 0;
  private readonly replies = new Map<
    number,
    { resolve: () => void; reject: (error: Error) => void }
  >();

  constructor(private readonly db: IDBDatabase) {}

  setKey(keyId: string, key: Promise<CryptoKey>) {
    this.key = { keyId, key };
  }

  beginConnection() {
    this.frames = [];
  }

  collect(frame: string | ArrayBuffer) {
    this.frames.push(frame);
  }

  /** The cache already holds the catalog at this revision. */
  restore(epoch: string, rev: number) {
    this.handed = { epoch, rev };
  }

  /** Record a catalog message that has been applied to the page. */
  applied(message: ControlMessage) {
    switch (message.type) {
      case "tasks_list":
        if (message.complete)
          this.checkpoint(message.catalog_epoch!, message.catalog_rev!);
        break;
      case "tasks_resume":
        this.frames = [];
        if (this.handed?.epoch === message.catalog_epoch)
          this.add(
            message.catalog_rev,
            message.tasks,
            message.deleted,
            message.draft_images_seq,
          );
        break;
      case "task_updated":
      case "task_catalog_updated":
        this.add(
          message.catalog_rev,
          [message.task],
          [],
          message.draft_images_seq,
        );
        break;
      case "task_deleted":
        this.add(message.catalog_rev, [], [message.tid]);
        break;
    }
  }

  flush() {
    clearTimeout(this.timer);
    this.timer = undefined;
    const batch = this.pending;
    if (!batch) return;
    this.pending = undefined;
    this.handed = { epoch: batch.epoch, rev: batch.to };
    this.enqueue(async (live) => {
      const key = { keyId: batch.key.keyId, key: await batch.key.key };
      const { verdict, journalEntries } = await appendJournal(
        this.db,
        key,
        { epoch: batch.epoch, from: batch.from, to: batch.to },
        {
          rows: [...batch.rows.values()],
          deleted: [...batch.deleted],
          imagesSeq: batch.imagesSeq,
        },
        live,
      );
      if (verdict === "stop") return false;
      if (journalEntries >= CATALOG_COMPACT_ENTRIES && live())
        await this.ask({ kind: "compact", key });
      return true;
    });
  }

  stop() {
    this.generation++;
    clearTimeout(this.timer);
    this.timer = undefined;
    this.handed = undefined;
    this.pending = undefined;
    this.frames = [];
    // A terminated worker's transaction never commits.
    this.endWorker("Catalog cache persistence stopped");
  }

  /** Stop, and drop the key, which must not outlive the session. */
  endSession() {
    this.stop();
    this.key = undefined;
  }

  private checkpoint(epoch: string, rev: number) {
    const frames = this.frames;
    const current = this.key;
    this.stop();
    if (!current) return;
    this.handed = { epoch, rev };
    this.enqueue(async (live) => {
      const key = { keyId: current.keyId, key: await current.key };
      if (!live()) return true;
      await this.ask(
        { kind: "checkpoint", key, epoch, rev, frames },
        frames.filter((frame) => typeof frame !== "string"),
      );
      return true;
    });
  }

  private add(
    rev: number,
    rows: readonly TaskCatalogRow[],
    deleted: readonly number[],
    imagesSeq?: number,
  ) {
    const handed = this.handed;
    if (!handed || !this.key) return;
    if (rev <= (this.pending?.to ?? handed.rev)) return;
    const batch = (this.pending ??= {
      epoch: handed.epoch,
      key: this.key,
      from: handed.rev,
      to: handed.rev,
      rows: new Map(),
      deleted: new Set(),
      imagesSeq: 0,
    });
    batch.to = rev;
    if (imagesSeq !== undefined) batch.imagesSeq = imagesSeq;
    for (const tid of deleted) {
      batch.rows.delete(tid);
      batch.deleted.add(tid);
    }
    for (const row of rows) batch.rows.set(row.tid, row);
    this.timer ??= setTimeout(() => {
      this.flush();
    }, CATALOG_APPEND_DELAY_MS);
  }

  /** Writes run one at a time, so an append follows its checkpoint. */
  private enqueue(write: (live: () => boolean) => Promise<boolean>) {
    const generation = this.generation;
    const live = () => generation === this.generation;
    this.writes = this.writes.then(async () => {
      if (!live()) return;
      try {
        if (await write(live)) return;
      } catch (error) {
        if (live()) console.warn("Catalog cache write failed", error);
      }
      if (live()) this.stop();
    });
  }

  private ask(
    request: DistributiveOmit<CatalogWorkerRequest, "id">,
    transfer: Transferable[] = [],
  ): Promise<void> {
    const worker = (this.worker ??= this.startWorker());
    const id = this.nextRequest++;
    return new Promise((resolve, reject) => {
      this.replies.set(id, { resolve, reject });
      worker.postMessage({ ...request, id }, transfer);
    });
  }

  private startWorker() {
    const worker = new Worker(
      new URL("./catalogCache.worker.ts", import.meta.url),
      { type: "module" },
    );
    worker.onmessage = ({ data }: MessageEvent<CatalogWorkerReply>) => {
      const reply = this.replies.get(data.id)!;
      this.replies.delete(data.id);
      if (data.error === undefined) reply.resolve();
      else reply.reject(new Error(data.error));
    };
    worker.onerror = (event) => {
      this.endWorker(`Catalog cache worker failed: ${event.message}`);
    };
    return worker;
  }

  private endWorker(reason: string) {
    this.worker?.terminate();
    this.worker = undefined;
    for (const { reject } of this.replies.values()) reject(new Error(reason));
    this.replies.clear();
  }
}

type DistributiveOmit<T, K extends keyof T> = T extends unknown
  ? Omit<T, K>
  : never;
