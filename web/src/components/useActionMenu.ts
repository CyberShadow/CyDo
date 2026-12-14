import type { RefObject } from "preact";
import { useCallback, useLayoutEffect } from "preact/hooks";
import { useModalOpen, useOverlay } from "../overlay";

export function useActionMenu({
  buttonRef,
  menuRef,
  onDismiss,
  focusOnOpen = true,
}: {
  buttonRef: RefObject<HTMLButtonElement>;
  menuRef: RefObject<HTMLDivElement>;
  onDismiss: () => void;
  focusOnOpen?: boolean;
}) {
  const closeOnEscape = useCallback(() => {
    buttonRef.current!.focus({ preventScroll: true });
    onDismiss();
  }, [buttonRef, onDismiss]);
  const overlayRef = useOverlay(closeOnEscape);
  const isModalOpen = useModalOpen();
  useLayoutEffect(() => {
    const menu = menuRef.current!;
    const button = buttonRef.current!;
    if (focusOnOpen) menu.focus({ preventScroll: true });
    const onClick = (event: MouseEvent) => {
      if (isModalOpen()) return;
      const target = event.target as Node;
      if (!menu.contains(target) && !button.contains(target)) {
        onDismiss();
      }
    };
    document.addEventListener("click", onClick, true);
    return () => {
      if (menu.contains(document.activeElement))
        button.focus({ preventScroll: true });
      document.removeEventListener("click", onClick, true);
    };
  }, [buttonRef, menuRef, isModalOpen, onDismiss, focusOnOpen]);

  return overlayRef;
}
