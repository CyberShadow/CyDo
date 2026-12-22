import { afterEach, beforeEach, expect, it, vi } from "vitest";
import {
  CATALOG_APPEND_DELAY_MS,
  CATALOG_COMPACT_ENTRIES,
  CatalogWriter,
} from "./catalogWriter";
import type { TaskCatalogRow } from "./generated/protocol";

const appendJournal = vi.hoisted(() => vi.fn());

vi.mock("./catalogCache", () => ({ appendJournal }));

const requests: { id: number; kind: string }[] = [];
const workers: MockWorker[] = [];
/** Keeps the worker from replying, as if its write were still running. */
let workerBusy = false;

class MockWorker {
  onmessage!: (message: { data: { id: number } }) => void;
  readonly terminate = vi.fn();

  constructor() {
    workers.push(this);
  }

  postMessage(request: { id: number; kind: string }) {
    requests.push(request);
    if (workerBusy) return;
    queueMicrotask(() => {
      this.onmessage({ data: { id: request.id } });
    });
  }
}

const row = (tid: number, title: string) => ({ tid, title }) as TaskCatalogRow;

function updated(rev: number, tid: number, title: string) {
  return {
    type: "task_catalog_updated",
    catalog_rev: rev,
    draft_images_seq: rev,
    task: row(tid, title),
  } as const;
}

const deleted = (rev: number, tid: number) =>
  ({ type: "task_deleted", catalog_rev: rev, tid }) as const;

function appended() {
  return appendJournal.mock.calls.map(([, , entry, change]) => ({
    entry: entry as unknown,
    change: change as unknown,
  }));
}

async function settle() {
  for (let i = 0; i < 20; i++) await Promise.resolve();
}

let writer: CatalogWriter;

beforeEach(() => {
  vi.useFakeTimers();
  vi.stubGlobal("Worker", MockWorker);
  appendJournal.mockResolvedValue({ verdict: "write", journalEntries: 1 });
  writer = new CatalogWriter({} as IDBDatabase);
  writer.setKey("key", Promise.resolve({} as CryptoKey));
  writer.restore("epoch", 10);
});

afterEach(() => {
  writer.endSession();
  appendJournal.mockReset();
  requests.length = 0;
  workers.length = 0;
  workerBusy = false;
  vi.restoreAllMocks();
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

it("appends one batch per delay, folded by tid", async () => {
  writer.applied(updated(11, 1, "first"));
  writer.applied(updated(12, 1, "second"));
  writer.applied(updated(13, 2, "gone"));
  writer.applied(deleted(14, 2));
  await vi.advanceTimersByTimeAsync(CATALOG_APPEND_DELAY_MS - 1);
  expect(appended()).toEqual([]);
  await vi.advanceTimersByTimeAsync(1);
  writer.applied(updated(15, 3, "next"));
  writer.flush();
  await settle();

  expect(appended()).toEqual([
    {
      entry: { epoch: "epoch", from: 10, to: 14 },
      change: {
        rows: [row(1, "second")],
        deleted: [2],
        imagesSeq: 13,
      },
    },
    {
      entry: { epoch: "epoch", from: 14, to: 15 },
      change: { rows: [row(3, "next")], deleted: [], imagesSeq: 15 },
    },
  ]);
});

it("ignores a change the cache already covers", async () => {
  writer.applied(updated(10, 1, "old"));
  writer.flush();
  await settle();
  expect(appended()).toEqual([]);
});

it.each([
  [
    "the cache refuses a batch",
    () => {
      appendJournal.mockResolvedValue({ verdict: "stop", journalEntries: 0 });
    },
  ],
  [
    "a write fails",
    () => {
      vi.spyOn(console, "warn").mockImplementation(() => {});
      appendJournal.mockRejectedValue(new Error("quota"));
    },
  ],
])("stops persisting after %s", async (_name, arrange) => {
  arrange();
  writer.applied(updated(11, 1, "refused"));
  writer.flush();
  await settle();
  writer.applied(updated(12, 1, "later"));
  writer.flush();
  await settle();
  expect(appendJournal).toHaveBeenCalledTimes(1);
});

it("compacts once the journal is full", async () => {
  appendJournal.mockResolvedValue({
    verdict: "write",
    journalEntries: CATALOG_COMPACT_ENTRIES - 1,
  });
  writer.applied(updated(11, 1, "below"));
  writer.flush();
  await settle();
  expect(requests).toEqual([]);

  appendJournal.mockResolvedValue({
    verdict: "write",
    journalEntries: CATALOG_COMPACT_ENTRIES,
  });
  writer.applied(updated(12, 1, "full"));
  writer.flush();
  await settle();
  expect(requests).toMatchObject([{ kind: "compact" }]);
});

const completeList = (rev: number) =>
  ({
    type: "tasks_list",
    complete: true,
    catalog_epoch: "epoch",
    catalog_rev: rev,
    draft_images_seq: 0,
    tasks: [] as TaskCatalogRow[],
  }) as const;

it.each(["stop", "endSession"] as const)(
  "runs no queued write after %s",
  async (end) => {
    let release!: () => void;
    appendJournal.mockReturnValueOnce(
      new Promise((resolve) => {
        release = () => {
          resolve({
            verdict: "write",
            journalEntries: CATALOG_COMPACT_ENTRIES,
          });
        };
      }),
    );
    for (const rev of [11, 12, 13]) {
      writer.applied(updated(rev, 1, "queued"));
      writer.flush();
    }
    await settle();
    const live = appendJournal.mock.calls[0]![4] as () => boolean;
    expect(live()).toBe(true);

    writer[end]();
    // The append in flight must not commit, or ask for a compaction.
    expect(live()).toBe(false);
    release();
    await settle();

    expect(appendJournal).toHaveBeenCalledTimes(1);
    expect(requests).toEqual([]);
  },
);

it.each(["stop", "endSession"] as const)(
  "terminates the worker with its checkpoint in flight on %s",
  async (end) => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    workerBusy = true;
    writer.applied(completeList(20));
    writer.applied(updated(21, 1, "queued behind the checkpoint"));
    writer.flush();
    await settle();
    expect(requests).toMatchObject([{ kind: "checkpoint" }]);

    writer[end]();
    await settle();

    expect(workers[0]!.terminate).toHaveBeenCalled();
    expect(appendJournal).not.toHaveBeenCalled();
    expect(warn).not.toHaveBeenCalled();

    // The queue is free for the next session's checkpoint.
    workerBusy = false;
    writer.setKey("next", Promise.resolve({} as CryptoKey));
    writer.applied(completeList(30));
    await settle();
    expect(requests).toMatchObject([{ rev: 20 }, { rev: 30 }]);
  },
);

it("writes nothing for a session that ended until it has a new key", async () => {
  writer.endSession();
  writer.applied(completeList(20));
  writer.applied(updated(21, 1, "after the session"));
  writer.flush();
  await settle();
  expect(requests).toEqual([]);
  expect(appendJournal).not.toHaveBeenCalled();
});
