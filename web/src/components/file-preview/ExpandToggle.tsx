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
        <svg viewBox="0 0 14 14" fill="currentColor">
          <path d={expanded ? "M2 4h10l-5 6z" : "M4 2l6 5-6 5z"} />
        </svg>
      </span>
    </button>
  );
}
