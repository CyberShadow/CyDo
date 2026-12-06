import { useMemo } from "preact/hooks";
import { isPendingSend, outbox } from "./outbox";
import { useLayoutExternalStore } from "./useLayoutExternalStore";

export function usePendingOutbox(tid: number) {
  const entries = useLayoutExternalStore(outbox.subscribe, () =>
    outbox.byTidSnapshot(tid),
  );
  return useMemo(() => entries.filter(isPendingSend), [entries]);
}
