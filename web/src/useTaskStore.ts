import { createContext } from "preact";
import { useLayoutExternalStore } from "./useLayoutExternalStore";
import { useContext } from "preact/hooks";
import type { TaskProjector } from "./taskProjections";
import type { TaskIndexName, TaskReader } from "./taskStore";

export const TaskStoreContext = createContext<TaskReader | null>(null);

export function useTaskStore(): TaskReader {
  const store = useContext(TaskStoreContext);
  if (!store) throw new Error("Missing TaskStoreContext provider");
  return store;
}

export function useTaskProjection<Value>(
  uuid: string,
  projector: TaskProjector<Value>,
) {
  const store = useTaskStore();
  return useLayoutExternalStore(store.subscribeTask(uuid), () =>
    store.project(uuid, projector),
  );
}

export function useTidProjection<Value>(
  tid: number,
  projector: TaskProjector<Value>,
) {
  const store = useTaskStore();
  return useLayoutExternalStore(store.subscribeTid(tid), () =>
    store.projectTid(tid, projector),
  );
}

export function useTaskIndex<Name extends TaskIndexName>(name: Name) {
  const store = useTaskStore();
  return useLayoutExternalStore(store.subscribeIndex(name), () =>
    store.index(name),
  );
}
