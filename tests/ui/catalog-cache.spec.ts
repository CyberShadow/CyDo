import type { BrowserContext, Page } from "@playwright/test";
import { expect, sendMessage, test } from "./fixtures";

const password = "pw-catalog-cache";
const passwordTest = test.extend({ auth: { mode: "password", password } });
const projectPath = "/local/cydo-test-workspace";

type Frame = {
  type?: string;
  tid?: number;
  catalog_rev?: number;
  rev?: number;
  correlation_id?: string;
  task?: { tid: number; title?: string };
  tasks?: { tid: number }[];
};

type AppSocket = {
  url: URL;
  frames: Frame[];
  sent: Frame[];
  closed: boolean;
};

/** The application sockets the page opens, with what each one received. */
function recordSockets(page: Page) {
  const sockets: AppSocket[] = [];
  page.on("websocket", (socket) => {
    const url = new URL(socket.url());
    if (url.pathname !== "/_/ws") return;
    const record: AppSocket = { url, frames: [], sent: [], closed: false };
    sockets.push(record);
    socket.on("framereceived", ({ payload }) => {
      // The key is left out, so that a failing assertion cannot print it.
      const { key: _, ...frame } = JSON.parse(payload.toString()) as Frame & {
        key?: string;
      };
      record.frames.push(frame);
    });
    socket.on("framesent", ({ payload }) => {
      record.sent.push(JSON.parse(payload.toString()) as Frame);
    });
    socket.on("close", () => {
      record.closed = true;
    });
  });
  return sockets;
}

const framesOfType = (socket: AppSocket, type: string) =>
  socket.frames.filter((frame) => frame.type === type);

/**
 * A second browser client that changes tasks, on a same-origin page that does
 * not run the app and so never touches the cache.
 */
async function openControl(context: BrowserContext) {
  const page = await context.newPage();
  await page.goto("/manifest.json");

  /** Send one request and return the first reply of the given type. */
  const request = (frame: object, replyType: string) =>
    page.evaluate(
      ({ frame, replyType }) =>
        new Promise<Frame>((resolve, reject) => {
          const socket = new WebSocket(`ws://${location.host}/_/ws`);
          socket.binaryType = "arraybuffer";
          const correlation_id = crypto.randomUUID();
          socket.onerror = () => {
            reject(new Error("Control socket failed"));
          };
          socket.onmessage = ({ data }) => {
            const reply = JSON.parse(
              typeof data === "string" ? data : new TextDecoder().decode(data),
            ) as Frame & { complete?: boolean; error?: string };
            // Requests are only accepted once the catalog has been sent.
            if (reply.type === "tasks_list" && reply.complete)
              socket.send(JSON.stringify({ ...frame, correlation_id }));
            else if (reply.error !== undefined) reject(new Error(reply.error));
            else if (reply.type === replyType) {
              socket.close();
              resolve(reply);
            }
          };
        }),
      { frame, replyType },
    );

  return {
    async create(agentName: string, title: string) {
      const created = await request(
        {
          type: "create_task",
          workspace: "local",
          project_path: "/tmp/cydo-test-workspace",
          agent_name: agentName,
          entry_point: "agentic",
          title,
        },
        "task_created",
      );
      return created.tid!;
    },
    async rename(tid: number, title: string) {
      await request(
        { type: "set_task_title", tid, title },
        "task_write_result",
      );
    },
    async setDraft(tid: number, base_rev: number, content: string) {
      await request(
        { type: "set_draft", tid, base_rev, content, trigger: "blur" },
        "task_write_result",
      );
    },
    async archive(tid: number) {
      await request(
        { type: "set_archived", tid, content: "true" },
        "task_catalog_updated",
      );
    },
    async delete(tid: number) {
      await request({ type: "delete_task", tid }, "task_deleted");
    },
  };
}

type Manifest = {
  keyId?: string;
  purged?: string;
  snapshotRev?: number;
  rev?: number;
  journalEntries?: number;
};

/** Every record of the cache; empty before the app has created it. */
function readCache(page: Page) {
  return page.evaluate(async () => {
    const databases = await indexedDB.databases();
    if (!databases.some(({ name }) => name === "cydo-catalog")) return null;
    const db = await new Promise<IDBDatabase>((resolve, reject) => {
      const open = indexedDB.open("cydo-catalog");
      open.onsuccess = () => {
        resolve(open.result);
      };
      open.onerror = () => {
        reject(open.error!);
      };
    });
    try {
      if (!db.objectStoreNames.contains("manifest")) return null;
      const tx = db.transaction(["manifest", "snapshot", "roots", "journal"]);
      const all = (store: string) => tx.objectStore(store).getAll();
      const requests = {
        manifest: all("manifest"),
        snapshot: all("snapshot"),
        roots: all("roots"),
        journal: all("journal"),
      };
      await new Promise<void>((resolve) => {
        tx.oncomplete = () => {
          resolve();
        };
      });
      return {
        manifest: requests.manifest.result[0] as Manifest | undefined,
        snapshots: requests.snapshot.result.length,
        roots: requests.roots.result.length,
        journal: requests.journal.result.length,
      };
    } finally {
      db.close();
    }
  });
}

async function manifestOf(page: Page) {
  return (await readCache(page))?.manifest;
}

/** Wait for a snapshot to be written, and return its manifest. */
async function cachedManifest(page: Page) {
  await expect.poll(async () => (await manifestOf(page))?.keyId).toBeTruthy();
  return (await manifestOf(page))!;
}

async function corruptRecord(page: Page, name: "snapshot" | "roots") {
  await page.evaluate(async (name) => {
    const db = await new Promise<IDBDatabase>((resolve) => {
      const open = indexedDB.open("cydo-catalog");
      open.onsuccess = () => {
        resolve(open.result);
      };
    });
    const tx = db.transaction(name, "readwrite");
    const store = tx.objectStore(name);
    const get = store.get(name);
    get.onsuccess = () => {
      const record = get.result as { data: ArrayBuffer };
      new Uint8Array(record.data)[0]! ^= 1;
      store.put(record, name);
    };
    await new Promise((resolve) => {
      tx.oncomplete = resolve;
    });
    db.close();
  }, name);
}

/** Hiding the page appends the pending batch without waiting for its delay. */
async function hidePage(page: Page) {
  await page.evaluate(() => {
    Object.defineProperty(document, "hidden", {
      configurable: true,
      get: () => true,
    });
    document.dispatchEvent(new Event("visibilitychange"));
  });
}

const sidebarLabel = (page: Page, title: string) =>
  page.locator(".sidebar-item .sidebar-label", { hasText: title });

async function expectSidebar(
  page: Page,
  present: string[],
  absent: string[] = [],
) {
  for (const title of present)
    await expect(sidebarLabel(page, title)).toBeVisible();
  for (const title of absent)
    await expect(sidebarLabel(page, title)).toHaveCount(0);
}

/** A load served from the cache: one resume, no list. */
function expectResumed(sockets: AppSocket[]) {
  expect(sockets).toHaveLength(1);
  expect(sockets[0]!.url.searchParams.has("catalog_key")).toBe(true);
  expect(framesOfType(sockets[0]!, "tasks_resume")).toHaveLength(1);
  expect(framesOfType(sockets[0]!, "tasks_list")).toHaveLength(0);
}

/** A load without the cache: a full list, no resume. */
async function expectFullList(socket: AppSocket) {
  expect(socket.url.searchParams.has("catalog_epoch")).toBe(false);
  expect(socket.url.searchParams.has("catalog_key")).toBe(false);
  // A socket is recorded when it is dialed, before its list arrives.
  await receivedReply(socket, "tasks_list");
  expect(framesOfType(socket, "tasks_resume")).toHaveLength(0);
}

test("a reload resumes from the cache and shows tasks the server did not resend", async ({
  page,
  context,
  agentType,
}) => {
  const control = await openControl(context);
  const tid = await control.create(agentType, "Cached only task");
  await page.goto(projectPath);
  await expectSidebar(page, ["Cached only task"]);
  await cachedManifest(page);

  const sockets = recordSockets(page);
  await page.reload();
  await expectSidebar(page, ["Cached only task"]);
  expectResumed(sockets);
  const resume = framesOfType(sockets[0]!, "tasks_resume")[0]!;
  expect(resume.tasks!.map((task) => task.tid)).not.toContain(tid);
});

test("a task deleted while the page was closed disappears after reload", async ({
  page,
  context,
  agentType,
}) => {
  const control = await openControl(context);
  await control.create(agentType, "Surviving task");
  const doomed = await control.create(agentType, "Doomed task");
  await page.goto(projectPath);
  await expectSidebar(page, ["Surviving task", "Doomed task"]);
  await cachedManifest(page);

  await page.goto("/manifest.json");
  await control.delete(doomed);

  const sockets = recordSockets(page);
  await page.goto(projectPath);
  await expectSidebar(page, ["Surviving task"], ["Doomed task"]);
  expectResumed(sockets);
});

test("the browser stores neither plaintext titles nor the key", async ({
  page,
  context,
  agentType,
}) => {
  const consoleText: string[] = [];
  page.on("console", (message) => consoleText.push(message.text()));
  const control = await openControl(context);
  const tid = await control.create(agentType, "Secret snapshot title");
  let received: string | undefined;
  page.on("websocket", (socket) =>
    socket.on("framereceived", ({ payload }) => {
      const frame = JSON.parse(payload.toString()) as {
        type?: string;
        key?: string;
      };
      if (frame.type === "catalog_key") received = frame.key;
    }),
  );
  await page.goto(projectPath);
  await expectSidebar(page, ["Secret snapshot title"]);
  await cachedManifest(page);
  await control.rename(tid, "Secret journal title");
  await expectSidebar(page, ["Secret journal title"]);
  await hidePage(page);
  await expect.poll(async () => (await readCache(page))?.journal).toBe(1);

  // Cached rows were sealed with it, so the page has received it.
  const key = received!;
  const stored = await page.evaluate(async (key) => {
    const latin1 = (bytes: ArrayBuffer | ArrayBufferView) => {
      const view = ArrayBuffer.isView(bytes)
        ? new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength)
        : new Uint8Array(bytes);
      return Array.from(view, (byte) => String.fromCharCode(byte)).join("");
    };
    let cryptoKeys = 0;
    const text: string[] = [];
    const walk = (value: unknown) => {
      if (value instanceof CryptoKey) cryptoKeys++;
      else if (value instanceof ArrayBuffer || ArrayBuffer.isView(value))
        text.push(latin1(value));
      else if (typeof value === "object" && value !== null)
        for (const [name, entry] of Object.entries(value)) {
          text.push(name);
          walk(entry);
        }
      else text.push(String(value));
    };
    for (const { name } of await indexedDB.databases()) {
      const db = await new Promise<IDBDatabase>((resolve) => {
        const open = indexedDB.open(name!);
        open.onsuccess = () => {
          resolve(open.result);
        };
      });
      for (const store of Array.from(db.objectStoreNames)) {
        const request = db.transaction(store).objectStore(store).getAll();
        await new Promise((resolve) => {
          request.onsuccess = resolve;
        });
        walk(request.result);
      }
      db.close();
    }
    walk({ ...localStorage });
    walk({ ...sessionStorage });
    const all = text.join("\n");
    return {
      cryptoKeys,
      records: text.length,
      plaintextTitle:
        all.includes("Secret snapshot title") ||
        all.includes("Secret journal title"),
      keyText: all.includes(key),
      keyBytes: all.includes(atob(key)),
    };
  }, key);

  expect(stored.records).toBeGreaterThan(0);
  expect(stored).toMatchObject({
    cryptoKeys: 0,
    plaintextTitle: false,
    keyText: false,
    keyBytes: false,
  });
  expect(consoleText.filter((line) => line.includes(key)).length).toBe(0);
});

// Each cell is one source line, so the two buttons get their own test.
async function expectLogoutPurges(page: Page, button: string) {
  const signIn = async () => {
    await page.getByLabel("Password").fill(password);
    await page.getByRole("button", { name: "Log in" }).click();
  };
  const sockets = recordSockets(page);
  await page.goto("/");
  await signIn();
  const before = await cachedManifest(page);

  await page
    .locator(".welcome-corner-controls")
    .getByRole("button", { name: "Signed in", exact: true })
    .click();
  await page.getByRole("button", { name: button, exact: true }).click();
  await expect(page.getByLabel("Password")).toBeVisible();
  await expect
    .poll(() => readCache(page))
    .toEqual({
      manifest: { purged: before.keyId },
      snapshots: 0,
      roots: 0,
      journal: 0,
    });

  const seen = sockets.length;
  await signIn();
  // The marker for the old key does not block the new session's cache.
  const after = await cachedManifest(page);
  expect(after.keyId).not.toBe(before.keyId);
  await expectFullList(sockets[seen]!);
}

passwordTest(
  "Log out purges the cache and the next sign-in starts fresh",
  async ({ page }) => {
    await expectLogoutPurges(page, "Log out");
  },
);

passwordTest(
  "Log out everywhere purges the cache and the next sign-in starts fresh",
  async ({ page }) => {
    await expectLogoutPurges(page, "Log out everywhere");
  },
);

passwordTest(
  "a second tab's pending write does not recreate the cache after logout",
  async ({ page, context, agentType }) => {
    await page.goto("/");
    await page.getByLabel("Password").fill(password);
    await page.getByRole("button", { name: "Log in" }).click();
    await expect(page.locator(".welcome-corner-controls")).toBeVisible();
    const control = await openControl(context);
    const tid = await control.create(agentType, "Before logout");

    const other = await context.newPage();
    await other.addInitScript(() => {
      const counter = window as Window & { catalogWrites?: number };
      counter.catalogWrites = 0;
      const transaction = IDBDatabase.prototype.transaction;
      IDBDatabase.prototype.transaction = function (...args) {
        const tx = transaction.apply(this, args);
        if (tx.mode === "readwrite")
          tx.addEventListener("complete", () => counter.catalogWrites!++);
        return tx;
      };
      // Hold the 10 s batch, so that it is still pending at logout.
      const setTimer = window.setTimeout.bind(window);
      window.setTimeout = ((handler: TimerHandler, delay?: number) =>
        delay === 10_000
          ? 0
          : setTimer(handler, delay)) as typeof window.setTimeout;
    });
    // Keep this tab from learning that the session ended, which would also
    // stop its writer.
    await other.route("**/_/auth/status", () => {});
    const sockets = recordSockets(other);
    await other.goto(projectPath);
    await expectSidebar(other, ["Before logout"]);
    await cachedManifest(other);
    await control.rename(tid, "Pending in the other tab");
    await expectSidebar(other, ["Pending in the other tab"]);

    await page
      .locator(".welcome-corner-controls")
      .getByRole("button", { name: "Signed in", exact: true })
      .click();
    await page.getByRole("button", { name: "Log out", exact: true }).click();
    await expect(page.getByLabel("Password")).toBeVisible();
    await expect.poll(() => sockets[0]!.closed).toBe(true);
    await expect
      .poll(async () => (await manifestOf(page))?.purged)
      .toBeTruthy();

    const writes = () =>
      other.evaluate(
        () => (window as Window & { catalogWrites?: number }).catalogWrites!,
      );
    const before = await writes();
    await hidePage(other);
    await expect.poll(writes).toBeGreaterThan(before);
    expect(await readCache(other)).toMatchObject({
      manifest: { purged: expect.any(String) },
      snapshots: 0,
      roots: 0,
      journal: 0,
    });
  },
);

test("two tabs writing in turn leave a cache that resumes to the current catalog", async ({
  page,
  context,
  agentType,
}) => {
  const control = await openControl(context);
  const tids: number[] = [];
  for (const name of ["alpha", "beta", "gamma"])
    tids.push(await control.create(agentType, `Task ${name}`));
  const other = await context.newPage();
  const sockets = recordSockets(other);
  for (const tab of [page, other])
    await tab.addInitScript(() => {
      const counter = window as Window & { journalWrites?: number };
      counter.journalWrites = 0;
      const put = IDBObjectStore.prototype.put;
      IDBObjectStore.prototype.put = function (...args) {
        if (this.name === "journal")
          this.transaction.addEventListener(
            "complete",
            () => counter.journalWrites!++,
          );
        return put.apply(this, args);
      };
      // Hold the 10 s batch, so that a tab appends only when hidden.
      const setTimer = window.setTimeout.bind(window);
      window.setTimeout = ((handler: TimerHandler, delay?: number) =>
        delay === 10_000
          ? 0
          : setTimer(handler, delay)) as typeof window.setTimeout;
    });
  await page.goto(projectPath);
  await other.goto(projectPath);
  for (const tab of [page, other]) {
    await expectSidebar(tab, ["Task gamma"]);
    await cachedManifest(tab);
  }

  const journalWrites = (tab: Page) =>
    tab.evaluate(
      () => (window as Window & { journalWrites?: number }).journalWrites!,
    );
  // Both tabs receive the same changes, so the one hidden first appends them
  // and the other finds them written.
  const appendFirstBy = async (
    writer: Page,
    second: Page,
    present: string[],
    absent: string[],
  ) => {
    for (const tab of [page, other]) await expectSidebar(tab, present, absent);
    const before = await journalWrites(writer);
    await hidePage(writer);
    await expect.poll(() => journalWrites(writer)).toBe(before + 1);
    const latest = Math.max(
      ...sockets[0]!.frames.map((frame) => frame.catalog_rev ?? 0),
    );
    expect((await manifestOf(page))!.rev).toBe(latest);
    await hidePage(second);
  };
  await control.rename(tids[0]!, "Renamed alpha");
  await appendFirstBy(page, other, ["Renamed alpha"], []);
  await control.delete(tids[1]!);
  await control.rename(tids[2]!, "Renamed gamma");
  await appendFirstBy(other, page, ["Renamed gamma"], ["Task beta"]);
  expect((await manifestOf(page))!.journalEntries).toBe(2);

  await other.close();
  await page.goto("/manifest.json");
  await control.rename(tids[0]!, "Renamed while closed");
  const third = await context.newPage();
  const resumed = recordSockets(third);
  await third.goto(projectPath);
  await expectSidebar(
    third,
    ["Renamed while closed", "Renamed gamma"],
    ["Task beta", "Renamed alpha"],
  );
  expectResumed(resumed);
});

test("a full journal is compacted into a snapshot that still loads", async ({
  page,
  context,
  agentType,
}) => {
  const control = await openControl(context);
  await control.create(agentType, "Only in the first snapshot");
  const tid = await control.create(agentType, "Revision 0");
  await page.goto(projectPath);
  await expectSidebar(page, ["Revision 0"]);
  const first = await cachedManifest(page);

  // One journal entry each; the 64th triggers compaction.
  for (let entry = 1; entry <= 64; entry++) {
    await control.rename(tid, `Revision ${entry}`);
    await expect(sidebarLabel(page, `Revision ${entry}`)).toBeVisible();
    const rev = (await manifestOf(page))!.rev!;
    await hidePage(page);
    await expect
      .poll(async () => (await manifestOf(page))!.rev!)
      .toBeGreaterThan(rev);
  }
  await expect.poll(async () => (await readCache(page))!.journal).toBe(0);
  const compacted = (await manifestOf(page))!;
  expect(compacted.journalEntries).toBe(0);
  expect(compacted.snapshotRev).toBeGreaterThan(first.snapshotRev!);

  const sockets = recordSockets(page);
  await page.reload();
  await expectSidebar(page, ["Revision 64", "Only in the first snapshot"]);
  expectResumed(sockets);
});

test("the page loads fully when the database cannot be opened", async ({
  page,
  context,
  agentType,
}) => {
  const control = await openControl(context);
  await control.create(agentType, "Loaded without storage");
  await page.addInitScript(() => {
    IDBFactory.prototype.open = () => {
      throw new DOMException("Storage is disabled", "SecurityError");
    };
  });
  const sockets = recordSockets(page);
  for (let load = 0; load < 2; load++) {
    await page.goto(projectPath);
    await expectSidebar(page, ["Loaded without storage"]);
  }
  expect(sockets).toHaveLength(2);
  for (const socket of sockets) await expectFullList(socket);
});

test("an unreadable snapshot makes the page reconnect once and load fully", async ({
  page,
  context,
  agentType,
}) => {
  const control = await openControl(context);
  await control.create(agentType, "Recovered task");
  await page.goto(projectPath);
  await expectSidebar(page, ["Recovered task"]);
  await cachedManifest(page);
  await corruptRecord(page, "snapshot");

  const sockets = recordSockets(page);
  await page.reload();
  await expectSidebar(page, ["Recovered task"]);
  await expect.poll(() => sockets.length).toBe(2);
  expect(sockets[0]!.url.searchParams.has("catalog_key")).toBe(true);
  await expectFullList(sockets[1]!);
  // The full list replaces the discarded cache, which then loads.
  await cachedManifest(page);
  expect(sockets).toHaveLength(2);

  const again = recordSockets(page);
  await page.reload();
  await expectSidebar(page, ["Recovered task"]);
  expectResumed(again);
});

test("an unreadable roots record makes the page reconnect once and load fully", async ({
  page,
  context,
  agentType,
}) => {
  const control = await openControl(context);
  await control.create(agentType, "Recovered from roots");
  await page.goto(projectPath);
  await expectSidebar(page, ["Recovered from roots"]);
  await cachedManifest(page);
  await corruptRecord(page, "roots");

  const sockets = recordSockets(page);
  await page.reload();
  await expect.poll(() => sockets.length).toBe(2);
  await expectSidebar(page, ["Recovered from roots"]);
  expect(sockets[0]!.url.searchParams.has("catalog_key")).toBe(true);
  await expectFullList(sockets[1]!);
  await cachedManifest(page);
  expect(sockets).toHaveLength(2);

  const again = recordSockets(page);
  await page.reload();
  await expectSidebar(page, ["Recovered from roots"]);
  expectResumed(again);
});

test("a page without a task shows the top-level tasks before decoding the cache", async ({
  page,
  context,
  agentType,
}) => {
  const control = await openControl(context);
  await control.create(agentType, "Unchanged task");
  const renamed = await control.create(agentType, "Old name");
  const archived = await control.create(agentType, "Archived meanwhile");
  const deleted = await control.create(agentType, "Deleted meanwhile");
  await page.goto(projectPath);
  await expectSidebar(page, ["Deleted meanwhile"]);
  await cachedManifest(page);

  await page.goto("/manifest.json");
  await control.rename(renamed, "New name");
  await control.archive(archived);
  await control.delete(deleted);
  await control.create(agentType, "Created meanwhile");

  // Hold the decode of the snapshot, which only the whole cache needs.
  await page.addInitScript(() => {
    const decrypt = SubtleCrypto.prototype.decrypt;
    const released = new Promise<void>((resolve) => {
      Object.assign(window, { releaseDecrypt: resolve });
    });
    SubtleCrypto.prototype.decrypt = async function (...args) {
      const { additionalData } = args[0] as AesGcmParams;
      const role = new TextDecoder().decode(additionalData as BufferSource);
      if (role.startsWith("snapshot/")) await released;
      return decrypt.apply(this, args);
    };
  });
  const sockets = recordSockets(page);
  await page.goto(projectPath);
  const current = ["Unchanged task", "New name", "Created meanwhile"];
  await expectSidebar(page, current, [
    "Old name",
    "Archived meanwhile",
    "Deleted meanwhile",
  ]);
  await expect(page.locator(".sidebar-loading-item")).toBeVisible();
  await expect(page.locator(".sidebar-archive-node")).toHaveCount(0);

  await page.evaluate(() => {
    (window as unknown as { releaseDecrypt: () => void }).releaseDecrypt();
  });
  await expect(page.locator(".sidebar-loading-item")).toHaveCount(0);
  await expect(page.locator(".sidebar-archive-node")).toBeVisible();
  await expectSidebar(page, current, ["Deleted meanwhile"]);
  expectResumed(sockets);
});

/**
 * Load a task whose cache cannot be decrypted, and keep the decode waiting
 * until the returned function is called, with the other tasks still loading.
 */
async function reloadWithStalledDecode(page: Page) {
  await cachedManifest(page);
  await corruptRecord(page, "snapshot");
  return stalledLoad(page, () => page.reload());
}

async function stalledLoad(page: Page, load: () => Promise<unknown>) {
  await page.addInitScript(() => {
    const decrypt = SubtleCrypto.prototype.decrypt;
    const released = new Promise<void>((resolve) => {
      Object.assign(window, { releaseDecrypt: resolve });
    });
    SubtleCrypto.prototype.decrypt = async function (...args) {
      await released;
      return decrypt.apply(this, args);
    };
  });
  const sockets = recordSockets(page);
  await load();
  await expect(page.locator(".sidebar-loading-item")).toBeVisible();
  return {
    sockets,
    async failDecode() {
      await page.evaluate(() => {
        (window as unknown as { releaseDecrypt: () => void }).releaseDecrypt();
      });
      await expect.poll(() => sockets.length).toBe(2);
      await expectFullList(sockets[1]!);
      await expect(page.locator(".sidebar-loading-item")).toHaveCount(0);
    },
  };
}

/** A task with one answered message, open on its own page. */
async function answeredTask(page: Page) {
  await page.goto(projectPath);
  await sendMessage(page, 'Please reply with "first answer"');
  await expect(
    page.getByTestId("assistant-text").getByText("first answer"),
  ).toBeVisible();
  await expect(page).toHaveURL(/\/task\/\d+/);
  return Number(/\/task\/(\d+)/.exec(page.url())![1]);
}

const composer = (page: Page) => page.locator(".input-textarea:visible");

const receivedReply = (socket: AppSocket, type: string) =>
  expect.poll(() => framesOfType(socket, type).length).toBeGreaterThan(0);

test("a message sent while the other tasks load is sent once", async ({
  page,
}) => {
  await answeredTask(page);
  const load = await reloadWithStalledDecode(page);
  await sendMessage(page, 'Please reply with "second answer"');
  await receivedReply(load.sockets[0]!, "task_write_result");
  await load.failDecode();

  await expect(
    page.getByTestId("assistant-text").getByText("second answer"),
  ).toBeVisible();
  await expect(
    page.locator(".message.user-message:visible", { hasText: "second answer" }),
  ).toHaveCount(1);
  await expect(composer(page)).toHaveValue("");
  expect(
    load.sockets[1]!.sent.filter((frame) => frame.type === "seal_draft"),
  ).toEqual([]);
});

test("a draft saved while the other tasks load is not written back over a later one", async ({
  page,
  context,
}) => {
  const control = await openControl(context);
  const tid = await answeredTask(page);
  const load = await reloadWithStalledDecode(page);
  await composer(page).fill("saved while loading");
  await composer(page).blur();
  await receivedReply(load.sockets[0]!, "task_write_result");
  const saved = framesOfType(load.sockets[0]!, "draft_updated").at(-1)!;
  await control.setDraft(tid, saved.rev!, "written elsewhere");
  await load.failDecode();

  await expect(composer(page)).toHaveValue("written elsewhere");
  expect(
    load.sockets[1]!.sent.filter((frame) => frame.type === "set_draft"),
  ).toEqual([]);
});

test("a task created while the other tasks load is created once", async ({
  page,
}) => {
  await answeredTask(page);
  const load = await reloadWithStalledDecode(page);
  await page.locator(".sidebar-new-task").click();
  await composer(page).fill("Created while loading");
  await receivedReply(load.sockets[0]!, "task_created");
  await load.failDecode();

  const [created] = framesOfType(load.sockets[0]!, "task_created");
  await expect(page).toHaveURL(new RegExp(`/task/${created!.tid}$`));
  await expect(composer(page)).toHaveValue("Created while loading");
  // The text reaching the server again shows that the editor has settled.
  await expect
    .poll(() =>
      load.sockets[1]!.sent.filter((frame) => frame.type === "set_draft"),
    )
    .toMatchObject([{ tid: created!.tid }]);
  expect(
    load.sockets[1]!.sent.filter((frame) => frame.type === "create_task"),
  ).toEqual([]);
  await expect(sidebarLabel(page, "Created while loading")).toHaveCount(1);
});

/** The snapshot record's IV, which every write of the record replaces. */
function snapshotIv(page: Page) {
  return page.evaluate(async () => {
    const db = await new Promise<IDBDatabase>((resolve) => {
      const open = indexedDB.open("cydo-catalog");
      open.onsuccess = () => {
        resolve(open.result);
      };
    });
    const get = db.transaction("snapshot").objectStore("snapshot");
    const record = await new Promise<{ iv: Uint8Array } | undefined>(
      (resolve) => {
        const request = get.get("snapshot");
        request.onsuccess = () => {
          resolve(request.result as { iv: Uint8Array } | undefined);
        };
      },
    );
    db.close();
    return record && Array.from(record.iv).join();
  });
}

test("a late clear of a broken snapshot spares another tab's repair", async ({
  page,
  context,
  agentType,
}) => {
  const control = await openControl(context);
  const tid = await control.create(agentType, "Shared task");
  await page.goto(`${projectPath}/task/${tid}`);
  await cachedManifest(page);

  // Both tabs read the broken snapshot before either acts on it.
  const late = await reloadWithStalledDecode(page);
  const other = await context.newPage();
  const repair = await stalledLoad(other, () =>
    other.goto(`${projectPath}/task/${tid}`),
  );
  const broken = await snapshotIv(page);
  await repair.failDecode();
  await expect.poll(() => snapshotIv(other)).not.toBe(broken);
  await expect.poll(() => snapshotIv(other)).toBeTruthy();
  const repaired = await snapshotIv(other);

  // The clear, if any, has committed by the time the tab reconnects.
  await late.failDecode();
  expect(await snapshotIv(page)).toBe(repaired);
});
