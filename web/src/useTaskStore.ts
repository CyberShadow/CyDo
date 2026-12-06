import { createContext } from "preact";
import { useLayoutExternalStore } from "./useLayoutExternalStore";
import { useContext } from "preact/hooks";
import type { TaskProjector } from "./taskProjections";
import type { TaskIndexName, TaskReader } from "./taskStore";

export const TaskStoreContext = createContext<TaskReader | null>(null);

export function useTaskStore(explicitStore?: TaskReader): TaskReader {
  const contextStore = useContext(TaskStoreContext);
  const store = explicitStore ?? contextStore;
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
  tid: number | null,
  projector: TaskProjector<Value>,
  reader?: TaskReader,
) {
  const store = useTaskStore(reader);
  return useLayoutExternalStore(
    tid === null ? subscribeNothing : store.subscribeTid(tid),
    () => (tid === null ? undefined : store.projectTid(tid, projector)),
  );
}

const subscribeNothing = () => () => {};

export function useTaskIndex<Name extends TaskIndexName>(
  name: Name,
  reader?: TaskReader,
) {
  const store = useTaskStore(reader);
  return useLayoutExternalStore(store.subscribeIndex(name), () =>
    store.index(name),
  );
}
