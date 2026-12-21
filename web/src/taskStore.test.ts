import { expect, it, vi } from "vitest";
import { composer, taskIndexKeys } from "./taskProjections";
import { TaskStore, type TaskIndexName } from "./taskStore";
import { makeTaskState, type TaskState } from "./types";

function entry(task: TaskState): [string, TaskState] {
  return [task.uuid, task];
}

it("inserts new catalog rows with the same snapshots and notifications as publish", () => {
  const existing = makeTaskState(1);
  const rows = [
    { ...makeTaskState(2, true), needsAttention: true },
    { ...makeTaskState(3), parentTid: 2, archived: true },
  ];
  const entries = rows.map(entry);
  const indexes = Object.keys(taskIndexKeys) as TaskIndexName[];

  function observe(store: TaskStore) {
    store.publish([entry(existing)], "always");
    const before = indexes.map((name) => store.index(name));
    const snapshot = () => {
      const table: [string, TaskState][] = [];
      store.forEachTask((task, uuid) => table.push([uuid, task]));
      return {
        table,
        version: store.version,
        byTid: rows.map((row) => store.getByTid(row.tid!)),
        byUuid: rows.map((row) => store.getTask(row.uuid)),
        indexes: indexes.map((name) => store.index(name)),
      };
    };
    const byTid = vi.fn(snapshot);
    const byUuid = vi.fn(snapshot);
    store.subscribeTid(2)(byTid);
    store.subscribeTask(rows[0]!.uuid)(byUuid);
    const indexListeners = indexes.map((name) => {
      const listener = vi.fn(snapshot);
      store.subscribeIndex(name)(listener);
      return listener;
    });
    return { before, snapshot, byTid, byUuid, indexListeners };
  }

  const published = new TaskStore();
  const inserted = new TaskStore();
  const expected = observe(published);
  const actual = observe(inserted);
  published.publish(entries, "always");
  inserted.insertCatalog(entries);

  const result = actual.snapshot();
  expect(result).toEqual(expected.snapshot());
  expect(result.table).toEqual([entry(existing), ...entries]);
  for (const listener of [actual.byTid, actual.byUuid]) {
    expect(listener).toHaveBeenCalledOnce();
    expect(listener).toHaveReturnedWith(result);
  }
  for (const [i, index] of result.indexes.entries()) {
    expect(actual.before[i]?.has(rows[0]!.uuid)).toBe(false);
    expect(actual.snapshot().indexes[i]).toBe(index);
    expect(actual.indexListeners[i]?.mock.results).toEqual(
      expected.indexListeners[i]?.mock.results,
    );
  }
});

it("keeps task subscriptions live while holding index notifications", () => {
  const store = new TaskStore();
  const first = makeTaskState(1);
  const second = makeTaskState(2);
  const byUuid = vi.fn(() => store.getTask(first.uuid));
  const byTid = vi.fn(() => store.getByTid(2));
  const sidebarRows = () => [...store.index("sidebar").values()];
  const sidebar = vi.fn(sidebarRows);
  const panes = vi.fn(() => [...store.index("panes").values()]);
  store.subscribeTask(first.uuid)(byUuid);
  store.subscribeTid(2)(byTid);
  store.subscribeIndex("sidebar")(sidebar);
  store.subscribeIndex("panes")(panes);
  expect(sidebarRows()).toEqual([]);

  store.insertCatalog([entry(first)], true);
  store.publish([entry(second)], "always", true);

  expect(byUuid).toHaveBeenCalledOnce();
  expect(byUuid).toHaveReturnedWith(first);
  expect(byTid).toHaveBeenCalledOnce();
  expect(byTid).toHaveReturnedWith(second);
  expect(sidebarRows().map((row) => row.tid)).toEqual([1, 2]);
  expect(sidebar).not.toHaveBeenCalled();
  expect(panes).not.toHaveBeenCalled();

  store.publish([entry({ ...first, historyLoaded: true })], "if-present");

  expect(panes).toHaveBeenCalledOnce();
  expect(panes).toHaveReturnedWith([
    expect.objectContaining({ tid: 1, historyLoaded: true }),
    expect.objectContaining({ tid: 2 }),
  ]);
  expect(sidebar).not.toHaveBeenCalled();

  store.releaseIndexes();
  expect(sidebar).toHaveBeenCalledOnce();
  expect(sidebar).toHaveReturnedWith(sidebarRows());

  store.releaseIndexes();
  expect(sidebar).toHaveBeenCalledOnce();
  expect(panes).toHaveBeenCalledOnce();
});

it("notifies an index once with empty rows when clear drains a held update", () => {
  const store = new TaskStore();
  const sidebar = vi.fn(() => [...store.index("sidebar").values()]);
  store.subscribeIndex("sidebar")(sidebar);
  store.insertCatalog([entry(makeTaskState(1))], true);
  expect(sidebar).not.toHaveBeenCalled();

  store.clear();
  expect(sidebar).toHaveBeenCalledOnce();
  expect(sidebar).toHaveReturnedWith([]);

  store.releaseIndexes();
  expect(sidebar).toHaveBeenCalledOnce();
});

it("publishes all three snapshots before notifying each affected listener once", () => {
  const store = new TaskStore();
  const previous = [1, 2, 3].map((tid) => makeTaskState(tid));
  store.publish(previous.map(entry), "always");
  const next = previous.map((task) => ({ ...task, historyLoaded: true }));
  const shared = vi.fn(() => {
    for (const task of next) expect(store.getTask(task.uuid)).toBe(task);
  });
  const listeners = next.map((task) => {
    const listener = vi.fn(() => {
      for (const snapshot of next)
        expect(store.getByTid(snapshot.tid!)).toBe(snapshot);
    });
    store.subscribeTask(task.uuid)(listener);
    store.subscribeTask(task.uuid)(shared);
    store.subscribeTid(task.tid!)(shared);
    return listener;
  });
  store.subscribeIndex("panes")(shared);
  const version = store.version;

  store.publish(next.map(entry), "always");

  for (const listener of [...listeners, shared])
    expect(listener).toHaveBeenCalledTimes(1);
  expect(store.version).toBe(version + 1);
});

it("ignores an if-present publication for an absent uuid", () => {
  const store = new TaskStore();
  const task = makeTaskState(1);
  const listener = vi.fn();
  store.subscribeTask(task.uuid)(listener);
  store.subscribeTid(1)(listener);
  store.subscribeIndex("panes")(listener);
  const version = store.version;

  store.publish([entry(task)], "if-present");

  expect(store.getTask(task.uuid)).toBeUndefined();
  expect(store.getByTid(1)).toBeUndefined();
  expect(listener).not.toHaveBeenCalled();
  expect(store.version).toBe(version);
});

it("notifies uuid, tid and index subscribers when a task is unpublished", () => {
  const store = new TaskStore();
  const task = makeTaskState(1);
  store.publish([entry(task)], "always");
  const byUuid = vi.fn(() => store.getTask(task.uuid));
  const byTid = vi.fn(() => store.getByTid(1));
  const panes = vi.fn(() => store.index("panes").has(task.uuid));
  const attention = vi.fn(() => store.index("attention").has(task.uuid));
  expect(store.index("panes").has(task.uuid)).toBe(true);
  expect(store.index("attention").has(task.uuid)).toBe(true);
  store.subscribeTask(task.uuid)(byUuid);
  store.subscribeTid(1)(byTid);
  store.subscribeIndex("panes")(panes);
  store.subscribeIndex("attention")(attention);

  store.unpublish(task.uuid);

  for (const listener of [byUuid, byTid]) {
    expect(listener).toHaveBeenCalledTimes(1);
    expect(listener).toHaveReturnedWith(undefined);
  }
  for (const listener of [panes, attention]) {
    expect(listener).toHaveBeenCalledTimes(1);
    expect(listener).toHaveReturnedWith(false);
  }
});

it("notifies a tid subscriber when clear removes its task and publish restores it", () => {
  const store = new TaskStore();
  const task = makeTaskState(1);
  store.publish([entry(task)], "always");
  const observed: (TaskState | undefined)[] = [];
  store.subscribeTid(1)(() => observed.push(store.getByTid(1)));

  store.clear();
  store.publish([entry(task)], "always");

  expect(observed).toHaveLength(2);
  expect(observed[0]).toBeUndefined();
  expect(observed[1]).toBe(task);
});

it("keeps updated keys in place and appends reinserted keys", () => {
  const store = new TaskStore();
  const first = makeTaskState(1);
  const second = makeTaskState(2);
  const third = makeTaskState(3);
  const order = () => {
    const uuids: string[] = [];
    store.forEachTask((_task, uuid) => uuids.push(uuid));
    return uuids;
  };
  store.publish([entry(first), entry(second)], "always");

  store.publish(
    [entry(third), entry({ ...first, historyLoaded: true })],
    "always",
  );
  expect(order()).toEqual([first.uuid, second.uuid, third.uuid]);
  expect([...store.index("panes").keys()]).toEqual(order());

  store.unpublish(first.uuid);
  store.publish([entry(first)], "always");
  expect(order()).toEqual([second.uuid, third.uuid, first.uuid]);
  expect([...store.index("panes").keys()]).toEqual(order());
});

it("rejects publishing a second uuid for an already published tid", () => {
  const store = new TaskStore();
  const first = makeTaskState(1);
  const second = makeTaskState(1);
  store.publish([entry(first)], "always");

  expect(() => {
    store.publish([entry(second)], "always");
  }).toThrow(/tid 1/);
  expect(store.getByTid(1)).toBe(first);
  expect(store.getTask(second.uuid)).toBeUndefined();
});

it("delivers a publication made inside a listener after that listener returns", () => {
  const store = new TaskStore();
  const first = makeTaskState(1);
  const second = makeTaskState(2);
  const observed: string[] = [];
  store.subscribeTask(first.uuid)(() => {
    observed.push("first start");
    store.publish([entry(second)], "always");
    observed.push("first end");
  });
  store.subscribeTask(second.uuid)(() => {
    expect(store.getTask(second.uuid)).toBe(second);
    observed.push("second");
  });

  store.publish([entry(first)], "always");

  expect(observed).toEqual(["first start", "first end", "second"]);
});

it("passes the cached projection until the task is unpublished or cleared", () => {
  const store = new TaskStore();
  const task = makeTaskState(1);
  const project = vi.fn<(task: TaskState, previous?: string) => string>(
    (task) => task.uuid,
  );
  store.publish([entry(task)], "always");
  const first = store.project(task.uuid, project);
  expect(project).toHaveBeenLastCalledWith(task, undefined);

  const next = { ...task, historyLoaded: true };
  store.publish([entry(next)], "always");
  store.project(task.uuid, project);
  expect(project).toHaveBeenLastCalledWith(next, first);

  store.unpublish(task.uuid);
  store.publish([entry(task)], "always");
  store.project(task.uuid, project);
  expect(project).toHaveBeenLastCalledWith(task, undefined);

  store.clear();
  store.publish([entry(next)], "always");
  store.project(task.uuid, project);
  expect(project).toHaveBeenLastCalledWith(next, undefined);
});

it("keeps new Map projections distinct", () => {
  const store = new TaskStore();
  const task = makeTaskState(1);
  const project = (task: TaskState) =>
    new Map([["historyLoaded", task.historyLoaded]]);
  store.publish([entry(task)], "always");
  const first = store.project(task.uuid, project);

  store.publish([entry({ ...task, historyLoaded: true })], "always");
  const next = store.project(task.uuid, project);
  expect(next).not.toBe(first);
  expect(next?.get("historyLoaded")).toBe(true);
});

it("shares one projection evaluation per snapshot and reuses shallow-equal results", () => {
  const store = new TaskStore();
  const task = { ...makeTaskState(1), title: "Original" };
  const titleView = ({ title }: TaskState) => ({ title });
  const byUuid = () => store.project(task.uuid, titleView);
  const byTid = () => store.projectTid(1, titleView);
  const first = vi.fn(byUuid);
  const second = vi.fn(byUuid);
  const third = vi.fn(byTid);
  store.subscribeTask(task.uuid)(first);
  store.subscribeTask(task.uuid)(second);
  store.subscribeTid(1)(third);

  store.publish([entry(task)], "always");
  const original = byUuid();
  expect(original).toEqual({ title: "Original" });
  expect(store.projectionEvaluations?.get(titleView.name)).toBe(1);

  store.publish([entry({ ...task, historyLoaded: true })], "always");
  expect(store.projectionEvaluations?.get(titleView.name)).toBe(2);

  store.publish([entry({ ...task, title: "Renamed" })], "always");
  const renamed = byTid();
  expect(renamed).toEqual({ title: "Renamed" });
  expect(store.projectionEvaluations?.get(titleView.name)).toBe(3);
  for (const subscriber of [first, second, third]) {
    expect(subscriber).toHaveBeenCalledTimes(3);
    expect(subscriber.mock.results[0]?.value).toBe(original);
    expect(subscriber.mock.results[1]?.value).toBe(original);
    expect(subscriber.mock.results[2]?.value).toBe(renamed);
  }
});

it("keeps an index snapshot stable when its keys are unchanged", () => {
  const store = new TaskStore();
  const task = makeTaskState(1);
  store.publish([entry(task)], "always");
  const attention = store.index("attention");
  const attentionListener = vi.fn();
  store.subscribeIndex("attention")(attentionListener);
  const next = { ...task, historyLoaded: true };

  store.publish([entry(next)], "always");

  expect(store.getTask(task.uuid)).toBe(next);
  expect(store.index("panes").get(task.uuid)?.historyLoaded).toBe(true);
  expect(store.index("attention")).toBe(attention);
  expect(attentionListener).not.toHaveBeenCalled();
});

it("publishes a mixed batch without adding unbound tasks to Sidebar", () => {
  const store = new TaskStore();
  const bound = makeTaskState(1);
  const unbound = { ...makeTaskState(null), needsAttention: true };
  const listener = vi.fn(() => {
    expect(store.version).toBe(1);
    expect(store.getByTid(1)).toBe(bound);
    expect(store.getTask(unbound.uuid)).toBe(unbound);
    const published = new Map<string, TaskState>();
    store.forEachTask((task, uuid) => published.set(uuid, task));
    expect(published).toEqual(new Map([entry(bound), entry(unbound)]));
    expect([...store.index("sidebar").keys()]).toEqual([bound.uuid]);
    expect(store.index("attention").get(unbound.uuid)).toMatchObject({
      tid: null,
      needsAttention: true,
    });
    expect(store.index("catalog").get(unbound.uuid)?.tid).toBeNull();
    expect(store.index("panes").get(unbound.uuid)?.tid).toBeNull();
  });
  store.subscribeTask(unbound.uuid)(listener);
  store.subscribeTid(1)(listener);
  store.subscribeIndex("sidebar")(listener);
  store.subscribeIndex("catalog")(listener);
  store.subscribeIndex("attention")(listener);

  store.publish([entry(bound), entry(unbound)], "always");

  expect(listener).toHaveBeenCalledTimes(1);
});

it("notifies Sidebar when an existing task binds and unbinds its TID", () => {
  const store = new TaskStore();
  const unbound = makeTaskState(null);
  const bound = { ...unbound, tid: 2 };
  const sidebar = vi.fn(() => store.index("sidebar").get(unbound.uuid)?.tid);
  const byTid = vi.fn(() => store.getByTid(2));
  store.subscribeIndex("sidebar")(sidebar);
  store.subscribeTid(2)(byTid);

  store.publish([entry(unbound)], "always");
  expect(store.version).toBe(1);
  expect(sidebar).not.toHaveBeenCalled();
  expect(byTid).not.toHaveBeenCalled();

  store.publish([entry(bound)], "if-present");
  expect(store.version).toBe(2);
  expect(store.getTask(bound.uuid)).toBe(bound);
  expect(store.index("catalog").get(bound.uuid)?.tid).toBe(2);
  expect(sidebar).toHaveNthReturnedWith(1, 2);
  expect(byTid).toHaveNthReturnedWith(1, bound);

  store.publish([entry(unbound)], "if-present");
  expect(store.version).toBe(3);
  expect(store.getTask(unbound.uuid)).toBe(unbound);
  expect(store.index("catalog").get(unbound.uuid)?.tid).toBeNull();
  expect(sidebar).toHaveNthReturnedWith(2, undefined);
  expect(byTid).toHaveNthReturnedWith(2, undefined);
});

it("releases channels for retired task keys after the last consumer unsubscribes", () => {
  const store = new TaskStore();
  for (let tid = 1; tid <= 1000; tid++) {
    const task = makeTaskState(tid);
    const stopTask = store.subscribeTask(task.uuid)(() => {});
    const stopTid = store.subscribeTid(tid)(() => {});
    store.publish([entry(task)], "always");
    store.unpublish(task.uuid);
    stopTask();
    stopTid();
  }
  expect(store["taskChannels"].size).toBe(0);
  expect(store["tidChannels"].size).toBe(0);
});

it("reuses a TID subscription across removal and channel recreation", () => {
  const store = new TaskStore();
  const task = makeTaskState(1);
  const subscribe = store.subscribeTid(1);
  const listener = vi.fn();
  const stop = subscribe(listener);
  expect(store.subscribeTid(1)).toBe(subscribe);
  store.publish([entry(task)], "always");
  store.clear();
  expect(listener).toHaveBeenCalledTimes(2);
  stop();

  const later = vi.fn();
  const stopLater = store.subscribeTid(1)(later);
  const stopAgain = subscribe(listener);
  store.publish([entry(task)], "always");
  expect(listener).toHaveBeenCalledTimes(3);
  expect(later).toHaveBeenCalledTimes(1);
  stopAgain();
  stopLater();
});

it("reuses a paused composer projection after a transcript update", () => {
  const store = new TaskStore();
  const task = { ...makeTaskState(1), paused: true };
  store.publish([entry(task)], "always");
  const previous = store.project(task.uuid, composer)!;

  store.publish([entry({ ...task, historyLoaded: true })], "always");
  const next = store.project(task.uuid, composer)!;
  expect(next).toBe(previous);
});
