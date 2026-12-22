import type { FocusStore } from "./focusHistory";

const storeName = "windowHistory";
type ClientHistory = Parameters<FocusStore["record"]>[1];

export function idbFocusStore(): FocusStore {
  const database = new Promise<IDBDatabase>((resolve, reject) => {
    const request = indexedDB.open("cydo-notifications", 2);
    request.onupgradeneeded = ({ oldVersion }) => {
      if (oldVersion === 1) request.result.deleteObjectStore("focus");
      request.result.createObjectStore(storeName);
    };
    request.onsuccess = () => {
      resolve(request.result);
    };
    request.onerror = () => {
      reject(
        new Error("Could not open notification focus history", {
          cause: request.error,
        }),
      );
    };
  });

  async function write<T>(run: (store: IDBObjectStore) => T): Promise<T> {
    const db = await database;
    return new Promise((resolve, reject) => {
      const transaction = db.transaction(storeName, "readwrite");
      const result = run(transaction.objectStore(storeName));
      transaction.oncomplete = () => {
        resolve(result);
      };
      transaction.onabort = () => {
        reject(
          new Error("Notification focus history transaction aborted", {
            cause: transaction.error,
          }),
        );
      };
    });
  }

  return {
    async record(id, change) {
      await write((store) => {
        const request = store.get(id);
        request.onsuccess = () => {
          const previous = request.result as ClientHistory | undefined;
          store.put({ ...previous, ...change }, id);
        };
      });
    },
    retainAndRead(liveIds) {
      return write((store) => {
        const records = new Map<string, ClientHistory>();
        const request = store.openCursor();
        request.onsuccess = () => {
          const cursor = request.result;
          if (!cursor) return;
          const id = cursor.key as string;
          if (liveIds.has(id)) records.set(id, cursor.value as ClientHistory);
          else cursor.delete();
          cursor.continue();
        };
        return records;
      });
    },
  };
}
