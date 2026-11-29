import { createContext, type ComponentChildren } from "preact";
import { useCallback, useContext, useRef, useState } from "preact/hooks";

interface OverlayState {
  overlayOpen: boolean;
  isOverlayOpen: () => boolean;
  registerOverlay: () => () => void;
}

const OverlayContext = createContext<OverlayState | null>(null);

function useOverlayContext() {
  const context = useContext(OverlayContext);
  if (context === null) throw new Error("OverlayProvider is required");
  return context;
}

export function OverlayProvider({ children }: { children: ComponentChildren }) {
  const count = useRef(0);
  const [overlayOpen, setOverlayOpen] = useState(false);
  const isOverlayOpen = useCallback(() => count.current > 0, []);
  const registerOverlay = useCallback(() => {
    setOverlayOpen(++count.current > 0);
    return () => {
      setOverlayOpen(--count.current > 0);
    };
  }, []);

  return (
    <OverlayContext.Provider
      value={{ overlayOpen, isOverlayOpen, registerOverlay }}
    >
      {children}
    </OverlayContext.Provider>
  );
}

export function useOverlay() {
  const { registerOverlay } = useOverlayContext();
  // Preact attaches refs before running layout effects in the same commit.
  return useCallback(
    (element: HTMLElement | null) => {
      if (element) return registerOverlay();
    },
    [registerOverlay],
  );
}

export function useOverlayOpen() {
  const { overlayOpen, isOverlayOpen } = useOverlayContext();
  return { overlayOpen, isOverlayOpen };
}
