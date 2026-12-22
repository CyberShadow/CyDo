/** Time one request takes, on the (possibly faked) setTimeout clock. */
const REQUEST_MS = 1;

type Work = { request: FakeRequest; run: () => unknown };

class FakeRequest {
  result: unknown = undefined;
  onsuccess: (() => void) | null = null;
}

class FakeTransaction {
  oncomplete: (() => void) | null = null;
  onabort: (() => void) | null = null;
  readonly error = null;
  finished = false;
  private readonly queue: Work[] = [];
  private running = false;

  constructor(
    private readonly database: TransactionalIndexedDb,
    readonly scope: readonly string[],
    readonly mode: IDBTransactionMode,
  ) {}

  objectStore(name: string) {
    if (!this.scope.includes(name)) throw new Error(`${name} is out of scope`);
    const records = this.database.records(name);
    return {
      get: (key: string) => this.request(() => records.get(key)),
      getAll: () => this.request(() => [...records.values()]),
    };
  }

  /** Serve requests in order, and commit once a callback issues no more. */
  advance() {
    if (this.running || !this.queue.length || !this.database.mayRun(this))
      return;
    this.running = true;
    setTimeout(() => {
      const { request, run } = this.queue.shift()!;
      request.result = run();
      request.onsuccess?.();
      this.running = false;
      if (this.queue.length) {
        this.advance();
        return;
      }
      this.finished = true;
      this.oncomplete?.();
      this.database.advance();
    }, REQUEST_MS);
  }

  private request(run: () => unknown) {
    if (this.finished) throw new Error("The transaction has finished");
    const request = new FakeRequest();
    this.queue.push({ request, run });
    this.advance();
    return request;
  }
}

/**
 * An in-memory `indexedDB` with one existing database and the specification's
 * transaction scheduling: a transaction whose scope overlaps that of an earlier
 * unfinished one waits for it if either is readwrite. All connections share
 * the database, as those of several tabs do.
 */
export class TransactionalIndexedDb {
  private readonly stores: Map<string, Map<string, unknown>>;
  private readonly transactions: FakeTransaction[] = [];

  constructor(stores: Record<string, Record<string, unknown>>) {
    this.stores = new Map(
      Object.entries(stores).map(([name, records]) => [
        name,
        new Map(Object.entries(records)),
      ]),
    );
  }

  open() {
    const request = new FakeRequest();
    request.result = {
      onversionchange: null,
      close: () => {},
      transaction: (scope: string[], mode: IDBTransactionMode) =>
        this.transaction(scope, mode),
    };
    queueMicrotask(() => request.onsuccess?.());
    return request;
  }

  transaction(scope: readonly string[], mode: IDBTransactionMode) {
    const tx = new FakeTransaction(this, scope, mode);
    this.transactions.push(tx);
    return tx;
  }

  /**
   * Hold a readwrite transaction on every store, kept alive by issuing requests
   * on it, until the returned function is called.
   */
  holdWriteLock() {
    const tx = this.transaction([...this.stores.keys()], "readwrite");
    const store = tx.objectStore([...this.stores.keys()][0]!);
    let held = true;
    const keepAlive = () => {
      store.get("keep-alive").onsuccess = () => {
        if (held) keepAlive();
      };
    };
    keepAlive();
    return {
      isHeld: () => !tx.finished,
      release: () => {
        held = false;
      },
    };
  }

  records(name: string) {
    return this.stores.get(name)!;
  }

  mayRun(tx: FakeTransaction) {
    return this.transactions
      .slice(0, this.transactions.indexOf(tx))
      .every(
        (earlier) =>
          earlier.finished ||
          (earlier.mode === "readonly" && tx.mode === "readonly") ||
          !earlier.scope.some((name) => tx.scope.includes(name)),
      );
  }

  advance() {
    for (const tx of this.transactions) if (!tx.finished) tx.advance();
  }
}
