import type { ComponentProps } from "preact";
import {
  useCallback,
  useContext,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "preact/hooks";
import { HighlightGateContext } from "../highlight";
import { estimateHeight, type HeightModel } from "../messageHeight";
import {
  MessageListHeightContext,
  MessageRowContext,
  hasViewportHeightCap,
  observeRow,
  registerRow,
  releaseRow,
  rowHeightHint,
  stopRecording,
  unobserveRow,
  updateRow,
} from "../messageHeightCache";

export function MessageBox({
  class: cls,
  children,
  height,
  ...rest
}: Omit<ComponentProps<"div">, "ref" | "class" | "style"> & {
  class: string;
  height?: HeightModel;
}) {
  const parentGate = useContext(HighlightGateContext);
  const [skipped, setSkipped] = useState(true);
  const list = useContext(MessageListHeightContext);
  const id = useContext(MessageRowContext);
  const model = id === null ? undefined : height;
  const width = list?.width;
  const usesViewportHeight = useMemo(
    () => model !== undefined && hasViewportHeightCap(model),
    [model],
  );
  const viewportHeight =
    usesViewportHeight && width !== undefined ? window.innerHeight : undefined;
  const estimate = useMemo(
    () =>
      model !== undefined && width !== undefined
        ? estimateHeight(model, width, viewportHeight)
        : undefined,
    [model, width, viewportHeight],
  );
  const hint =
    list && id !== null && estimate !== undefined
      ? (rowHeightHint(list, id, estimate, viewportHeight) ?? estimate)
      : undefined;
  const row = useRef<HTMLDivElement | null>(null);
  const detach = useRef<(() => void) | null>(null);

  // An effect can miss the browser's initial unskip event.
  const attach = useCallback((element: HTMLDivElement | null) => {
    row.current = element;
    if (element === null) {
      detach.current?.();
      detach.current = null;
      return;
    }
    registerRow(element);
    const stop = () => {
      stopRecording(element);
    };
    const listener = (event: Event) => {
      if (event.target === element) {
        const isSkipped = (event as ContentVisibilityAutoStateChangeEvent)
          .skipped;
        setSkipped(isSkipped);
        if (isSkipped) unobserveRow(element);
        else observeRow(element);
      }
    };
    element.addEventListener("contentvisibilityautostatechange", listener);
    const disclosureChanged = (event: Event) => {
      const details = event.target;
      // Find can open details without a click. A default-open disclosure also
      // emits a toggle on mount, but still matches its rendered default.
      if (
        details instanceof HTMLDetailsElement &&
        details.open !== details.hasAttribute("data-message-default-open")
      ) {
        stop();
      }
    };
    element.addEventListener("click", stop, true);
    element.addEventListener("toggle", disclosureChanged, true);
    detach.current = () => {
      releaseRow(element);
      element.removeEventListener("click", stop, true);
      element.removeEventListener("toggle", disclosureChanged, true);
      element.removeEventListener("contentvisibilityautostatechange", listener);
    };
  }, []);

  useLayoutEffect(() => {
    updateRow(
      row.current!,
      list && id !== null && model !== undefined && estimate !== undefined
        ? { ...list, id, model, estimate, viewportHeight }
        : undefined,
    );
  }, [list, id, model, estimate, viewportHeight]);

  return (
    <div
      class={"message " + cls}
      ref={attach}
      style={
        hint === undefined
          ? undefined
          : { containIntrinsicSize: `auto ${hint}px` }
      }
      {...rest}
    >
      <HighlightGateContext.Provider value={parentGate && !skipped}>
        {/* Nested boxes keep their CSS fallback. In a sub-agent list shorter
            than its cap, a child's unskip can briefly resize the outer row. */}
        <MessageRowContext.Provider value={null}>
          {children}
        </MessageRowContext.Provider>
      </HighlightGateContext.Provider>
    </div>
  );
}
