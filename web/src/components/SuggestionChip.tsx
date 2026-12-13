import { createContext, type ComponentChildren } from "preact";
import { useContext } from "preact/hooks";

import { useLayoutExternalStore } from "../useLayoutExternalStore";

interface SuggestionActions {
  enabled: boolean;
  activate: (text: string, fill: boolean) => void;
  drag: (text: string) => void;
}

export function createSuggestionChipStore() {
  const listeners = new Set<() => void>();
  let actions: SuggestionActions | undefined;
  const getEnabled = () => actions?.enabled ?? false;
  return {
    subscribe: (listener: () => void) => {
      listeners.add(listener);
      return () => {
        listeners.delete(listener);
      };
    },
    getEnabled,
    activate(text: string, fill: boolean) {
      actions?.activate(text, fill);
    },
    drag(text: string) {
      actions?.drag(text);
    },
    setActions(next?: SuggestionActions) {
      const wasEnabled = getEnabled();
      actions = next;
      if (wasEnabled === getEnabled()) return;
      for (const listener of listeners) listener();
    },
  };
}

type SuggestionChipStore = ReturnType<typeof createSuggestionChipStore>;
export const SuggestionChipContext = createContext<SuggestionChipStore | null>(
  null,
);

interface Props {
  body: string;
  children: ComponentChildren;
}

export function SuggestionChip({ body, children }: Props) {
  const store = useContext(SuggestionChipContext);
  return store ? (
    <InteractiveSuggestionChip store={store} body={body}>
      {children}
    </InteractiveSuggestionChip>
  ) : (
    <>{children}</>
  );
}

function InteractiveSuggestionChip({
  store,
  body,
  children,
}: Props & { store: SuggestionChipStore }) {
  const enabled = useLayoutExternalStore(store.subscribe, store.getEnabled);
  return (
    <span
      class="file-reference-chip suggestion-chip"
      role="button"
      tabIndex={0}
      aria-disabled={!enabled}
      data-markdown={body}
      draggable
      title={
        enabled
          ? "Click to send, drag and drop to edit"
          : "Drag and drop to edit"
      }
      onClick={(event) => {
        store.activate(body, event.shiftKey);
      }}
      onKeyDown={(event) => {
        if (event.key !== "Enter" && event.key !== " ") return;
        event.preventDefault();
        event.stopPropagation();
        store.activate(body, event.shiftKey);
      }}
      onDragStart={(event) => {
        event.dataTransfer!.setData("text/plain", body);
        event.dataTransfer!.effectAllowed = "copy";
        store.drag(body);
      }}
    >
      <span class="local-file-link-label">{children}</span>
      <span
        class="local-file-link-controls"
        aria-hidden="true"
        data-markdown=""
      >
        <span class="msg-action-btn">
          <span class="action-icon">
            <svg viewBox="0 0 14 14" fill="currentColor">
              <path d="M2 6h6V3l5 4-5 4V8H2Z" />
            </svg>
          </span>
        </span>
      </span>
    </span>
  );
}
