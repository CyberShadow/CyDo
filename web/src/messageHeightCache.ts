import { createContext, type RefObject } from "preact";
import { useLayoutEffect, useMemo, useState } from "preact/hooks";
import { estimateHeight, type HeightModel } from "./messageHeight";

export const MAX_ENTRIES = 10_000;

type HeightEntry = { height: number; estimate: number };

export class HeightCache {
  private entries = new Map<string, HeightEntry>();

  get size() {
    return this.entries.size;
  }

  get(key: string, estimate: number): number | undefined {
    const entry = this.entries.get(key);
    if (entry?.estimate !== estimate) return undefined;
    this.entries.delete(key);
    this.entries.set(key, entry);
    return entry.height;
  }

  record(key: string, entry: HeightEntry) {
    this.entries.delete(key);
    this.entries.set(key, entry);
    if (this.entries.size > MAX_ENTRIES) {
      this.entries.delete(this.entries.keys().next().value!);
    }
  }
}

export type ListWidth = { width: number };
type ListHeightContext = { taskUuid: string; list: ListWidth; width: number };
type RowModel = ListHeightContext & {
  id: string;
  estimate: number;
  model: HeightModel;
  viewportHeight: number | undefined;
};
type RowRegistration = {
  model?: RowModel;
  recording: boolean;
  laidOut: boolean;
};
type ObservedList = ListWidth & { notify: (width: number) => void };

export const MessageListHeightContext = createContext<ListHeightContext | null>(
  null,
);
export const MessageRowContext = createContext<string | null>(null);

const heights = new HeightCache();
const lists = new Map<Element, ObservedList>();
const listResizeCallbacks = new Map<Element, () => void>();
const rows = new Map<Element, RowRegistration>();
let observer: ResizeObserver | undefined;

export function hasViewportHeightCap(model: HeightModel): boolean {
  return model.segments.some(
    (segment) =>
      segment.kind === "capped" &&
      (segment.cap === "half-viewport" || hasViewportHeightCap(segment.model)),
  );
}

function key(
  taskUuid: string,
  id: string,
  width: number,
  viewportHeight: number | undefined,
) {
  const sizeKey =
    viewportHeight === undefined ? width : `${width}:${viewportHeight}`;
  return `${taskUuid}\n${id}\n${sizeKey}`;
}

function sharedObserver(): ResizeObserver {
  return (observer ??= new ResizeObserver((entries) => {
    const hidden = new Set<ListWidth>();
    const resized = new Set<() => void>();
    for (const entry of entries) {
      const onResize = listResizeCallbacks.get(entry.target);
      if (onResize) resized.add(onResize);
      const list = lists.get(entry.target);
      if (!list) continue;
      const width = Math.round(entry.contentBoxSize[0]!.inlineSize);
      if (width === 0) {
        hidden.add(list);
      } else if (width !== list.width) {
        list.width = width;
        list.notify(width);
      }
    }
    const liveViewportHeight = window.innerHeight;
    for (const entry of entries) {
      const row = rows.get(entry.target);
      if (!row?.recording || !row.laidOut || !row.model) continue;
      const { list, taskUuid, id, estimate, model, width, viewportHeight } =
        row.model;
      const height = entry.contentBoxSize[0]!.blockSize;
      if (list.width === 0 || hidden.has(list) || height === 0) continue;
      const measuredViewport =
        viewportHeight === undefined ? undefined : liveViewportHeight;
      // A cap can affect a rendered row even if it did not limit its estimate.
      // Key such measurements by the actual viewport used during delivery.
      heights.record(key(taskUuid, id, list.width, measuredViewport), {
        height,
        estimate:
          width === list.width && viewportHeight === measuredViewport
            ? estimate
            : estimateHeight(model, list.width, measuredViewport),
      });
    }
    for (const onResize of resized) onResize();
  }));
}

// Observe the viewport, whose size is independent of the transcript rows.
// Width updates can resize the content through intrinsic-size hints during
// delivery. ResizeObserver can deliver that resize in the same cycle because
// the content is deeper than the viewport that triggered the update.
export function useListWidth(
  ref: RefObject<HTMLDivElement>,
  scroll?: { contentRef: RefObject<HTMLDivElement>; onResize: () => void },
) {
  const contentRef = scroll?.contentRef;
  const onResize = scroll?.onResize;
  const [width, setWidth] = useState(0);
  const list = useMemo<ObservedList>(
    () => ({ width: 0, notify: setWidth }),
    [],
  );
  useLayoutEffect(() => {
    const element = ref.current!;
    lists.set(element, list);
    const resizeObserver = sharedObserver();
    resizeObserver.observe(element);
    const content = contentRef?.current;
    if (content && onResize) {
      listResizeCallbacks.set(element, onResize);
      listResizeCallbacks.set(content, onResize);
      resizeObserver.observe(content);
    }
    return () => {
      resizeObserver.unobserve(element);
      lists.delete(element);
      if (content) {
        resizeObserver.unobserve(content);
        listResizeCallbacks.delete(element);
        listResizeCallbacks.delete(content);
      }
    };
  }, [ref, list, contentRef, onResize]);
  return { list, width };
}

export function rowHeightHint(
  { taskUuid, width }: ListHeightContext,
  id: string,
  estimate: number,
  viewportHeight: number | undefined,
): number | undefined {
  return heights.get(key(taskUuid, id, width, viewportHeight), estimate);
}

export function registerRow(element: Element) {
  rows.set(element, { recording: true, laidOut: false });
}

export function updateRow(element: Element, model: RowModel | undefined) {
  const row = rows.get(element)!;
  const wasModeled = row.model !== undefined;
  row.model = model;
  if (row.recording && row.laidOut) {
    if (!wasModeled && model) sharedObserver().observe(element);
    if (wasModeled && !model) observer!.unobserve(element);
  }
}

// Record heights while activation forces a row to lay out.
export function observeRow(element: Element) {
  const row = rows.get(element)!;
  row.laidOut = true;
  if (row.recording && row.model) sharedObserver().observe(element);
}

// Ignore pending deliveries once activation releases the row.
export function unobserveRow(element: Element) {
  const row = rows.get(element)!;
  row.laidOut = false;
  observer?.unobserve(element);
}

export function stopRecording(element: Element) {
  rows.get(element)!.recording = false;
  observer?.unobserve(element);
}

export function releaseRow(element: Element) {
  observer?.unobserve(element);
  rows.delete(element);
}
