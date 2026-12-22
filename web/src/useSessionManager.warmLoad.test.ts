// @vitest-environment jsdom

// The hook's warm load against the real Connection, with a fake socket. Node
// has no IndexedDB, so catalogCache is replaced and each test decides when the
// cached catalog finishes decoding.

import { h, render } from "preact";
import renderToString from "preact-render-to-string";
import { act } from "preact/test-utils";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { SessionView } from "./components/SessionView";
import { createDraftImageUploads } from "./draftImageUploads";
import { CREATE_DELAY_MS } from "./draftReconciler";
import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import { OverlayProvider } from "./overlay";
import type { TaskCatalogRow, TasksResumeMessage } from "./protocol";
import { TaskStore } from "./taskStore";
import { agentInfoEntry } from "./testFixtures/controlMessages";
import { testTaskActionRefusals } from "./testFixtures/taskActionRefusals";
import {
  tasksListFixture,
  taskUpdateFixture,
  type TaskSnapshotFixture,
} from "./test-support/taskSnapshots";
import { TransactionalIndexedDb } from "./test-support/transactionalIndexedDb";
import type { CachedRoots } from "./catalogCache";
import { rootRecord, type LiveManifest } from "./catalogCacheRules";
import {
  useDraftComposer,
  useTaskManager,
  type TaskManager,
} from "./useSessionManager";
import { TaskStoreContext } from "./useTaskStore";

type Rows = Map<number, TaskCatalogRow>;

const cache = vi.hoisted(() => ({
  db: {} as object | null,
  /** Open and read `indexedDB` with the real catalogCache. */
  browserDatabase: false,
  manifest: undefined as LiveManifest | undefined,
  rootDecodes: [] as {
    resolve: (roots: CachedRoots) => void;
    reject: (error: Error) => void;
  }[],
  decodes: [] as {
    resolve: (rows: Map<number, TaskCatalogRow>) => void;
    reject: (error: Error) => void;
  }[],
  purge: vi.fn(() => Promise.resolve()),
  discard: vi.fn(() => Promise.resolve()),
  append: vi.fn<(...args: unknown[]) => Promise<unknown>>(() =>
    Promise.resolve({ verdict: "write", journalEntries: 1 }),
  ),
}));

vi.mock("./catalogCache", async (importOriginal) => {
  const actual = await importOriginal<typeof import("./catalogCache")>();
  return {
    CATALOG_LOCK: "cydo-catalog",
    openCatalogDatabase: () =>
      cache.browserDatabase
        ? actual.openCatalogDatabase()
        : Promise.resolve(cache.db),
    readCatalog: (
      db: IDBDatabase,
      onManifest: (manifest: LiveManifest | undefined) => void,
    ) =>
      cache.browserDatabase
        ? actual.readCatalog(db, onManifest)
        : Promise.resolve().then(() => {
            onManifest(cache.manifest);
            return {
              manifest: cache.manifest,
              snapshot: undefined,
              journal: [],
            };
          }),
    importCatalogKey: () => Promise.resolve({}),
    decodeRoots: () =>
      new Promise<CachedRoots>((resolve, reject) => {
        cache.rootDecodes.push({ resolve, reject });
      }),
    decodeCatalog: () =>
      new Promise<Map<number, TaskCatalogRow>>((resolve, reject) => {
        cache.decodes.push({ resolve, reject });
      }),
    setLogoutPurgeTarget: () => {},
    purgeCatalog: cache.purge,
    discardCatalog: cache.discard,
    appendJournal: cache.append,
    purgeCatalogForLogout: () => {},
  };
});

vi.mock("preact-iso", () => ({
  useLocation: () => ({ path: location.pathname, route: vi.fn() }),
}));

const epoch = "e".repeat(32);
const keyId = "0123456789abcdef";
const baseRev = 10;
const rootTid = 40;
const focusTid = 42;
const childTid = 43;
/** Never deleted and outside the focus closure: present only when complete. */
const unrelatedTid = 44;

const sockets: MockWebSocket[] = [];

class MockWebSocket {
  static readonly OPEN = 1;
  readonly readyState = MockWebSocket.OPEN;
  readonly sent: Record<string, unknown>[] = [];
  onmessage!: (message: MessageEvent<string>) => void;
  onclose!: () => void;
  readonly close = vi.fn();

  constructor(readonly url: string) {
    sockets.push(this);
  }

  send(data: string) {
    this.sent.push(JSON.parse(data) as Record<string, unknown>);
  }

  receive(frame: object) {
    this.onmessage(
      new MessageEvent("message", { data: JSON.stringify(frame) }),
    );
  }

  param(name: string) {
    return new URL(this.url).searchParams.get(name);
  }

  frames(type: string) {
    return this.sent.filter((frame) => frame.type === type);
  }
}

/** Records what the writer asks of its worker, and succeeds. */
const workerRequests: Record<string, unknown>[] = [];

class MockWorker {
  onmessage!: (message: { data: { id: number } }) => void;

  postMessage(request: Record<string, unknown> & { id: number }) {
    workerRequests.push(request);
    queueMicrotask(() => {
      this.onmessage({ data: { id: request.id } });
    });
  }

  terminate() {}
}

function row(tid: number, fields: Partial<TaskSnapshotFixture> = {}) {
  return taskUpdateFixture({
    action_refusals: testTaskActionRefusals,
    tid,
    child_count: 0,
    status: "alive",
    alive: true,
    workspace: "source",
    project_path: "/source-project",
    title: `base ${tid}`,
    ...fields,
  }).task;
}

function baseCatalog(): Rows {
  return new Map(
    [
      row(rootTid),
      row(focusTid, { parent_tid: rootTid, relation_type: "subtask" }),
      row(childTid, { parent_tid: focusTid, relation_type: "subtask" }),
      row(unrelatedTid),
      row(45),
      row(46, { parent_tid: 45, relation_type: "subtask" }),
      row(47),
    ].map((task) => [task.tid, task]),
  );
}

function focusClosure(rows: Rows) {
  return [...rows.values()].filter(
    (task) =>
      task.tid === rootTid ||
      task.tid === focusTid ||
      task.parent_tid === focusTid,
  );
}

function summary(rows: Iterable<{ tid: number | null; title?: string }>) {
  return Object.fromEntries(
    Array.from(rows, (task) => [task.tid!, task.title]),
  );
}

const frames = new Map<number, FrameRequestCallback>();
const addToast = vi.fn();
let frameId = 0;
let hidden = true;
let root: HTMLDivElement;
let manager: TaskManager;
let draftView: ReturnType<typeof useDraftComposer>;
/** The store contents after each publication. */
let publications: Record<number, string | undefined>[];
/** The connection stage of each render. */
let renderedStages: (string | undefined)[];

function DraftProbe() {
  draftView = useDraftComposer(manager.draftComposer);
  return null;
}

// The path prop only re-renders after a navigation.
function Probe({ path }: { path: string }) {
  manager = useTaskManager(addToast);
  renderedStages.push(manager.connectionWait?.stage);
  return h("div", { "data-path": path }, h(DraftProbe, {}));
}

function stored() {
  const tasks: { tid: number | null; title?: string }[] = [];
  manager.store.forEachTask((task) => tasks.push(task));
  return summary(tasks);
}

async function settle() {
  for (let i = 0; i < 10; i++) await Promise.resolve();
}

async function step(deliver: () => void = () => {}) {
  await act(async () => {
    deliver();
    await settle();
  });
}

async function advanceFrames() {
  await step(() => {
    const callbacks = [...frames.values()];
    frames.clear();
    for (const callback of callbacks) callback(0);
  });
}

async function drainFrames() {
  while (frames.size) await advanceFrames();
}

async function renderApp() {
  await step(() => {
    render(h(Probe, { path: location.pathname }), root);
  });
}

async function connect() {
  await renderApp();
  expect(sockets).toHaveLength(1);
  return sockets[0]!;
}

function handshake(socket: MockWebSocket) {
  socket.receive({
    type: "server_status",
    protocol_fingerprint: PROTOCOL_FINGERPRINT,
    build_id: "",
    dev_mode: false,
    auth_enabled: true,
    ui: {
      config_editor: {
        enabled: false,
        config_path: "/config/config.yaml",
        workspace: "",
        project_path: "",
        files: [],
      },
      performance: {
        rendered_tasks: {
          target: 4,
          unrender_after_ms: 300_000,
          idle_delay_ms: 2_000,
        },
      },
      history: { initial_events: 50 },
      usage: { coloring: "pace", remaining: false },
      sidebar: { order: "oldest_first", sort: "creation" },
    },
    heic_conversion: { available: false },
  });
  socket.receive({
    type: "workspaces_list",
    workspaces: [
      {
        name: "source",
        projects: [
          {
            name: "project",
            path: "/source-project",
            virtual: false,
            exists: true,
          },
        ],
        default_agent: "claude",
        default_task_type: "entry",
        discovery: "ready",
      },
    ],
  });
}

const catalogKey = (id = keyId) => ({
  type: "catalog_key",
  key_id: id,
  key: "a2V5",
});

function resume(
  catalogRev: number,
  tasks: TaskCatalogRow[],
  deleted: number[] = [],
  historyTid?: number,
): TasksResumeMessage {
  return {
    type: "tasks_resume",
    catalog_epoch: epoch,
    base_rev: baseRev,
    catalog_rev: catalogRev,
    draft_images_seq: 0,
    tasks,
    deleted,
    history_tid: historyTid,
  };
}

const update = (catalogRev: number, task: TaskCatalogRow) => ({
  type: "task_catalog_updated",
  catalog_rev: catalogRev,
  draft_images_seq: 0,
  task,
});

const deletion = (catalogRev: number, tid: number) => ({
  type: "task_deleted",
  catalog_rev: catalogRev,
  tid,
});

function fullList(rows: TaskCatalogRow[], rev: number) {
  return {
    ...tasksListFixture([], true),
    catalog_epoch: epoch,
    catalog_rev: rev,
    tasks: rows,
  };
}

const historyStart = (tid: number) => ({
  type: "task_history_start",
  tid,
  epoch: "0".repeat(32),
  generation: 1,
  outline: [],
  total: 0,
  window_start: 0,
  history_length: 0,
  user_before_window: false,
});

const historyEnd = (tid: number) => ({ type: "task_history_end", tid });

async function decode(rows: Rows) {
  expect(cache.decodes).toHaveLength(1);
  await step(() => {
    cache.decodes[0]!.resolve(new Map(rows));
  });
}

async function decodeRoots(rows: Rows) {
  expect(cache.rootDecodes).toHaveLength(1);
  await step(() => {
    cache.rootDecodes[0]!.resolve({ record: rootRecord(rows), changes: [] });
  });
}

/** The rows a cold load's first packet holds without a focused task. */
const shownRoots = (rows: Rows) =>
  [...rows.values()].filter((task) => !task.parent_tid && !task.archived);

/** Seeded mulberry32. */
function random(seed: number) {
  let state = seed;
  return (bound: number) => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), state | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) % bound;
  };
}

beforeEach(() => {
  history.replaceState(null, "", `/source/project/task/${focusTid}`);
  hidden = true;
  cache.db = {};
  cache.manifest = {
    epoch,
    keyId,
    snapshotRev: baseRev,
    rev: baseRev,
    journalEntries: 0,
  };
  cache.decodes = [];
  cache.rootDecodes = [];
  cache.browserDatabase = false;
  publications = [];
  renderedStages = [];
  draftView = null;
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
  vi.spyOn(document, "hidden", "get").mockImplementation(() => hidden);
  vi.stubGlobal("indexedDB", {});
  vi.stubGlobal("WebSocket", MockWebSocket);
  vi.stubGlobal("Worker", MockWorker);
  vi.stubGlobal("CSS", { supports: () => false, escape: (s: string) => s });
  vi.stubGlobal("matchMedia", () =>
    Object.assign(new EventTarget(), { matches: false }),
  );
  vi.stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => {
    frames.set(++frameId, callback);
    return frameId;
  });
  vi.stubGlobal("cancelAnimationFrame", (id: number) => frames.delete(id));
  for (const method of ["publish", "insertCatalog"] as const) {
    const original = TaskStore.prototype[method] as (
      this: TaskStore,
      ...args: unknown[]
    ) => void;
    vi.spyOn(TaskStore.prototype, method).mockImplementation(function (
      this: TaskStore,
      ...args: unknown[]
    ) {
      original.apply(this, args);
      publications.push(stored());
    });
  }
  root = document.createElement("div");
  document.body.appendChild(root);
});

afterEach(async () => {
  await step(() => {
    render(null, root);
  });
  root.remove();
  addToast.mockClear();
  cache.purge.mockClear();
  cache.discard.mockClear();
  cache.append.mockClear();
  frames.clear();
  sockets.length = 0;
  workerRequests.length = 0;
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

describe("staged warm load", () => {
  /**
   * A server catalog that changed since the cached revision and keeps changing
   * after the resume, as the frames a socket receives.
   */
  function scenario(next: (bound: number) => number, focused: boolean) {
    const base = baseCatalog();
    const server = new Map(base);
    const changed = new Set<number>();
    const deleted = new Set<number>();
    let rev = baseRev;
    let nextTid = 50;
    const mutate = (label: string) => {
      rev++;
      const kind = next(5);
      if (kind === 0) {
        const tid = nextTid++;
        const parent = [undefined, focusTid, 45][next(3)];
        server.set(
          tid,
          row(tid, {
            title: `${label} ${rev}`,
            ...(parent && server.has(parent)
              ? { parent_tid: parent, relation_type: "subtask" }
              : {}),
          }),
        );
        return { tid, deleted: false };
      }
      const removable = [...server.keys()].filter(
        (tid) => ![rootTid, focusTid, childTid, unrelatedTid, 45].includes(tid),
      );
      if (kind === 1 && removable.length) {
        const tid = removable[next(removable.length)]!;
        server.delete(tid);
        return { tid, deleted: true };
      }
      const tids = [...server.keys()];
      const tid = tids[next(tids.length)]!;
      const task = server.get(tid)!;
      server.set(tid, {
        ...task,
        title: `${label} ${rev}`,
        archived: kind === 2 ? !task.archived : task.archived,
      });
      return { tid, deleted: false };
    };

    for (let count = 1 + next(6); count > 0; count--) {
      const change = mutate("resume");
      if (change.deleted) {
        changed.delete(change.tid);
        deleted.add(change.tid);
      } else changed.add(change.tid);
    }
    const resumeRev = rev;
    const resumed = new Map(server);
    const resumeRows = new Map(
      [
        ...(focused ? focusClosure(resumed) : []),
        ...[...changed].map((tid) => resumed.get(tid)!),
      ].map((task) => [task.tid, task]),
    );

    // Marks pending at join are flushed before the resume, so those deltas
    // already carry the resumed state.
    let early = baseRev;
    const beforeResume: object[] = [];
    for (const tid of [...changed, ...deleted]) {
      if (next(3) || early >= resumeRev) continue;
      early++;
      beforeResume.push(
        resumed.has(tid)
          ? update(early, resumed.get(tid)!)
          : deletion(early, tid),
      );
    }

    const live: object[] = [];
    for (let count = next(7); count > 0; count--) {
      const change = mutate("live");
      live.push(
        change.deleted
          ? deletion(rev, change.tid)
          : update(rev, server.get(change.tid)!),
      );
    }
    return {
      base,
      resumed,
      server,
      finalRev: rev,
      beforeResume,
      live,
      resume: resume(
        resumeRev,
        [...resumeRows.values()],
        [...deleted],
        focused && next(3) ? focusTid : undefined,
      ),
    };
  }

  it.each(Array.from({ length: 120 }, (_, seed) => seed))(
    "reaches the server's catalog for arrival order %i",
    async (seed) => {
      const next = random(seed);
      const focused = next(4) !== 0;
      if (!focused) history.replaceState(null, "", "/");
      const { base, resumed, server, finalRev, beforeResume, live, ...rest } =
        scenario(next, focused);
      const replayed = rest.resume.history_tid !== undefined;
      hidden = next(2) === 0;
      const socket = await connect();
      expect([
        socket.param("catalog_epoch"),
        socket.param("catalog_rev"),
        socket.param("catalog_key"),
      ]).toEqual([epoch, String(baseRev), keyId]);

      const wire: object[] = [...beforeResume];
      const keyAt = next(wire.length + 1);
      wire.splice(keyAt, 0, catalogKey());
      wire.push(rest.resume);
      const resumeAt = wire.length - 1;
      wire.push(...live);
      // The pushed replay follows the resume, among the live frames.
      let end: object | undefined;
      if (replayed) {
        end = historyEnd(focusTid);
        const startAt = resumeAt + 1 + next(wire.length - resumeAt);
        wire.splice(startAt, 0, historyStart(focusTid));
        wire.splice(startAt + 1 + next(wire.length - startAt), 0, end);
      }
      // How many deliveries each decode takes once it has started.
      const rootsDelay = next(wire.length);
      const decodeDelay = next(wire.length);

      await step(() => {
        handshake(socket);
      });
      let keySeen = false;
      let resumeSeen = false;
      let framesSinceEnd: number | undefined;
      let decodeSeen = false as boolean;
      let rootsSeen = false as boolean;
      let sinceRootsStarted = 0;
      let sinceStarted = 0;
      let checked = 0;
      let complete = false;
      const fold = summary(resumed.values());
      // What is shown before the cache: the focus group of the resume, or the
      // top-level tasks as of the resume.
      const firstRows = summary(
        focused ? focusClosure(resumed) : shownRoots(resumed),
      );
      // A task that is never among the first rows, and never deleted.
      const marker = focused ? unrelatedTid : childTid;
      const check = () => {
        const mayDecode =
          keySeen &&
          resumeSeen &&
          (focused
            ? !replayed ||
              (framesSinceEnd !== undefined && (hidden || framesSinceEnd >= 2))
            : rootsSeen);
        if (!mayDecode) expect(cache.decodes).toHaveLength(0);
        for (; checked < publications.length; checked++) {
          const published = publications[checked]!;
          if (complete) continue;
          if (published[marker] === undefined) {
            if (Object.keys(published).length)
              expect(published).toEqual(firstRows);
            continue;
          }
          expect(resumeSeen && decodeSeen).toBe(true);
          // One publication: nothing older than the resume, nothing newer.
          expect(published).toEqual(fold);
          complete = true;
        }
        if (manager.loadingOtherTasks) {
          expect(complete).toBe(false);
          expect(resumeSeen).toBe(true);
          // The roots are applied by a later frame in a visible page.
          expect(focused ? [firstRows] : [{}, firstRows]).toContainEqual(
            stored(),
          );
          if (!rootsSeen && !focused) expect(stored()).toEqual({});
          // A task with children is never shown as having none.
          if (!focused)
            manager.store.forEachTask((task) => {
              if ([...resumed.values()].some((c) => c.parent_tid === task.tid))
                expect(task.childCount).toBeGreaterThan(0);
            });
        }
      };
      const advance = async () => {
        await advanceFrames();
        if (framesSinceEnd !== undefined) framesSinceEnd++;
        check();
      };
      const finishRoots = async () => {
        rootsSeen = true;
        await decodeRoots(base);
        check();
      };
      const finishDecode = async () => {
        decodeSeen = true;
        await decode(base);
        check();
      };

      for (const [index, frame] of wire.entries()) {
        await step(() => {
          socket.receive(frame);
        });
        if (index === keyAt) keySeen = true;
        if (index === resumeAt) resumeSeen = true;
        if (frame === end) framesSinceEnd = 0;
        check();
        if (next(3) === 0) await advance();
        if (
          !rootsSeen &&
          cache.rootDecodes.length &&
          sinceRootsStarted++ >= rootsDelay
        )
          await finishRoots();
        if (
          !decodeSeen &&
          cache.decodes.length &&
          sinceStarted++ >= decodeDelay
        ) {
          await finishDecode();
          if (next(2) === 0) await advance();
        }
      }
      while (frames.size) await advance();
      if (!focused && !rootsSeen) {
        await finishRoots();
        while (frames.size) await advance();
      }
      expect(cache.rootDecodes).toHaveLength(focused ? 0 : 1);
      if (!decodeSeen) {
        await finishDecode();
        while (frames.size) await advance();
      }

      expect(complete).toBe(true);
      expect(manager.loadingOtherTasks).toBe(false);
      expect(stored()).toEqual(summary(server.values()));
      expect(manager.tasksLoaded).toBe(true);
      expect(addToast).not.toHaveBeenCalled();

      // The journal covers the change since the cache, not the whole fold.
      hidden = true;
      await step(() => {
        document.dispatchEvent(new Event("visibilitychange"));
      });
      expect(cache.append).toHaveBeenCalledTimes(1);
      const [, , entry, change] = cache.append.mock.calls[0]!;
      expect(entry).toEqual({ epoch, from: baseRev, to: finalRev });
      const journaled = new Map(base);
      const { rows, deleted } = change as {
        rows: TaskCatalogRow[];
        deleted: number[];
      };
      const announced = new Set(
        (live as { task?: TaskCatalogRow }[])
          .flatMap(({ task }) => task ?? [])
          .concat(rest.resume.tasks)
          .map((task) => task.tid),
      );
      expect(rows.filter(({ tid }) => !announced.has(tid))).toEqual([]);
      for (const tid of deleted) journaled.delete(tid);
      for (const task of rows) journaled.set(task.tid, task);
      expect(summary(journaled.values())).toEqual(summary(server.values()));

      // An in-memory resync offers the latest revision, without the key ID.
      vi.stubGlobal(
        "fetch",
        vi.fn().mockResolvedValue({ status: 204, ok: true }),
      );
      await step(() => {
        socket.onclose();
      });
      await act(async () => {
        await vi.advanceTimersByTimeAsync(5000);
      });
      expect(sockets).toHaveLength(2);
      expect(sockets[1]!.param("catalog_rev")).toBe(String(finalRev));
      expect(sockets[1]!.param("catalog_key")).toBeNull();
    },
  );

  async function warmSocket() {
    const socket = await connect();
    await step(() => {
      handshake(socket);
      socket.receive(catalogKey());
    });
    return socket;
  }

  const base = baseCatalog();
  const newer = (tid: number, title: string) => ({ ...base.get(tid)!, title });

  it("shows only the focus group, loading, until the cache is decoded", async () => {
    const socket = await warmSocket();
    await step(() => {
      socket.receive(
        resume(12, [
          base.get(rootTid)!,
          base.get(focusTid)!,
          base.get(childTid)!,
          newer(47, "changed elsewhere"),
        ]),
      );
      socket.receive(update(13, newer(focusTid, "live focus")));
    });

    expect(manager.loadingOtherTasks).toBe(true);
    expect(stored()).toEqual(summary(focusClosure(base)));

    await decode(base);
    expect(manager.loadingOtherTasks).toBe(false);
    expect(stored()).toEqual({
      ...summary(base.values()),
      [focusTid]: "live focus",
      47: "changed elsewhere",
    });
  });

  it("shows the top-level tasks as of the resume, then decodes", async () => {
    history.replaceState(null, "", "/");
    hidden = false;
    const socket = await warmSocket();
    await decodeRoots(base);
    expect(publications).toEqual([]);

    await step(() => {
      socket.receive(
        resume(
          14,
          [
            newer(unrelatedTid, "renamed"),
            newer(childTid, "changed descendant"),
            row(45, { archived: true }),
            row(60, { title: "created" }),
          ],
          [47],
        ),
      );
    });
    const early = {
      [rootTid]: `base ${rootTid}`,
      [unrelatedTid]: "renamed",
      60: "created",
    };
    // The frame that applies the resume, then the two around its paint.
    await advanceFrames();
    expect(stored()).toEqual(early);
    expect(manager.loadingOtherTasks).toBe(true);
    expect(manager.store.getByTid(rootTid)!.childCount).toBeGreaterThan(0);
    expect(cache.decodes).toEqual([]);
    await advanceFrames();
    expect(cache.decodes).toEqual([]);
    await advanceFrames();
    expect(cache.decodes).toHaveLength(1);

    await decode(base);
    await drainFrames();
    expect(manager.loadingOtherTasks).toBe(false);
    expect(manager.tasksLoaded).toBe(true);
    expect(stored()).toEqual({
      ...summary(base.values()),
      [unrelatedTid]: "renamed",
      [childTid]: "changed descendant",
      47: undefined,
      60: "created",
    });
  });

  /** Rows that the full list does not have, so that showing one is seen. */
  const cachedOnly: Rows = new Map(
    [
      row(70, { title: "cached only" }),
      row(focusTid, { title: "cached title" }),
    ].map((task) => [task.tid, task]),
  );

  async function finishRootDecodes() {
    for (const { resolve } of cache.rootDecodes)
      await step(() => {
        resolve({ record: rootRecord(cachedOnly), changes: [] });
      });
  }

  it.each([
    ["focused", "after it is applied", `/source/project/task/${focusTid}`],
    ["home", "before it arrives", "/"],
    ["home", "before it is applied", "/"],
    ["home", "after it is applied", "/"],
  ])(
    "shows nothing cached on a %s page refused with a full list, roots decoded %s",
    async (_name, decoded, path) => {
      history.replaceState(null, "", path);
      const socket = await warmSocket();
      hidden = false;
      if (decoded === "before it arrives") await finishRootDecodes();
      await drainFrames();
      await step(() => {
        socket.receive(update(5, row(60, { title: "held before the list" })));
        socket.receive(
          fullList([row(focusTid, { title: "from the list" })], 20),
        );
      });
      if (decoded === "before it is applied") await finishRootDecodes();
      await drainFrames();
      if (decoded === "after it is applied") await finishRootDecodes();
      await drainFrames();

      expect(cache.rootDecodes).toHaveLength(path === "/" ? 1 : 0);
      expect(cache.decodes).toEqual([]);
      for (const published of publications) {
        expect(published).not.toHaveProperty("70");
        expect(Object.values(published)).not.toContain("cached title");
      }
      expect(stored()).toEqual({
        [focusTid]: "from the list",
        60: "held before the list",
      });
      expect(manager.tasksLoaded).toBe(true);
      expect(manager.loadingOtherTasks).toBe(false);
      expect(cache.append).not.toHaveBeenCalled();

      // The catalog base survives: the reconnect offers the list's revision.
      vi.stubGlobal(
        "fetch",
        vi.fn().mockResolvedValue({ status: 204, ok: true }),
      );
      await step(() => {
        socket.onclose();
      });
      await act(async () => {
        await vi.advanceTimersByTimeAsync(5000);
      });
      expect(sockets[1]!.param("catalog_epoch")).toBe(epoch);
      expect(sockets[1]!.param("catalog_rev")).toBe("20");
    },
  );

  it("checkpoints exactly the frames of a full bootstrap", async () => {
    const socket = await warmSocket();
    hidden = false;
    const bootstrap = [
      update(5, row(60)),
      { ...tasksListFixture([], false), tasks: [row(focusTid)] },
      fullList([row(45)], 20),
      // After the completion: journaled, not part of the snapshot.
      update(21, row(61)),
    ];
    await step(() => {
      socket.receive(bootstrap[0]!);
      socket.receive(bootstrap[1]!);
    });
    // The first packet pauses the socket for two frames.
    await drainFrames();
    // The completion is still unapplied when the next delta arrives.
    await step(() => {
      socket.receive(bootstrap[2]!);
      socket.receive(bootstrap[3]!);
    });
    await drainFrames();
    expect(workerRequests).toMatchObject([
      { kind: "checkpoint", epoch, rev: 20, key: { keyId } },
    ]);
    expect(
      (workerRequests[0]!.frames as string[]).map(
        (frame) => JSON.parse(frame) as unknown,
      ),
    ).toEqual(JSON.parse(JSON.stringify(bootstrap.slice(0, 3))));
  });

  it.each([
    ["focused", `/source/project/task/${focusTid}`],
    ["home", "/"],
  ])(
    "never decodes a cache sealed for another key on a %s page",
    async (_name, path) => {
      history.replaceState(null, "", path);
      const socket = await connect();
      await step(() => {
        handshake(socket);
        socket.receive(catalogKey("fedcba9876543210"));
      });
      // Before the list, which would end the load and hide a decode.
      expect(cache.rootDecodes).toEqual([]);
      await step(() => {
        socket.receive(fullList([row(focusTid)], 3));
      });
      expect(cache.decodes).toEqual([]);
      expect(stored()).toEqual({ [focusTid]: `base ${focusTid}` });
    },
  );

  it.each([
    ["there is no cached manifest", {}],
    ["the database cannot be opened", null],
  ])("connects without a base when %s", async (_name, db) => {
    cache.db = db;
    cache.manifest = undefined;
    const socket = await connect();
    expect(socket.param("catalog_epoch")).toBeNull();
    expect(socket.param("catalog_key")).toBeNull();
    await step(() => {
      handshake(socket);
      socket.receive(catalogKey());
      socket.receive(fullList([row(focusTid)], 3));
    });
    expect(stored()).toEqual({ [focusTid]: `base ${focusTid}` });
  });

  it("forgets the cache when the socket drops during the warm load", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn().mockResolvedValue({ status: 204, ok: true }),
    );
    const socket = await warmSocket();
    await step(() => {
      socket.receive(resume(10, focusClosure(base)));
    });
    expect(manager.loadingOtherTasks).toBe(true);

    await step(() => {
      socket.onclose();
    });
    expect(manager.loadingOtherTasks).toBe(false);
    await act(async () => {
      await vi.advanceTimersByTimeAsync(5000);
    });
    expect(sockets[1]!.param("catalog_epoch")).toBeNull();
    expect(sockets[1]!.param("catalog_key")).toBeNull();

    // A late decode of the abandoned load changes nothing.
    await step(() => {
      handshake(sockets[1]!);
    });
    await decode(base);
    expect(stored()).not.toHaveProperty(String(unrelatedTid));
  });

  it.each([
    ["the upgrade is refused", []],
    ["the socket drops before its key", [handshake]],
    [
      "a live session's reconnect is refused",
      [
        (socket: MockWebSocket) => {
          handshake(socket);
          socket.receive(catalogKey());
          socket.receive(fullList([row(focusTid)], 3));
        },
        () => {},
      ],
    ],
  ])(
    "purges the cache it read when the session has ended: %s",
    async (_name, connections) => {
      const probe = vi.fn().mockResolvedValue({ status: 204, ok: true });
      vi.stubGlobal("fetch", probe);
      await connect();
      for (const [index, serve] of connections.entries()) {
        await step(() => {
          serve(sockets[index]!);
        });
        if (index === connections.length - 1) break;
        await step(() => {
          sockets[index]!.onclose();
        });
        await act(async () => {
          await vi.advanceTimersByTimeAsync(5000);
        });
      }
      probe.mockResolvedValue({ status: 401, ok: false });
      await step(() => {
        sockets.at(-1)!.onclose();
      });
      await act(async () => {
        await vi.advanceTimersByTimeAsync(5000);
      });
      expect(sockets).toHaveLength(Math.max(connections.length, 1));
      expect(manager.signedOut).toBe(true);
      expect(cache.purge).toHaveBeenCalledExactlyOnceWith(
        cache.db,
        expect.arrayContaining([keyId]),
      );
    },
  );

  it("purges under both the key it read and the key it was sent", async () => {
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue({ status: 401 }));
    const socket = await connect();
    await step(() => {
      handshake(socket);
      socket.receive(catalogKey("fedcba9876543210"));
      socket.onclose();
    });
    await act(async () => {
      await vi.advanceTimersByTimeAsync(5000);
    });
    expect(cache.purge).toHaveBeenCalledExactlyOnceWith(cache.db, [
      "fedcba9876543210",
      keyId,
    ]);
  });

  function type(text: string) {
    manager.ordinaryDraftStore.edit(manager.getByTid(focusTid)!.uuid, text);
  }

  function typed() {
    return manager.readInputDraft(focusTid);
  }

  /** The focus group is shown and its pushed replay is still to come. */
  async function focusPane() {
    const socket = await warmSocket();
    await step(() => {
      socket.receive(resume(10, focusClosure(base), [], focusTid));
    });
    expect(manager.loadingOtherTasks).toBe(true);
    expect(cache.decodes).toEqual([]);
    return socket;
  }

  /** The whole pushed replay, which lets a hidden page decode. */
  async function finishReplay(socket: MockWebSocket) {
    expect(cache.decodes).toEqual([]);
    await step(() => {
      socket.receive(historyStart(focusTid));
      socket.receive(historyEnd(focusTid));
    });
    expect(cache.decodes).toHaveLength(1);
  }

  it("keeps an early draft and its pending write through the cache merge", async () => {
    const socket = await focusPane();
    const uuid = manager.getByTid(focusTid)!.uuid;
    await step(() => {
      type("typed early");
    });
    await step(() => {
      manager.saveDraft(focusTid, "blur");
    });
    expect(socket.frames("set_draft")).toMatchObject([
      { tid: focusTid, content: "typed early" },
    ]);
    await step(() => {
      type("typed early, then more");
    });
    await finishReplay(socket);
    const requests = manager.getByTid(focusTid)!.historyRequests;

    await decode(base);

    expect(typed()).toBe("typed early, then more");
    expect(manager.getByTid(focusTid)!.uuid).toBe(uuid);
    expect(manager.getByTid(focusTid)!.historyRequests).toEqual(requests);
    expect(socket.frames("request_history")).toEqual([]);
    expect(socket.frames("set_draft")).toHaveLength(1);
    expect(addToast).not.toHaveBeenCalled();
  });

  function transcript() {
    const noop = () => {};
    return renderToString(
      h(
        TaskStoreContext.Provider,
        { value: manager.store },
        h(OverlayProvider, {
          children: h(SessionView, {
            heicConversion: { available: false },
            getHeicConversion: () => ({ available: false }),
            uuid: manager.getByTid(focusTid)!.uuid,
            connectionStatus: "connected",
            tasksLoading: false,
            isActive: true,
            onSend: () => true,
            onSetPaused: noop,
            onSetArchived: noop,
            onInterrupt: noop,
            onKill: noop,
            onCloseStdin: noop,
            onResume: noop,
            onFork: noop,
            onCompactTask: noop,
            onUndo: noop,
            onUndoConfirm: noop,
            onUndoDismiss: noop,
            onUnsend: noop,
            onAgentDialogResponse: noop,
            ordinaryDraftStore: manager.ordinaryDraftStore,
            draftImageUploads: createDraftImageUploads(vi.fn()),
            onAskUserDraftEdit: noop,
            onAskUserDraftSave: noop,
            onAskUserResponse: noop,
            onPermissionDraftEdit: noop,
            onPermissionDraftSave: noop,
            onPermissionPromptResponse: noop,
            onPermissionPromptCancelTimeout: noop,
            theme: "dark",
            onToggleTheme: noop,
            onToggleSidebar: noop,
          }),
        }),
      ),
    );
  }

  const occurrences = (html: string, text: string) =>
    html.split(text).length - 1;

  async function send(text: string) {
    let accepted = false;
    await step(() => {
      accepted = manager.send(manager.getByTid(focusTid)!.uuid, text);
    });
    return accepted;
  }

  it("shows a send from the early focus pane once, as pending, until settled", async () => {
    const socket = await focusPane();
    expect(await send("Sent early")).toBe(true);
    const [seal] = socket.frames("seal_draft") as {
      item_id: string;
      correlation_id: string;
    }[];

    const pending = manager.getByTid(focusTid)!;
    expect(pending.pendingSeals).toMatchObject([{ id: seal!.item_id }]);
    expect(pending.composerSendBlock).toBe("submitting");
    expect(await send("Sent early")).toBe(false);
    expect(cache.decodes).toEqual([]);

    // The server's replies are held; the transcript confirmation is not.
    await step(() => {
      socket.receive({
        type: "draft_updated",
        tid: focusTid,
        rev: 1,
        op: "seal",
        text: "",
        correlation_id: seal!.correlation_id,
        outbox: [
          {
            id: seal!.item_id,
            state: "queued",
            text: "Sent early",
            images: [],
          },
        ],
      });
      socket.receive({
        type: "task_write_result",
        tid: focusTid,
        correlation_id: seal!.correlation_id,
      });
      socket.receive({
        type: "task_history_start",
        tid: focusTid,
        epoch: "0".repeat(32),
        generation: 1,
        outline: [],
        total: 1,
        window_start: 0,
        history_length: 1,
        user_before_window: false,
      });
      socket.receive({
        tid: focusTid,
        seq: 0,
        base: null,
        event: {
          type: "item/started",
          item_type: "user_message",
          item_id: seal!.item_id,
          uuid: seal!.item_id,
          content: [{ type: "text", text: "Sent early" }],
        },
      });
      socket.receive({ type: "task_history_end", tid: focusTid });
    });
    expect(manager.getByTid(focusTid)!.messages).toHaveLength(1);
    expect(manager.getByTid(focusTid)!.pendingSeals).toHaveLength(1);
    expect(occurrences(transcript(), "Sent early")).toBe(1);

    await decode(base);
    expect(manager.getByTid(focusTid)!.pendingSeals).toEqual([]);
    expect(manager.getByTid(focusTid)!.composerSendBlock).toBeNull();
    expect(occurrences(transcript(), "Sent early")).toBe(1);
    expect(socket.frames("seal_draft")).toHaveLength(1);
    expect(addToast).not.toHaveBeenCalled();
  });

  async function failDecode() {
    vi.spyOn(console, "warn").mockImplementation(() => {});
    await step(() => {
      cache.decodes[0]!.reject(new Error("unreadable"));
    });
    expect(cache.discard).toHaveBeenCalledExactlyOnceWith(
      cache.db,
      expect.objectContaining({ manifest: cache.manifest }),
    );
    expect(sockets).toHaveLength(2);
    const second = sockets[1]!;
    expect(sockets[0]!.close).toHaveBeenCalled();
    expect(second.param("catalog_epoch")).toBeNull();
    expect(second.param("catalog_rev")).toBeNull();
    expect(second.param("catalog_key")).toBeNull();
    expect(manager.loadingOtherTasks).toBe(false);
    return second;
  }

  async function reload(socket: MockWebSocket, rows: TaskCatalogRow[]) {
    await step(() => {
      handshake(socket);
      socket.receive(catalogKey());
      socket.receive(fullList(rows, 30));
    });
  }

  it("reconnects without a base, once, when the cache cannot be decoded", async () => {
    const socket = await focusPane();
    await step(() => {
      socket.receive(update(11, row(60, { title: "held and dropped" })));
    });
    await finishReplay(socket);
    const second = await failDecode();
    await reload(second, [...base.values()]);
    expect(stored()).toEqual(summary(base.values()));
    expect(sockets).toHaveLength(2);
    expect(cache.decodes).toHaveLength(1);
  });

  it.each([
    ["the transaction cannot be created", "NotFoundError"],
    ["another tab upgrades the database first", "versionchange"],
    ["the browser closes the connection first", "close"],
  ])(
    "connects without a base and loads fully when %s",
    async (_name, failure) => {
      vi.spyOn(console, "warn").mockImplementation(() => {});
      cache.browserDatabase = true;
      let closed = false;
      const db = {
        onversionchange: null as (() => void) | null,
        close: () => {
          closed = true;
        },
        transaction: () => {
          throw new DOMException(
            "No transaction",
            closed ? "InvalidStateError" : "NotFoundError",
          );
        },
      };
      vi.stubGlobal("indexedDB", {
        open: () => {
          const request = { result: db, onsuccess: () => {} };
          queueMicrotask(() => {
            request.onsuccess();
            // Before the page's read, which waits for this open to resolve.
            if (failure === "versionchange") db.onversionchange!();
            if (failure === "close") db.close();
          });
          return request;
        },
      });
      const socket = await connect();
      expect(socket.param("catalog_epoch")).toBeNull();
      expect(socket.param("catalog_key")).toBeNull();
      await step(() => {
        handshake(socket);
        socket.receive(catalogKey());
        socket.receive(fullList([row(focusTid)], 3));
      });
      expect(stored()).toEqual({ [focusTid]: `base ${focusTid}` });
    },
  );

  it.each([
    { type: "task_reload", tid: focusTid, reason: "undo" },
    { type: "task_deleted", tid: focusTid, catalog_rev: 11 },
  ])(
    "resumes no transcript invalidated by a $type held through a failed decode",
    async (invalidation) => {
      const socket = await focusPane();
      await finishReplay(socket);
      await step(() => {
        socket.receive(invalidation);
      });
      const second = await failDecode();
      // A page holding a transcript to resume asks for no replay.
      expect(second.param("focus_history")).toBe("1");
    },
  );

  /** A page without a focused task reads the roots record first. */
  async function rejectDecode() {
    vi.spyOn(console, "warn").mockImplementation(() => {});
    expect(cache.rootDecodes).toHaveLength(1);
    await step(() => {
      cache.rootDecodes[0]!.reject(new Error("unreadable"));
    });
  }

  it("acts on a decode failure only once the server accepts the resume", async () => {
    history.replaceState(null, "", "/");
    const socket = await warmSocket();
    await rejectDecode();
    expect(cache.discard).not.toHaveBeenCalled();
    expect(sockets).toHaveLength(1);

    await step(() => {
      socket.receive(resume(11, []));
    });
    expect(cache.discard).toHaveBeenCalledTimes(1);
    expect(sockets).toHaveLength(2);
    await reload(sockets[1]!, [...base.values()]);
    expect(stored()).toEqual(summary(base.values()));
  });

  it.each(["before", "after"] as const)(
    "ignores a decode that fails %s the server refuses the base",
    async (order) => {
      history.replaceState(null, "", "/");
      const socket = await warmSocket();
      const list = () => {
        socket.receive(fullList([row(focusTid)], 20));
      };
      if (order === "before") await rejectDecode();
      await step(list);
      if (order === "after") await rejectDecode();

      expect(cache.discard).not.toHaveBeenCalled();
      expect(sockets).toHaveLength(1);
      expect(socket.close).not.toHaveBeenCalled();
      expect(stored()).toEqual({ [focusTid]: `base ${focusTid}` });
    },
  );

  it.each(["applied", "lost"] as const)(
    "recovers an early send after a decode failure when the server %s it",
    async (outcome) => {
      const socket = await focusPane();
      expect(await send("Sent early")).toBe(true);
      await step(() => {
        type("next message");
      });
      await finishReplay(socket);
      const second = await failDecode();
      const sealed = outcome === "applied";
      await reload(second, [
        ...[...base.values()].filter((task) => task.tid !== focusTid),
        { ...base.get(focusTid)!, draft_rev: sealed ? 1 : 0 },
      ]);

      // Accepted by the server: not sent again. Never received: returned to
      // the composer, ahead of what was typed since.
      expect(typed()).toBe(
        sealed ? "next message" : "Sent early\n\nnext message",
      );
      expect(socket.frames("seal_draft")).toHaveLength(1);
      expect(second.frames("seal_draft")).toEqual([]);
      expect(second.frames("set_draft")).toMatchObject([
        { content: typed(), trigger: "recovery" },
      ]);
      expect(manager.getByTid(focusTid)!.pendingSeals).toEqual([]);
    },
  );

  it("recovers an early draft edit after a decode failure", async () => {
    const socket = await focusPane();
    await step(() => {
      type("typed early");
    });
    await step(() => {
      manager.saveDraft(focusTid, "blur");
    });
    expect(socket.frames("set_draft")).toHaveLength(1);
    await step(() => {
      type("typed early, then more");
    });
    await finishReplay(socket);
    const second = await failDecode();
    await reload(second, [...base.values()]);

    expect(typed()).toBe("typed early, then more");
    expect(second.frames("set_draft")).toMatchObject([
      { tid: focusTid, content: "typed early, then more" },
    ]);
  });

  it("keeps the one task created during a warm load that then fails", async () => {
    const socket = await focusPane();
    const catalog = {
      entry_points: [
        {
          name: "entry",
          task_type: "blank",
          default_agent: "claude",
          allowed_agents: ["claude"],
          description: "",
          model_class: "",
          read_only: false,
        },
      ],
      type_info: [],
      default_task_type: "entry",
    };
    await step(() => {
      socket.receive({
        type: "agents_list",
        agents: [
          agentInfoEntry({
            name: "claude",
            driver: "claude",
            availability: "available",
          }),
        ],
        default_agent: "claude",
      });
      socket.receive({
        type: "task_types_list",
        workspace: "",
        project_path: "",
        ...catalog,
      });
      socket.receive({
        type: "project_task_types_list",
        workspace: "source",
        project_path: "/source-project",
        ...catalog,
      });
    });
    history.replaceState(null, "", "/source/project");
    await renderApp();
    await renderApp();
    const view = draftView;
    if (view?.kind !== "resolved") throw new Error("Missing New Task editor");
    await step(() => {
      view.onTextChange("A new task");
    });
    await act(async () => {
      await vi.advanceTimersByTimeAsync(CREATE_DELAY_MS);
    });
    const [create] = socket.frames("create_task") as {
      correlation_id: string;
    }[];
    // Held with the other catalog frames, and dropped with them.
    await step(() => {
      socket.receive({
        type: "task_created",
        tid: 60,
        workspace: "source",
        project_path: "/source-project",
        relation_type: "",
        correlation_id: create!.correlation_id,
        agent_name: "claude",
        action_refusals: testTaskActionRefusals,
      });
    });
    await step(() => {
      view.onTextChange("A new task, extended");
    });

    const second = await failDecode();
    await reload(second, [
      ...base.values(),
      row(60, { status: "pending", alive: false, title: "A new task" }),
    ]);
    await act(async () => {
      await vi.advanceTimersByTimeAsync(CREATE_DELAY_MS);
    });
    expect(second.frames("create_task")).toEqual([]);
    expect(Object.keys(stored())).toHaveLength(base.size + 1);
    expect(manager.readInputDraft(60)).toBe("A new task, extended");
    expect(second.frames("set_draft")).toMatchObject([
      { tid: 60, content: "A new task, extended" },
    ]);
  });

  /** The server's replies to a composer write, held like any catalog frame. */
  async function acknowledge(
    socket: MockWebSocket,
    request: "set_draft" | "seal_draft",
    { text, error }: { text?: string; error?: string },
  ) {
    const [write] = socket.frames(request) as { correlation_id: string }[];
    await step(() => {
      if (text !== undefined)
        socket.receive({
          type: "draft_updated",
          tid: focusTid,
          rev: 1,
          op: request === "set_draft" ? "set" : "seal",
          text,
          correlation_id: write!.correlation_id,
        });
      socket.receive({
        type: "task_write_result",
        tid: focusTid,
        correlation_id: write!.correlation_id,
        error,
      });
    });
  }

  /** The reload, after the draft was rewritten from somewhere else. */
  async function reloadRewritten(socket: MockWebSocket, rev: number) {
    await reload(socket, [
      ...[...base.values()].filter((task) => task.tid !== focusTid),
      { ...base.get(focusTid)!, draft_rev: rev, draft: "written elsewhere" },
    ]);
  }

  it.each(["seal_draft", "set_draft"] as const)(
    "does not repeat an acknowledged %s after a decode failure",
    async (request) => {
      const socket = await focusPane();
      if (request === "seal_draft") expect(await send("Sent early")).toBe(true);
      else {
        await step(() => {
          type("typed early");
        });
        await step(() => {
          manager.saveDraft(focusTid, "blur");
        });
      }
      await acknowledge(socket, request, {
        text: request === "seal_draft" ? "" : "typed early",
      });
      await finishReplay(socket);
      const second = await failDecode();
      await reloadRewritten(second, 2);

      expect(typed()).toBe("written elsewhere");
      expect(second.frames("seal_draft")).toEqual([]);
      expect(second.frames("set_draft")).toEqual([]);
    },
  );

  it("returns a send queued behind an acknowledged draft save", async () => {
    const socket = await focusPane();
    await step(() => {
      type("typed early");
    });
    await step(() => {
      manager.saveDraft(focusTid, "blur");
    });
    await step(() => {
      type("Sent early");
    });
    expect(await send("Sent early")).toBe(true);
    await acknowledge(socket, "set_draft", { text: "typed early" });
    await finishReplay(socket);
    const second = await failDecode();
    await reload(second, [
      ...[...base.values()].filter((task) => task.tid !== focusTid),
      { ...base.get(focusTid)!, draft_rev: 1, draft: "typed early" },
    ]);

    expect(typed()).toBe("Sent early");
    expect(socket.frames("seal_draft")).toEqual([]);
    expect(second.frames("seal_draft")).toEqual([]);
    expect(second.frames("set_draft")).toMatchObject([
      { content: "Sent early" },
    ]);
  });

  it.each(["draft_conflict", "Task is paused"])(
    "returns a send refused with %s during a failed warm load",
    async (error) => {
      const socket = await focusPane();
      expect(await send("Sent early")).toBe(true);
      await acknowledge(socket, "seal_draft", { error });
      await finishReplay(socket);
      const second = await failDecode();
      await reload(second, [...base.values()]);

      expect(typed()).toBe("Sent early");
      expect(second.frames("seal_draft")).toEqual([]);
      expect(manager.getByTid(focusTid)!.pendingSeals).toEqual([]);
      expect(addToast.mock.calls).toEqual(
        error === "draft_conflict" ? [] : [["error", error]],
      );
    },
  );

  describe("decode gate", () => {
    async function receive(socket: MockWebSocket, ...received: object[]) {
      await step(() => {
        for (const frame of received) socket.receive(frame);
      });
    }

    async function hide() {
      await step(() => {
        hidden = true;
        document.dispatchEvent(new Event("visibilitychange"));
      });
    }

    /** focusPane() in a visible page, where frames apply on animation frames. */
    async function visiblePane() {
      hidden = false;
      const socket = await warmSocket();
      await receive(socket, resume(10, focusClosure(base), [], focusTid));
      await drainFrames();
      expect(manager.loadingOtherTasks).toBe(true);
      expect(cache.decodes).toEqual([]);
      return socket;
    }

    /** Apply the received end of the wait, then let its result paint. */
    async function expectDecodeAfterPaint() {
      expect(cache.decodes).toEqual([]);
      // The frame that applies the reply.
      await advanceFrames();
      expect(cache.decodes).toEqual([]);
      // Before the paint of its result.
      await advanceFrames();
      expect(cache.decodes).toEqual([]);
      // After it.
      await advanceFrames();
      expect(cache.decodes).toHaveLength(1);
    }

    async function complete() {
      await decode(base);
      await drainFrames();
      expect(manager.loadingOtherTasks).toBe(false);
    }

    const historyError = {
      type: "error",
      tid: focusTid,
      operation: "request_history",
      message: "no history",
    };
    const reload = (reason: string) => ({
      type: "task_reload",
      tid: focusTid,
      reason,
    });

    it("decodes two animation frames after the replay ends in a visible page", async () => {
      const socket = await visiblePane();
      await receive(socket, historyStart(focusTid));
      await drainFrames();
      expect(cache.decodes).toEqual([]);
      await receive(socket, historyEnd(focusTid));
      await expectDecodeAfterPaint();
      await complete();
      expect(stored()).toEqual(summary(base.values()));
    });

    it("decodes when the replay ends in a hidden page, without animation frames", async () => {
      const socket = await focusPane();
      await receive(socket, historyStart(focusTid));
      expect(cache.decodes).toEqual([]);
      await receive(socket, historyEnd(focusTid));
      expect(cache.decodes).toHaveLength(1);
    });

    it("waits for the replay of a page hidden before it ends", async () => {
      const socket = await visiblePane();
      await hide();
      expect(cache.decodes).toEqual([]);
      await receive(socket, historyStart(focusTid), historyEnd(focusTid));
      expect(cache.decodes).toHaveLength(1);
    });

    it.each([
      ["before the end is applied", 0],
      ["before the paint", 1],
      ["between the two animation frames", 2],
    ])(
      "stops waiting for the paint when the page is hidden %s",
      async (_name, advanced) => {
        const socket = await visiblePane();
        await receive(socket, historyStart(focusTid), historyEnd(focusTid));
        for (let count = 0; count < advanced; count++) await advanceFrames();
        expect(cache.decodes).toEqual([]);
        await hide();
        expect(cache.decodes).toHaveLength(1);
      },
    );

    it.each([
      ["fails", [historyError]],
      ["is unavailable", [reload("history_unavailable"), historyError]],
    ])("decodes after the paint when the replay %s", async (_name, reply) => {
      vi.spyOn(console, "warn").mockImplementation(() => {});
      const socket = await visiblePane();
      await receive(socket, ...reply);
      await expectDecodeAfterPaint();
      await complete();
      expect(stored()).toEqual(summary(base.values()));
    });

    it.each([[[]], [[historyStart(focusTid)]]])(
      "ends the wait with the replay of a deleted focused task, after %j",
      async (before: object[]) => {
        const socket = await visiblePane();
        await receive(socket, ...before, deletion(11, focusTid));
        await drainFrames();
        expect(stored()).toHaveProperty(String(focusTid));
        await receive(
          socket,
          ...(before.length ? [] : [historyStart(focusTid)]),
          historyEnd(focusTid),
        );
        await expectDecodeAfterPaint();
        await complete();
        expect(stored()).not.toHaveProperty(String(focusTid));
        expect(stored()).toHaveProperty(String(unrelatedTid));
        expect(addToast).not.toHaveBeenCalled();
      },
    );

    // A history reload is applied at once and requests again; others are held.
    it.each(["history_lineage", "undo"])(
      "ends the wait with the pushed replay of a task reloaded for %s",
      async (reason) => {
        const socket = await visiblePane();
        await receive(socket, reload(reason));
        await drainFrames();
        expect(cache.decodes).toEqual([]);
        await receive(socket, historyStart(focusTid), historyEnd(focusTid));
        // A second request can still be outstanding here.
        await expectDecodeAfterPaint();
      },
    );

    it.each([
      ["its parent", `/source/project/task/${rootTid}`],
      ["its child", `/source/project/task/${childTid}`],
      ["Home", "/"],
      ["New Task", "/source/project"],
    ])(
      "stops waiting when the focused task gives way to %s",
      async (_, path) => {
        await visiblePane();
        history.replaceState(null, "", path);
        await renderApp();
        await renderApp();
        // Neither the replay nor an animation frame.
        expect(cache.decodes).toHaveLength(1);
        await complete();
      },
    );

    async function showUnrelated() {
      history.replaceState(null, "", `/source/project/task/${unrelatedTid}`);
      await renderApp();
      await renderApp();
    }

    /** What the app shows "Loading task…" for, rather than "not found". */
    function expectUnrelatedLoading() {
      expect(manager.activeTaskId).toBe(String(unrelatedTid));
      expect(manager.getByTid(unrelatedTid)).toBeUndefined();
      expect(manager.isCatalogTaskConfirmed(unrelatedTid)).toBe(false);
      expect(manager.tasksLoaded).toBe(false);
    }

    it("decodes at once when an unrelated task is shown", async () => {
      await visiblePane();
      await showUnrelated();
      // Neither the replay nor an animation frame.
      expect(cache.decodes).toHaveLength(1);
      expectUnrelatedLoading();

      await complete();
      expect(manager.getByTid(unrelatedTid)).toBeDefined();
      expect(manager.isCatalogTaskConfirmed(unrelatedTid)).toBe(true);
      expect(manager.tasksLoaded).toBe(true);
    });

    it("decodes with the resume when another task is already shown", async () => {
      const socket = await warmSocket();
      await showUnrelated();
      await receive(socket, resume(10, focusClosure(base), [], focusTid));
      expect(cache.decodes).toHaveLength(1);
      expectUnrelatedLoading();
    });

    it("applies the frames held during the wait in wire order", async () => {
      const socket = await focusPane();
      await receive(
        socket,
        update(11, row(60, { title: "created" })),
        update(12, row(61, { title: "first" })),
        deletion(13, 60),
        update(14, row(61, { title: "second" })),
        update(15, newer(unrelatedTid, "first rename")),
        update(16, newer(unrelatedTid, "second rename")),
      );
      expect(stored()).toEqual(summary(focusClosure(base)));
      await finishReplay(socket);
      await decode(base);
      expect(stored()).toEqual({
        ...summary(base.values()),
        61: "second",
        [unrelatedTid]: "second rename",
      });
    });

    /** Ways to end the wait that a dead load must not react to. */
    const afterEnd = {
      "the replay ended": async (socket: MockWebSocket) => {
        await receive(socket, historyStart(focusTid), historyEnd(focusTid));
        await advanceFrames();
      },
      "the replay is outstanding": async () => {},
    };
    const wakeUps = {
      "animation frames": drainFrames,
      "the page being hidden": hide,
      "another task being shown": showUnrelated,
    };
    const deadWaits = Object.keys(afterEnd).flatMap((state) =>
      Object.keys(wakeUps).map(
        (wakeUp) =>
          [state, wakeUp] as [keyof typeof afterEnd, keyof typeof wakeUps],
      ),
    );

    it.each(deadWaits)(
      "never decodes after a disconnect while %s, despite %s",
      async (state, wakeUp) => {
        vi.stubGlobal(
          "fetch",
          vi.fn().mockResolvedValue({ status: 204, ok: true }),
        );
        const socket = await visiblePane();
        await afterEnd[state](socket);
        await step(() => {
          socket.onclose();
        });
        await wakeUps[wakeUp]();
        await drainFrames();
        expect(cache.decodes).toEqual([]);

        // Nor after the reconnect, which offers no base.
        await act(async () => {
          await vi.advanceTimersByTimeAsync(5000);
        });
        expect(sockets).toHaveLength(2);
        await step(() => {
          handshake(sockets[1]!);
        });
        await drainFrames();
        await wakeUps[wakeUp]();
        expect(cache.decodes).toEqual([]);
        expect(stored()).not.toHaveProperty(String(unrelatedTid));
      },
    );

    it.each(deadWaits)(
      "never decodes after the session ends while %s, despite %s",
      async (state, wakeUp) => {
        vi.stubGlobal("fetch", vi.fn().mockResolvedValue({ status: 401 }));
        const socket = await visiblePane();
        await afterEnd[state](socket);
        await step(() => {
          socket.onclose();
        });
        await act(async () => {
          await vi.advanceTimersByTimeAsync(5000);
        });
        expect(manager.signedOut).toBe(true);
        expect(cache.purge).toHaveBeenCalledExactlyOnceWith(cache.db, [
          keyId,
          keyId,
        ]);
        await wakeUps[wakeUp]();
        await drainFrames();
        expect(cache.decodes).toEqual([]);
        expect(stored()).toEqual({});
      },
    );
  });
});

describe("first dial", () => {
  function advance(ms: number) {
    return act(async () => {
      await vi.advanceTimersByTimeAsync(ms);
    });
  }

  /** A real cache read of a database that holds a manifest. */
  function cachedDatabase() {
    cache.browserDatabase = true;
    const database = new TransactionalIndexedDb({
      manifest: { manifest: cache.manifest },
      snapshot: {},
      roots: {},
      journal: {},
    });
    vi.stubGlobal("indexedDB", database);
    return database;
  }

  // The sockets here never open, so the delay check asks about them.
  beforeEach(() => {
    vi.stubGlobal("fetch", () => new Promise(() => {}));
  });

  it("offers the cached base and never mentions a quick read", async () => {
    cachedDatabase();
    await renderApp();
    await advance(10);
    expect(sockets).toHaveLength(1);
    expect(sockets[0]!.param("catalog_key")).toBe(keyId);
    await advance(5000);
    expect(renderedStages).not.toContain("reading");
  });

  it("shows a slow read, and dials with the offer once it ends", async () => {
    const lock = cachedDatabase().holdWriteLock();
    await renderApp();
    await advance(999);
    expect(manager.connectionWait?.stage).toBe("connecting");
    await advance(1);
    expect(manager.connectionWait?.stage).toBe("reading");
    const { since } = manager.connectionWait!;
    // No time limit ends the wait.
    await advance(60_000);
    expect(lock.isHeld()).toBe(true);
    expect(sockets).toHaveLength(0);
    expect(manager.connectionWait).toEqual({ stage: "reading", since });

    lock.release();
    await advance(10);
    expect(sockets).toHaveLength(1);
    expect(sockets[0]!.param("catalog_key")).toBe(keyId);
    expect(manager.connectionWait).toEqual({ stage: "connecting", since });
    await advance(5000);
    expect(sockets).toHaveLength(1);
  });

  it.each([
    [
      "without IndexedDB",
      () => {
        vi.stubGlobal("indexedDB", undefined);
      },
    ],
    [
      "when the database cannot be opened",
      () => {
        cache.db = null;
      },
    ],
  ])("dials without mentioning a saved list %s", async (_name, arrange) => {
    arrange();
    await renderApp();
    expect(sockets).toHaveLength(1);
    expect(sockets[0]!.param("catalog_key")).toBeNull();
    await advance(5000);
    expect(renderedStages).not.toContain("reading");
  });
});
