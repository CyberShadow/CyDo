import { useCallback, useEffect, useState } from "preact/hooks";

export function useOutlinePane(canToggle: boolean) {
  const [outlineOpen, setOutlineOpen] = useState(
    () => localStorage.getItem("outlineOpen") === "true",
  );

  useEffect(() => {
    localStorage.setItem("outlineOpen", String(outlineOpen));
  }, [outlineOpen]);

  const toggleOutline = useCallback(() => {
    setOutlineOpen((open) => !open);
  }, []);

  const closeOutline = useCallback(() => {
    setOutlineOpen(false);
  }, []);

  useEffect(() => {
    if (!canToggle) return;
    const handler = (event: KeyboardEvent) => {
      if (
        (event.ctrlKey || event.metaKey) &&
        event.shiftKey &&
        event.key === "L"
      ) {
        event.preventDefault();
        toggleOutline();
      }
    };
    document.addEventListener("keydown", handler);
    return () => {
      document.removeEventListener("keydown", handler);
    };
  }, [canToggle, toggleOutline]);

  return { outlineOpen, closeOutline, toggleOutline };
}
