import { expect, it } from "vitest";
import { CatalogRevision } from "./catalogRevision";
import { CatalogSync } from "./catalogSync";
import type { TasksListMessage } from "./protocol";

it("prunes retained tasks absent from every packet of the fallback list", () => {
  const sync = new CatalogSync();
  sync.list([1, 2, 3]);
  sync.completeList("original", 10);
  sync.resetConnection();

  sync.list([1]);
  sync.list([3, 4]);

  expect(sync.staleListTids([1, 2, 3, 4])).toEqual([2]);
  expect(sync.checkpoint).toEqual({ epoch: "original", rev: 10 });
  sync.completeList("replacement", 4);
  expect(sync.checkpoint).toEqual({ epoch: "replacement", rev: 4 });
});

it("keeps the applied checkpoint when a received delta is dropped", () => {
  const sync = new CatalogSync();
  const received = new CatalogRevision();
  const initial = {
    type: "tasks_list",
    complete: true,
    catalog_epoch: "server",
    catalog_rev: 10,
    draft_images_seq: 0,
    tasks: [],
  } satisfies TasksListMessage;
  received.observe(initial);
  sync.list([]);
  sync.completeList(initial.catalog_epoch, initial.catalog_rev);

  const applied = { type: "task_deleted", tid: 1, catalog_rev: 11 } as const;
  received.observe(applied);
  sync.applied(applied);

  // The socket validates this delta, but disconnect discards it before apply.
  received.observe({ type: "task_deleted", tid: 2, catalog_rev: 12 });
  sync.resetConnection();

  expect(received.rev).toBe(12);
  expect(sync.checkpoint).toEqual({ epoch: "server", rev: 11 });
  expect(sync.phase).toBe("awaiting");
});

it("waits for a full bootstrap on an undamaged connection before offering again", () => {
  const sync = new CatalogSync();
  sync.list([1]);
  sync.completeList("original", 10);

  sync.invalidate();
  sync.applied({ type: "task_deleted", tid: 2, catalog_rev: 11 });
  expect(sync.offer).toBeUndefined();

  sync.resetConnection();
  sync.list([1]);
  sync.invalidate();
  sync.list([2]);
  sync.completeList("replacement", 4);
  expect(sync.offer).toBeUndefined();

  sync.resetConnection();
  sync.list([1, 2]);
  sync.completeList("replacement", 5);
  expect(sync.offer).toEqual({ epoch: "replacement", rev: 5 });
});
