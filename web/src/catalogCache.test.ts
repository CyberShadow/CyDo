import { afterEach, expect, it, vi } from "vitest";
import { importCatalogKey, purgeCatalog } from "./catalogCache";

afterEach(() => {
  vi.restoreAllMocks();
});

it.each(["succeeds", "fails"] as const)(
  "zeroes the raw key bytes when the import %s",
  async (outcome) => {
    let raw: Uint8Array | undefined;
    vi.spyOn(crypto.subtle, "importKey").mockImplementation(((
      _format: string,
      bytes: Uint8Array,
    ) => {
      raw = bytes;
      return outcome === "succeeds"
        ? Promise.resolve({})
        : Promise.reject(new Error("unsupported"));
    }) as unknown as typeof crypto.subtle.importKey);

    await importCatalogKey(btoa("secret")).catch(() => {});

    expect([...raw!]).toEqual([0, 0, 0, 0, 0, 0]);
  },
);

/** A database holding only a manifest, recording what a transaction does. */
function manifestDatabase(manifest: object) {
  const writes: unknown[] = [];
  const db = {
    transaction: () => {
      const tx = {
        oncomplete: () => {},
        objectStore: (name: string) => ({
          get: () => {
            const request = { result: manifest, onsuccess: () => {} };
            queueMicrotask(() => {
              request.onsuccess();
              tx.oncomplete();
            });
            return request;
          },
          clear: () => writes.push(["clear", name]),
          put: (value: unknown) => writes.push(["put", value]),
        }),
      };
      return tx;
    },
  };
  return { db: db as unknown as IDBDatabase, writes };
}

it.each(["received", "read"])(
  "marks the purge with the manifest's key when it is the one %s",
  async (keyId) => {
    const { db, writes } = manifestDatabase({ keyId });
    await purgeCatalog(db, ["received", "read"]);
    expect(writes).toEqual([
      ["clear", "manifest"],
      ["clear", "snapshot"],
      ["clear", "roots"],
      ["clear", "journal"],
      ["put", { purged: keyId }],
    ]);
  },
);

it("leaves a cache of a foreign key untouched", async () => {
  const { db, writes } = manifestDatabase({ keyId: "foreign" });
  await purgeCatalog(db, ["received", "read"]);
  expect(writes).toEqual([]);
});
