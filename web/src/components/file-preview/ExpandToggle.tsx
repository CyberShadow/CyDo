export function ExpandToggle({
  label,
  expanded,
  toggle,
}: {
  label: string;
  expanded: boolean;
  toggle: () => void;
}) {
  const action = expanded ? "Collapse" : "Expand";
  return (
    <button
      type="button"
      class="msg-action-btn"
      aria-expanded={expanded}
      aria-label={`${action} ${label}`}
      title={action}
      onClick={toggle}
    >
      <span class="action-icon" aria-hidden="true">
        <svg viewBox="0 0 12 12" fill="currentColor">
          <path
            d={expanded ? "M2 3.5L6 8.5L10 3.5Z" : "M3.5 2L8.5 6L3.5 10Z"}
          />
        </svg>
      </span>
    </button>
  );
}
