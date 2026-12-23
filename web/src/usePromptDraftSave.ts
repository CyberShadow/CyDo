import { useLayoutEffect, useMemo, useRef } from "preact/hooks";
import { debounce } from "./debounce";

export function usePromptDraftSave<Draft>(
  draft: Draft,
  save: (draft: Draft) => void,
) {
  const queuedDraft = useRef<Draft>();
  const saveRef = useRef(save);
  saveRef.current = save;
  const later = useMemo(
    () =>
      debounce((draft: Draft) => {
        saveRef.current(draft);
      }, 500),
    [],
  );

  useLayoutEffect(() => {
    if (draft !== queuedDraft.current) later.cancel();
  }, [draft, later]);

  useLayoutEffect(() => {
    const flush = () => {
      later.flush();
    };
    window.addEventListener("pagehide", flush);
    return () => {
      window.removeEventListener("pagehide", flush);
      flush();
    };
  }, [later]);

  return {
    now(draft: Draft) {
      later.cancel();
      save(draft);
    },
    later(draft: Draft) {
      queuedDraft.current = draft;
      later(draft);
    },
    cancel: later.cancel,
    flush() {
      later.flush();
    },
  };
}
