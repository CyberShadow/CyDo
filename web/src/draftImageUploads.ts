import { DraftImageUploadRefused, type PendingImage } from "./draftImages";
import type {
  DraftImage,
  DraftImageList,
  DraftImageUploadResponse,
} from "./protocol";

export type DraftImageUploader = (
  tid: number,
  image: PendingImage,
  signal: AbortSignal,
) => Promise<DraftImageUploadResponse>;

type UploadState =
  | { kind: "uploading"; image: PendingImage }
  | { kind: "committed"; image: PendingImage; seq: number }
  | { kind: "cancelled"; seq?: number; removalEpoch?: number };

interface UploadRecord {
  controller?: AbortController;
  state: UploadState;
}

function covered(
  state: UploadState,
  list: DraftImageList,
  listed: boolean,
): boolean {
  if (state.kind === "cancelled")
    return (
      !listed &&
      (state.seq === undefined
        ? state.removalEpoch !== undefined
        : list.seq >= state.seq)
    );
  return listed || (state.kind === "committed" && list.seq >= state.seq);
}

export type DraftImageUploads = ReturnType<typeof createDraftImageUploads>;

export function createDraftImageUploads(upload: DraftImageUploader) {
  const records = new Map<number, Map<string, UploadRecord>>();
  const refusals = new Map<number, string[]>();
  const listeners = new Set<() => void>();
  const notify = () => {
    for (const listener of listeners) listener();
  };

  const forgetTask = (tid: number) => {
    const task = records.get(tid);
    const removed = records.delete(tid);
    const cleared = refusals.delete(tid);
    for (const record of task?.values() ?? []) record.controller?.abort();
    if (removed || cleared) notify();
  };

  return {
    start(tid: number, images: PendingImage[]) {
      if (images.length === 0) return;
      let task = records.get(tid);
      if (!task) {
        task = new Map();
        records.set(tid, task);
      }
      for (const image of images) {
        const { id, name } = image;
        const controller = new AbortController();
        const record: UploadRecord = {
          controller,
          state: { kind: "uploading", image },
        };
        if (task.has(id)) throw new Error("Duplicate draft image upload");
        task.set(id, record);
        void upload(tid, image, controller.signal).then(
          ({ seq }) => {
            if (records.get(tid)?.get(id) !== record) return;
            const state = record.state;
            if (state.kind === "cancelled") state.seq = seq;
            else if (state.kind === "uploading")
              record.state = { kind: "committed", image: state.image, seq };
            notify();
          },
          (error: unknown) => {
            const current = records.get(tid);
            if (current?.get(id) !== record) return;
            if (record.state.kind === "cancelled") {
              if (!(error instanceof DraftImageUploadRefused)) return;
            } else {
              const reason =
                error instanceof Error ? error.message : String(error);
              refusals.set(tid, [
                ...(refusals.get(tid) ?? []),
                `${name} cannot be attached: ${reason}`,
              ]);
            }
            current.delete(id);
            if (current.size === 0) records.delete(tid);
            notify();
          },
        );
      }
      notify();
    },

    remove(tid: number, id: string, list: DraftImageList) {
      let task = records.get(tid);
      const record = task?.get(id);
      if (record?.state.kind === "cancelled")
        throw new Error("Cannot remove an already cancelled image");

      if (list.images.some((image) => image.id === id)) {
        if (!task) {
          task = new Map();
          records.set(tid, task);
        }
        // The mirror already proves insertion. Keep the removal if the
        // original upload request subsequently fails or loses its response.
        task.set(id, { state: { kind: "cancelled", seq: list.seq } });
        record?.controller?.abort();
      } else {
        if (!record) throw new Error("Cannot remove an unknown draft image");
        const state = record.state;
        record.state = {
          kind: "cancelled",
          seq: state.kind === "committed" ? state.seq : undefined,
        };
        record.controller!.abort();
      }
      notify();
    },

    view(tid: number, list: DraftImageList, hidden: ReadonlySet<string>) {
      const task = records.get(tid);
      const persisted: readonly DraftImage[] = list.images.filter(
        ({ id }) =>
          !hidden.has(id) && task?.get(id)?.state.kind !== "cancelled",
      );
      const pending: PendingImage[] = [];
      const listed = new Set(list.images.map(({ id }) => id));
      for (const [id, { state }] of task ?? []) {
        if (
          !hidden.has(id) &&
          state.kind !== "cancelled" &&
          !covered(state, list, listed.has(id))
        )
          pending.push(state.image);
      }
      return { persisted, pending };
    },

    refusals(tid: number): readonly string[] {
      return refusals.get(tid) ?? [];
    },

    clearRefusals(tid: number) {
      if (refusals.delete(tid)) notify();
    },

    reconcile(
      listFor: (tid: number) => DraftImageList | undefined,
      epoch: number,
      requestRemoval: (tid: number, ids: string[]) => void,
      seqFloor = 0,
    ) {
      for (const [tid, task] of records) {
        const observed = listFor(tid);
        if (!observed) continue;
        const list =
          observed.seq < seqFloor ? { ...observed, seq: seqFloor } : observed;
        const listed = new Set(list.images.map(({ id }) => id));
        const remove: string[] = [];
        for (const [id, { state }] of task) {
          const present = listed.has(id);
          if (covered(state, list, present)) task.delete(id);
          else if (
            present &&
            state.kind === "cancelled" &&
            state.removalEpoch !== epoch
          ) {
            state.removalEpoch = epoch;
            remove.push(id);
          }
        }
        if (task.size === 0) records.delete(tid);
        if (remove.length > 0) requestRemoval(tid, remove);
      }
    },

    forgetTask,

    forgetMissingTasks(missing: (tid: number) => boolean) {
      for (const tid of new Set([...records.keys(), ...refusals.keys()])) {
        if (missing(tid)) forgetTask(tid);
      }
    },

    dispose() {
      const tasks = [...records.values()];
      records.clear();
      refusals.clear();
      for (const task of tasks) {
        for (const record of task.values()) record.controller?.abort();
      }
    },

    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => {
        listeners.delete(listener);
      };
    },
  };
}
