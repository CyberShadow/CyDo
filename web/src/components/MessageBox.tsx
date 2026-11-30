import type { ComponentProps } from "preact";
import { useCallback, useContext, useRef, useState } from "preact/hooks";
import { HighlightGateContext } from "../highlight";

export function MessageBox({
  class: cls,
  children,
  ...rest
}: Omit<ComponentProps<"div">, "ref" | "class"> & {
  class: string;
}) {
  const parentGate = useContext(HighlightGateContext);
  const [skipped, setSkipped] = useState(true);
  const detach = useRef<(() => void) | null>(null);

  // An effect can miss the browser's initial unskip event.
  const attach = useCallback((element: HTMLDivElement | null) => {
    if (element === null) {
      detach.current?.();
      detach.current = null;
      return;
    }
    const listener = (event: Event) => {
      if (event.target === element) {
        setSkipped((event as ContentVisibilityAutoStateChangeEvent).skipped);
      }
    };
    element.addEventListener("contentvisibilityautostatechange", listener);
    detach.current = () => {
      element.removeEventListener("contentvisibilityautostatechange", listener);
    };
  }, []);

  return (
    <div class={"message " + cls} ref={attach} {...rest}>
      <HighlightGateContext.Provider value={parentGate && !skipped}>
        {children}
      </HighlightGateContext.Provider>
    </div>
  );
}
