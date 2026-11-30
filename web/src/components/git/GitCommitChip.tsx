import type { ComponentChildren } from "preact";
import type { GitCommitReference } from "../../generated/protocol";
import { LinkControls } from "../file-preview/LinkControls";
import { isPlainLinkClick, ownsLinkClick } from "../file-preview/linkClick";

export function GitCommitChip({
  reference,
  written,
  title,
  expanded,
  toggle,
  showToggle = true,
}: {
  reference: GitCommitReference;
  written: { text: string | null; node?: ComponentChildren };
  title?: string;
  expanded: boolean;
  toggle: () => void;
  showToggle?: boolean;
}) {
  const abbrev = reference.hash.slice(0, 7);
  function toggleChip(event: MouseEvent) {
    if (isPlainLinkClick(event) && ownsLinkClick(event)) toggle();
  }

  return (
    <span
      class="task-link task-link-chip git-commit-chip"
      title={title ?? reference.hash}
      onClick={showToggle ? toggleChip : undefined}
    >
      <span class="task-link-title">
        {written.node ?? (written.text || abbrev)}
      </span>
      {showToggle && (
        <LinkControls
          label={`commit ${abbrev}`}
          expanded={expanded}
          toggle={toggle}
        />
      )}
    </span>
  );
}
