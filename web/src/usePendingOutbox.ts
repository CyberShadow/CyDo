import { useMemo } from "preact/hooks";
import type { OutboxEntry } from "./protocol";
import type { TaskState } from "./types";
import { useTidProjection } from "./useTaskStore";

export type PendingOutboxEntry =
  | OutboxEntry
  | (Omit<OutboxEntry, "state"> & { state: "sealing" });

const empty: OutboxEntry[] = [];

function pendingProjection(task: TaskState) {
  return {
    items: task.outbox,
    local: task.pendingSeals,
    inputState: task.inputState,
  };
}

export function usePendingOutbox(tid: number) {
  const projection = useTidProjection(tid, pendingProjection);
  const items = projection?.items ?? empty;
  const pending = useMemo(() => {
    if (!projection?.local.length) return items;
    const committed = new Set(items.map(({ id }) => id));
    return [
      ...items,
      ...projection.local
        .filter(({ id }) => !committed.has(id))
        .map(
          ({ id, text, images }): PendingOutboxEntry => ({
            id,
            text,
            images: [...images],
            state: "sealing",
          }),
        ),
    ];
  }, [items, projection?.local]);
  return { items: pending, inputState: projection?.inputState ?? "stopped" };
}
