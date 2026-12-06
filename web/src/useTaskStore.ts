import { createContext } from "preact";
import { useContext, useRef } from "preact/hooks";
import { useLayoutExternalStore } from "./useLayoutExternalStore";
import type { Block } from "./types";
import {
  noChildren,
  ownsToolChildren,
  selectToolChildren,
  type TimelineChildren,
} from "./lib/timeline";
import { timelineNesting, type TaskProjector } from "./taskProjections";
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

const emptyBlocks: Block[] = [];

export function useTaskBlocks(
  uuid: string,
  blockIds: readonly string[] | undefined,
) {
  const store = useTaskStore();
  const cached = useRef(emptyBlocks);
  return useLayoutExternalStore(
    blockIds?.length ? store.subscribeTask(uuid) : subscribeNothing,
    () => {
      if (!blockIds?.length) return emptyBlocks;
      const blocks = store.getTask(uuid)?.blocks;
      if (!blocks) return emptyBlocks;
      const resolved = blockIds
        .map((id) => blocks.get(id))
        .filter((block) => block !== undefined);
      if (
        resolved.length !== cached.current.length ||
        resolved.some((block, index) => block !== cached.current[index])
      ) {
        cached.current = resolved;
      }
      return cached.current;
    },
  );
}

export function useToolChildren(
  uuid: string,
  blocks: readonly Block[],
): TimelineChildren {
  const store = useTaskStore();
  const cached = useRef(noChildren);
  const ownsChildren = blocks.some(ownsToolChildren);
  return useLayoutExternalStore(
    ownsChildren ? store.subscribeTask(uuid) : subscribeNothing,
    () => {
      if (!ownsChildren) return noChildren;
      cached.current = selectToolChildren(
        blocks,
        store.project(uuid, timelineNesting)?.childrenByParent ?? noChildren,
        cached.current,
      );
      return cached.current;
    },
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
