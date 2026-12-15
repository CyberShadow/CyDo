import { useLayoutEffect, useRef } from "preact/hooks";

interface Props {
  id: string;
  draft: string;
  onDraftChange: (draft: string) => void;
  disabled: boolean;
  onCompact: (instructions: string) => void;
}

export function CompactAction({
  id,
  draft,
  onDraftChange,
  onCompact,
  disabled,
}: Props) {
  const focusRef = useRef<HTMLInputElement>(null);
  useLayoutEffect(() => {
    focusRef.current!.focus();
  }, []);
  return (
    <div id={id} class="task-panel-compact-strip">
      <form
        class="task-panel-title-control"
        onSubmit={(event) => {
          event.preventDefault();
          if (!disabled) onCompact(draft.trim());
        }}
      >
        <input
          ref={focusRef}
          class="text-input"
          placeholder="Focus (optional)"
          aria-label="Compaction focus"
          disabled={disabled}
          value={draft}
          onInput={(event) => {
            onDraftChange(event.currentTarget.value);
          }}
        />
        <button type="submit" class="btn" disabled={disabled}>
          Compact
        </button>
      </form>
    </div>
  );
}
