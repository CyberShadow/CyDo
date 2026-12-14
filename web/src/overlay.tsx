import {
  createContext,
  type ComponentChildren,
  type FocusEventHandler,
  type JSX,
  type KeyboardEventHandler,
} from "preact";
import {
  useCallback,
  useContext,
  useLayoutEffect,
  useRef,
  useState,
} from "preact/hooks";

interface ModalEntry {
  close: () => void;
}

interface OverlayState {
  overlayOpen: boolean;
  isOverlayOpen: () => boolean;
  registerOverlay: (onEscape?: () => void) => () => void;
  isModalOpen: () => boolean;
  registerModal: (entry: ModalEntry) => () => void;
}

const OverlayContext = createContext<OverlayState | null>(null);

function useOverlayContext() {
  const context = useContext(OverlayContext);
  if (context === null) throw new Error("OverlayProvider is required");
  return context;
}

export function OverlayProvider({ children }: { children: ComponentChildren }) {
  const count = useRef(0);
  const actionMenus = useRef<Array<() => void>>([]);
  const modals = useRef<ModalEntry[]>([]);
  const [overlayOpen, setOverlayOpen] = useState(false);
  const isOverlayOpen = useCallback(() => count.current > 0, []);
  const registerOverlay = useCallback((onEscape?: () => void) => {
    if (onEscape) actionMenus.current.push(onEscape);
    setOverlayOpen(++count.current > 0);
    return () => {
      if (onEscape) {
        const index = actionMenus.current.indexOf(onEscape);
        actionMenus.current.splice(index, 1);
      }
      setOverlayOpen(--count.current > 0);
    };
  }, []);

  const isModalOpen = useCallback(() => modals.current.length > 0, []);
  const registerModal = useCallback(
    (entry: ModalEntry) => {
      modals.current.push(entry);
      const unregisterOverlay = registerOverlay();
      return () => {
        const index = modals.current.indexOf(entry);
        if (index === -1) throw new Error("Modal is not registered");
        modals.current.splice(index, 1);
        unregisterOverlay();
      };
    },
    [registerOverlay],
  );

  useLayoutEffect(() => {
    let ownsEscapePress = false;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return;
      const close = modals.current.at(-1)?.close ?? actionMenus.current.at(-1);
      if (!event.repeat) ownsEscapePress = close !== undefined;
      if (!close && !ownsEscapePress) return;

      event.preventDefault();
      event.stopImmediatePropagation();
      if (!event.repeat) close?.();
    };
    const releaseEscape = () => {
      ownsEscapePress = false;
    };
    const onKeyUp = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || !ownsEscapePress) return;
      event.preventDefault();
      event.stopImmediatePropagation();
      releaseEscape();
    };
    window.addEventListener("keydown", onKeyDown, true);
    window.addEventListener("keyup", onKeyUp, true);
    window.addEventListener("blur", releaseEscape);
    return () => {
      window.removeEventListener("keydown", onKeyDown, true);
      window.removeEventListener("keyup", onKeyUp, true);
      window.removeEventListener("blur", releaseEscape);
    };
  }, []);

  return (
    <OverlayContext.Provider
      value={{
        overlayOpen,
        isOverlayOpen,
        registerOverlay,
        isModalOpen,
        registerModal,
      }}
    >
      {children}
    </OverlayContext.Provider>
  );
}

export function useOverlay(onEscape?: () => void) {
  const { registerOverlay } = useOverlayContext();
  // Preact attaches refs before running layout effects in the same commit.
  return useCallback(
    (element: HTMLElement | null) => {
      if (element) return registerOverlay(onEscape);
    },
    [registerOverlay, onEscape],
  );
}

export function useOverlayOpen() {
  const { overlayOpen, isOverlayOpen } = useOverlayContext();
  return { overlayOpen, isOverlayOpen };
}

export function useModalOpen() {
  return useOverlayContext().isModalOpen;
}

type ModalLabel = { "aria-label": string } | { "aria-labelledby": string };

export function Modal({
  class: panelClass,
  onClose,
  children,
  ...dialogProps
}: ModalLabel & {
  class: string;
  onClose: () => void;
  onKeyDown?: KeyboardEventHandler<HTMLDialogElement>;
  onKeyUp?: (event: KeyboardEvent) => void;
  onFocusOut?: FocusEventHandler<HTMLDialogElement>;
  children: ComponentChildren;
}): JSX.Element {
  const { registerModal } = useOverlayContext();
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;
  const ref = useCallback(
    (dialog: HTMLDialogElement | null) => {
      if (!dialog) return;
      dialog.showModal();
      const unregister = registerModal({
        close: () => {
          onCloseRef.current();
        },
      });
      return () => {
        unregister();
        dialog.close();
      };
    },
    [registerModal],
  );

  return (
    <dialog
      {...dialogProps}
      ref={ref}
      class="modal"
      onClick={(event) => {
        if (event.target === event.currentTarget) onCloseRef.current();
      }}
      onCancel={(event) => {
        event.preventDefault();
        onCloseRef.current();
      }}
    >
      <div class={`modal-panel ${panelClass}`}>{children}</div>
    </dialog>
  );
}
