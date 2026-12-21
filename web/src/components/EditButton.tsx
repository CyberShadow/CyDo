import editIcon from "../icons/edit-14.svg?raw";

export function EditButton({
  title,
  disabled,
  onClick,
}: {
  title: string;
  disabled?: boolean;
  onClick: () => void;
}) {
  return (
    <button
      type="button"
      class="msg-action-btn edit-btn corner-button"
      title={title}
      aria-label={title}
      disabled={disabled}
      onClick={onClick}
    >
      <span
        class="action-icon"
        dangerouslySetInnerHTML={{ __html: editIcon }}
      />
    </button>
  );
}
