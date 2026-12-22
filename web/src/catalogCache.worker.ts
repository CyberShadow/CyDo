import {
  CATALOG_LOCK,
  compactCatalog,
  openCatalogDatabase,
  writeCheckpoint,
  type CatalogKeyRef,
} from "./catalogCache";
import { applyCatalogChange } from "./catalogCacheRules";
import type {
  TaskCatalogRow,
  TaskCatalogUpdatedMessage,
  TaskDeletedMessage,
  TasksListMessage,
  TaskUpdatedMessage,
} from "./generated/protocol";

export type CatalogWorkerRequest = { id: number; key: CatalogKeyRef } & (
  | {
      kind: "checkpoint";
      epoch: string;
      rev: number;
      /** The catalog frames of one full bootstrap, in wire order. */
      frames: (string | ArrayBuffer)[];
    }
  | { kind: "compact" }
);

export type CatalogWorkerReply = { id: number; error?: string };

type CatalogFrame =
  | TasksListMessage
  | TaskUpdatedMessage
  | TaskCatalogUpdatedMessage
  | TaskDeletedMessage;

function foldFrames(frames: (string | ArrayBuffer)[]) {
  const rows = new Map<number, TaskCatalogRow>();
  const decoder = new TextDecoder();
  for (const frame of frames) {
    const message = JSON.parse(
      typeof frame === "string" ? frame : decoder.decode(frame),
    ) as CatalogFrame;
    applyCatalogChange(rows, {
      rows:
        message.type === "tasks_list"
          ? message.tasks
          : message.type === "task_deleted"
            ? []
            : [message.task],
      deleted: message.type === "task_deleted" ? [message.tid] : [],
    });
  }
  return rows;
}

async function run(request: CatalogWorkerRequest) {
  const db = await openCatalogDatabase();
  if (!db) throw new Error("Catalog cache is unavailable");
  try {
    if (request.kind === "checkpoint")
      await navigator.locks.request(CATALOG_LOCK, () =>
        writeCheckpoint(db, request.key, request.epoch, request.rev, () =>
          foldFrames(request.frames),
        ),
      );
    else
      await navigator.locks.request(
        CATALOG_LOCK,
        { ifAvailable: true },
        async (lock) => {
          if (lock) await compactCatalog(db, request.key);
        },
      );
  } finally {
    db.close();
  }
}

addEventListener("message", (event: MessageEvent<CatalogWorkerRequest>) => {
  const { id } = event.data;
  run(event.data).then(
    () => {
      postMessage({ id } satisfies CatalogWorkerReply);
    },
    (error: unknown) => {
      postMessage({ id, error: String(error) } satisfies CatalogWorkerReply);
    },
  );
});
