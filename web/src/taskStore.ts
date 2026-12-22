import { taskIndexKeys, type TaskProjector } from "./taskProjections";
import type { TaskState } from "./types";

type Listener = () => void;
type Subscribe = (listener: Listener) => () => void;
export type TaskIndexName = keyof typeof taskIndexKeys;
type IndexKey<Name extends TaskIndexName> = Exclude<
  ReturnType<(typeof taskIndexKeys)[Name]>,
  undefined
>;

export class Channel {
  readonly listeners = new Set<Listener>();
  constructor(
    readonly subscribe: Subscribe = (listener) => {
      this.listeners.add(listener);
      return () => this.listeners.delete(listener);
    },
  ) {}
}

function subscribeFor<Key>(channels: Map<Key, Channel>, key: Key): Subscribe {
  const subscribe: Subscribe = (listener) => {
    let channel = channels.get(key);
    if (!channel) {
      channel = new Channel(subscribe);
      channels.set(key, channel);
    }
    const subscribedChannel = channel;
    subscribedChannel.listeners.add(listener);
    return () => {
      subscribedChannel.listeners.delete(listener);
      if (
        subscribedChannel.listeners.size === 0 &&
        channels.get(key) === subscribedChannel
      ) {
        channels.delete(key);
      }
    };
  };
  return channels.get(key)?.subscribe ?? subscribe;
}

function shallowEqual(left: unknown, right: unknown): boolean {
  if (Object.is(left, right)) return true;
  if (
    left === null ||
    right === null ||
    typeof left !== "object" ||
    typeof right !== "object"
  )
    return false;
  const prototype: unknown = Object.getPrototypeOf(left);
  if (
    prototype !== Object.getPrototypeOf(right) ||
    (prototype !== Object.prototype &&
      prototype !== null &&
      !(
        Array.isArray(left) &&
        Array.isArray(right) &&
        prototype === Array.prototype
      ))
  )
    return false;
  const keys = Reflect.ownKeys(left);
  return (
    keys.length === Reflect.ownKeys(right).length &&
    keys.every(
      (key) =>
        Object.hasOwn(right, key) &&
        Object.is(Reflect.get(left, key), Reflect.get(right, key)),
    )
  );
}

class TaskIndex<Key> {
  readonly channel = new Channel();
  private readonly keys = new Map<string, Key>();
  private version = 0;
  private snapshotVersion = -1;
  private snapshot: ReadonlyMap<string, Key> = new Map();

  constructor(private readonly key: (task: TaskState) => Key | undefined) {}

  install(uuid: string, task: TaskState, firstInsert: boolean): boolean {
    const key = this.key(task);
    if (key === undefined) return !firstInsert && this.remove(uuid);
    if (!firstInsert && shallowEqual(this.keys.get(uuid), key)) return false;
    this.keys.set(uuid, key);
    return true;
  }

  remove(uuid: string): boolean {
    return this.keys.delete(uuid);
  }

  clear(): void {
    this.keys.clear();
  }

  invalidate(): void {
    this.version++;
  }

  read(): ReadonlyMap<string, Key> {
    if (this.snapshotVersion !== this.version) {
      this.snapshot = new Map(this.keys);
      this.snapshotVersion = this.version;
    }
    return this.snapshot;
  }
}

export interface TaskReader {
  readonly version: number;
  getTask(uuid: string): TaskState | undefined;
  getByTid(tid: number): TaskState | undefined;
  project<Value>(
    uuid: string,
    projector: TaskProjector<Value>,
  ): Value | undefined;
  projectTid<Value>(
    tid: number,
    projector: TaskProjector<Value>,
  ): Value | undefined;
  index<Name extends TaskIndexName>(
    name: Name,
  ): ReadonlyMap<string, IndexKey<Name>>;
  subscribeTask(uuid: string): Subscribe;
  subscribeTid(tid: number): Subscribe;
  subscribeIndex(name: TaskIndexName): Subscribe;
  forEachTask(fn: (task: TaskState, uuid: string) => void): void;
}

export class TaskStore implements TaskReader {
  private readonly table = new Map<string, TaskState>();
  private readonly byTid = new Map<number, string>();
  private readonly taskChannels = new Map<string, Channel>();
  private readonly tidChannels = new Map<number, Channel>();
  private readonly indexes: {
    [Name in TaskIndexName]: TaskIndex<IndexKey<Name>>;
  } = {
    sidebar: new TaskIndex(taskIndexKeys.sidebar),
    catalog: new TaskIndex(taskIndexKeys.catalog),
    settings: new TaskIndex(taskIndexKeys.settings),
    panes: new TaskIndex(taskIndexKeys.panes),
    kill: new TaskIndex(taskIndexKeys.kill),
    lineage: new TaskIndex(taskIndexKeys.lineage),
    attention: new TaskIndex(taskIndexKeys.attention),
    draftImages: new TaskIndex(taskIndexKeys.draftImages),
  };
  private readonly projections = new Map<
    string,
    Map<object, { task: TaskState; value: unknown }>
  >();
  // The headless Node bundle runs without Vite's environment.
  readonly projectionEvaluations =
    (import.meta.env as ImportMetaEnv | undefined)?.MODE === "test"
      ? new Map<string, number>()
      : undefined;

  private revision = 0;
  private readonly pending = new Set<Channel>();
  private readonly heldIndexes = new Set<Channel>();
  private notifying = false;

  get version(): number {
    return this.revision;
  }

  getTask(uuid: string): TaskState | undefined {
    return this.table.get(uuid);
  }

  getByTid(tid: number): TaskState | undefined {
    const uuid = this.byTid.get(tid);
    return uuid === undefined ? undefined : this.getTask(uuid);
  }

  project<Value>(
    uuid: string,
    projector: TaskProjector<Value>,
  ): Value | undefined {
    const task = this.getTask(uuid);
    if (!task) return undefined;
    let cache = this.projections.get(uuid);
    if (!cache) {
      cache = new Map();
      this.projections.set(uuid, cache);
    }
    const previous = cache.get(projector) as
      | { task: TaskState; value: Value }
      | undefined;
    if (previous?.task === task) return previous.value;
    if (this.projectionEvaluations)
      this.projectionEvaluations.set(
        projector.name,
        (this.projectionEvaluations.get(projector.name) ?? 0) + 1,
      );
    const next = projector(task, previous?.value);
    const value =
      previous && shallowEqual(previous.value, next) ? previous.value : next;
    cache.set(projector, { task, value });
    return value;
  }

  projectTid<Value>(
    tid: number,
    projector: TaskProjector<Value>,
  ): Value | undefined {
    const uuid = this.byTid.get(tid);
    return uuid === undefined ? undefined : this.project(uuid, projector);
  }

  index<Name extends TaskIndexName>(
    name: Name,
  ): ReadonlyMap<string, IndexKey<Name>> {
    return this.indexes[name].read();
  }

  subscribeTask(uuid: string): Subscribe {
    return subscribeFor(this.taskChannels, uuid);
  }

  subscribeTid(tid: number): Subscribe {
    return subscribeFor(this.tidChannels, tid);
  }

  subscribeIndex(name: TaskIndexName): Subscribe {
    return this.indexes[name].channel.subscribe;
  }

  forEachTask(fn: (task: TaskState, uuid: string) => void): void {
    this.table.forEach((task, uuid) => {
      fn(task, uuid);
    });
  }

  publish(
    entries: Iterable<[string, TaskState]>,
    mode: "always" | "if-present",
    holdIndexes = false,
  ): void {
    const updates = new Map<string, TaskState>();
    for (const [uuid, task] of entries) {
      if (mode === "always" || this.table.has(uuid)) updates.set(uuid, task);
    }
    if (updates.size === 0) return;

    const bindings = new Map<number, string>();
    for (const [uuid, { tid }] of updates) {
      if (tid === null) continue;
      const owner = this.byTid.get(tid);
      if (
        bindings.has(tid) ||
        (owner !== undefined &&
          owner !== uuid &&
          (!updates.has(owner) || updates.get(owner)!.tid === tid))
      )
        throw new Error(`Cannot publish a second uuid for tid ${tid}`);
      bindings.set(tid, uuid);
    }

    for (const uuid of updates.keys()) this.removeTid(uuid);
    this.installRows(updates, false, holdIndexes);
  }

  /** The caller supplies fresh UUIDs and unique, unbound tids. */
  insertCatalog(
    updates: readonly [string, TaskState][],
    holdIndexes = false,
  ): void {
    if (updates.length) this.installRows(updates, true, holdIndexes);
  }

  releaseIndexes(): void {
    if (!this.heldIndexes.size) return;
    for (const channel of this.heldIndexes) this.queue(channel);
    this.heldIndexes.clear();
    this.notify();
  }

  private installRows(
    updates: Iterable<[string, TaskState]>,
    firstInsert: boolean,
    holdIndexes: boolean,
  ): void {
    const changedIndexes = new Set<TaskIndex<unknown>>();
    const indexes = Object.values(this.indexes);
    for (const [uuid, task] of updates) {
      this.table.set(uuid, task);
      this.queue(this.taskChannels.get(uuid));
      if (task.tid !== null) {
        this.byTid.set(task.tid, uuid);
        this.queue(this.tidChannels.get(task.tid));
      }
      for (const index of indexes) {
        if (index.install(uuid, task, firstInsert)) changedIndexes.add(index);
      }
    }
    for (const index of changedIndexes) {
      index.invalidate();
      this.queueIndex(index.channel, holdIndexes);
    }
    this.notify();
  }

  unpublish(uuid: string): void {
    this.unpublishAll([uuid]);
  }

  unpublishAll(uuids: Iterable<string>): void {
    const changedIndexes = new Set<TaskIndex<unknown>>();
    for (const uuid of uuids) {
      if (!this.table.has(uuid)) continue;
      this.removeTid(uuid);
      this.table.delete(uuid);
      this.projections.delete(uuid);
      this.queue(this.taskChannels.get(uuid));
      for (const index of Object.values(this.indexes))
        if (index.remove(uuid)) changedIndexes.add(index);
    }
    for (const index of changedIndexes) {
      index.invalidate();
      this.queueIndex(index.channel);
    }
    this.notify();
  }

  clear(): void {
    for (const uuid of this.table.keys())
      this.queue(this.taskChannels.get(uuid));
    for (const tid of this.byTid.keys()) this.queue(this.tidChannels.get(tid));
    this.table.clear();
    this.byTid.clear();
    this.projections.clear();
    for (const index of Object.values(this.indexes)) {
      index.clear();
      index.invalidate();
      this.queueIndex(index.channel);
    }
    this.notify();
  }

  private removeTid(uuid: string): void {
    const tid = this.table.get(uuid)?.tid;
    if (tid == null) return;
    this.byTid.delete(tid);
    this.queue(this.tidChannels.get(tid));
  }

  private queueIndex(channel: Channel, hold = false): void {
    if (hold) {
      this.heldIndexes.add(channel);
    } else {
      this.heldIndexes.delete(channel);
      this.queue(channel);
    }
  }

  private queue(channel: Channel | undefined): void {
    if (channel) this.pending.add(channel);
  }

  private notify(): void {
    this.revision++;
    if (this.notifying) return;
    this.notifying = true;
    try {
      while (this.pending.size > 0) {
        const listeners = new Set<Listener>();
        for (const channel of this.pending)
          for (const listener of channel.listeners) listeners.add(listener);
        this.pending.clear();
        for (const listener of listeners) listener();
      }
    } finally {
      this.notifying = false;
    }
  }
}
