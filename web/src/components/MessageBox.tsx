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
import {
  ActivationUnitContext,
  RowActivationContext,
  type UnitHandle,
} from "../messageRowActivation";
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
  const [inView, setInView] = useState(false);
  const activation = useContext(RowActivationContext);
  const parentUnit = useContext(ActivationUnitContext);
  const ownUnit = useRef<UnitHandle>({ top: null });
  const unit = parentUnit ?? ownUnit.current;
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

  const attach = useCallback(
    (element: HTMLDivElement | null) => {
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
      const registration = activation?.register(
        element,
        unit,
        parentUnit === null,
        {
          inView: setInView,
          forced(value) {
            if (value) observeRow(element);
            else unobserveRow(element);
          },
        },
      );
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
        registration?.unregister();
        releaseRow(element);
        element.removeEventListener("click", stop, true);
        element.removeEventListener("toggle", disclosureChanged, true);
      };
    },
    [activation, unit, parentUnit],
  );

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
      <HighlightGateContext.Provider value={parentGate && inView}>
        {/* Nested boxes keep their CSS fallback. In a sub-agent list shorter
            than its cap, a child's unskip can briefly resize the outer row. */}
        <MessageRowContext.Provider value={null}>
          <ActivationUnitContext.Provider value={unit}>
            {children}
          </ActivationUnitContext.Provider>
        </MessageRowContext.Provider>
      </HighlightGateContext.Provider>
    </div>
  );
}
