import { expect, it, vi } from "vitest";
import {
  createDraftImageUploads,
  type DraftImageUploader,
} from "./draftImageUploads";
import { DraftImageUploadRefused, type PendingImage } from "./draftImages";
import type { DraftImageList, DraftImageUploadResponse } from "./protocol";

const tid = 42;
const image: PendingImage = {
  id: "photo",
  name: "photo.png",
  mediaType: "image/png",
  dataURL: "data:image/png;base64,aW1hZ2U=",
  file: new Blob(["image"], { type: "image/png" }),
};
const stored = { id: image.id, name: image.name, media_type: image.mediaType };
const seq = 11;
const listed: DraftImageList = { images: [stored], seq };
const covered: DraftImageList = { images: [], seq };
const older: DraftImageList = { images: [], seq: seq - 1 };
const hidden = new Set<string>();

function setup() {
  let resolve!: (value: DraftImageUploadResponse) => void;
  let reject!: (reason: Error) => void;
  const response = new Promise<DraftImageUploadResponse>((done, fail) => {
    resolve = done;
    reject = fail;
  });
  const upload = vi.fn<DraftImageUploader>(() => response);
  const store = createDraftImageUploads(upload);
  const requestRemoval = vi.fn();
  store.start(tid, [image]);

  return {
    store,
    upload,
    requestRemoval,
    view: (list: DraftImageList) => store.view(tid, list, hidden),
    reconcile: (list: DraftImageList, epoch = 1) => {
      store.reconcile(
        (candidate) => (candidate === tid ? list : undefined),
        epoch,
        requestRemoval,
      );
    },
    succeed: async () => {
      resolve({ image: stored, seq });
      await response;
    },
    fail: async (reason: Error) => {
      reject(reason);
      await Promise.resolve();
    },
  };
}

it.each([
  {
    state: "uploading",
    commit: false,
    cancel: false,
    expected: ["persisted", "pending", "pending"],
  },
  {
    state: "committed",
    commit: true,
    cancel: false,
    expected: ["persisted", "empty", "pending"],
  },
  {
    state: "cancelled with unknown sequence",
    commit: false,
    cancel: true,
    expected: ["empty", "empty", "empty"],
  },
  {
    state: "cancelled with known sequence",
    commit: true,
    cancel: true,
    expected: ["empty", "empty", "empty"],
  },
])(
  "derives the $state view before and after reconciling the published list",
  async ({ commit, cancel, expected }) => {
    const cases = [
      { list: listed, visible: expected[0] },
      { list: covered, visible: expected[1] },
      { list: older, visible: expected[2] },
    ];
    for (const { list, visible } of cases) {
      const { store, succeed, view, reconcile } = setup();
      if (commit) await succeed();
      if (cancel) store.remove(tid, image.id, older);

      const before = view(list);
      expect(before, `list ${JSON.stringify(list)}`).toEqual({
        persisted: visible === "persisted" ? [stored] : [],
        pending: visible === "pending" ? [image] : [],
      });
      reconcile(list);
      expect(view(list)).toEqual(before);
    }
  },
);

it("collects a cancelled upload once its late HTTP sequence is covered", async () => {
  const { store, succeed, view, reconcile } = setup();
  store.remove(tid, image.id, older);
  await succeed();

  reconcile(older);
  expect(view(listed).persisted).toEqual([]);
  reconcile(covered);
  expect(view(listed).persisted).toEqual([stored]);
});

it("clears a cancelled upload on server refusal without leaving a refusal message", async () => {
  const { store, fail, view } = setup();
  store.remove(tid, image.id, older);
  await fail(new DraftImageUploadRefused("Image exceeds the upload limit"));

  expect(view(listed).persisted).toEqual([stored]);
  expect(store.refusals(tid)).toEqual([]);
});

it("keeps a cancelled upload after AbortError until the server lists and removes it", async () => {
  const { store, fail, view, reconcile, requestRemoval } = setup();
  store.remove(tid, image.id, older);
  await fail(new DOMException("Aborted", "AbortError"));

  reconcile(covered);
  expect(view(listed).persisted).toEqual([]);
  expect(store.refusals(tid)).toEqual([]);
  reconcile(listed);
  expect(requestRemoval).toHaveBeenCalledExactlyOnceWith(tid, [image.id]);
  reconcile(covered);
  expect(view(listed).persisted).toEqual([stored]);
});

it("requests removal of a listed cancellation once per connection epoch", () => {
  const { store, reconcile, requestRemoval } = setup();
  store.remove(tid, image.id, older);

  reconcile(listed, 1);
  reconcile(listed, 1);
  expect(requestRemoval.mock.calls).toEqual([[tid, [image.id]]]);

  reconcile(listed, 2);
  reconcile(listed, 2);
  expect(requestRemoval.mock.calls).toEqual([
    [tid, [image.id]],
    [tid, [image.id]],
  ]);
});

it("keeps a removed persisted image hidden through reconnect until the list drops it", () => {
  const upload = vi.fn<DraftImageUploader>();
  const store = createDraftImageUploads(upload);
  const requestRemoval = vi.fn();
  const reconcile = (list: DraftImageList, epoch: number) => {
    store.reconcile(() => list, epoch, requestRemoval);
  };
  store.remove(tid, image.id, listed);
  expect(store.view(tid, listed, hidden).persisted).toEqual([]);
  reconcile(listed, 1);
  reconcile(listed, 1);
  reconcile(listed, 2);
  expect(requestRemoval.mock.calls).toEqual([
    [tid, [image.id]],
    [tid, [image.id]],
  ]);
  expect(store.view(tid, listed, hidden).persisted).toEqual([]);
  reconcile(covered, 2);
  expect(store.view(tid, listed, hidden).persisted).toEqual([stored]);
  expect(upload).not.toHaveBeenCalled();
});

it("keeps a removed persisted image hidden when its old HTTP request fails", async () => {
  const { store, fail, view, reconcile, requestRemoval } = setup();
  store.remove(tid, image.id, listed);
  await fail(new DraftImageUploadRefused("The original response was lost"));
  expect(view(listed).persisted).toEqual([]);
  reconcile(listed);
  expect(requestRemoval).toHaveBeenCalledExactlyOnceWith(tid, [image.id]);
});

it("aborts and drops uploads only for the forgotten task", () => {
  const { store, upload, view } = setup();
  store.start(tid + 1, [image]);
  const firstSignal = upload.mock.calls[0]![2];
  const secondSignal = upload.mock.calls[1]![2];

  store.forgetTask(tid);

  expect(firstSignal.aborted).toBe(true);
  expect(secondSignal.aborted).toBe(false);
  expect(view(older).pending).toEqual([]);
  expect(store.view(tid + 1, older, hidden).pending).toEqual([image]);
});

it("aborts and drops uploads for every task at disposal", () => {
  const { store, upload, view } = setup();
  store.start(tid + 1, [image]);

  store.dispose();

  expect(upload.mock.calls.map(([, , signal]) => signal.aborted)).toEqual([
    true,
    true,
  ]);
  expect(view(older).pending).toEqual([]);
  expect(store.view(tid + 1, older, hidden).pending).toEqual([]);
});
