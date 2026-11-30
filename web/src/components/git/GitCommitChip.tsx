import { useRef } from "preact/hooks";
import type { ComponentChildren } from "preact";
import type { GitCommitReference } from "../../generated/protocol";
import { LinkControls } from "../file-preview/LinkControls";
import { isPlainLinkClick, ownsLinkClick } from "../file-preview/linkClick";
import { useGitSubject } from "./GitSubjectBatch";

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
  const element = useRef<HTMLSpanElement>(null);
  const subject = useGitSubject(reference, element);
  const resolvedHash =
    subject.kind === "resolved" ? subject.hash : reference.hash;
  const abbrev = resolvedHash.slice(0, 7);
  const writtenLabel = written.node ?? (written.text || abbrev);
  const hashLabel =
    written.text === "" ||
    (written.text !== null &&
      /^[0-9a-f]+$/i.test(written.text) &&
      resolvedHash.startsWith(written.text.toLowerCase()));
  const unresolved = subject.kind === "unresolved";
  const canToggle = showToggle && !unresolved;
  const resolvedTitle =
    subject.kind === "resolved"
      ? [subject.hash, subject.subject].filter(Boolean).join(" · ")
      : hashLabel
        ? reference.hash
        : (title ?? reference.hash);
  function toggleChip(event: MouseEvent) {
    if (isPlainLinkClick(event) && ownsLinkClick(event)) toggle();
  }

  return (
    <span
      ref={element}
      class={`task-link task-link-chip git-commit-chip${unresolved ? " local-file-link-inert" : ""}`}
      title={unresolved ? subject.reason : resolvedTitle}
      onClick={canToggle ? toggleChip : undefined}
    >
      <span
        class={
          unresolved
            ? "task-link-title markdown-task-reference-label"
            : "task-link-title"
        }
      >
        {hashLabel ? (
          <>
            <code>{abbrev}</code>
            {subject.kind === "resolved" && subject.subject && (
              <span class="git-commit-chip-subject"> · {subject.subject}</span>
            )}
          </>
        ) : (
          writtenLabel
        )}
      </span>
      {canToggle && (
        <LinkControls
          label={`commit ${abbrev}`}
          expanded={expanded}
          toggle={toggle}
        />
      )}
    </span>
  );
}

export function DetachedGitCommitToggle({
  reference,
  expanded,
  toggle,
}: {
  reference: GitCommitReference;
  expanded: boolean;
  toggle: () => void;
}) {
  const subject = useGitSubject(reference);
  if (subject.kind === "unresolved") return null;
  const abbrev = (
    subject.kind === "resolved" ? subject.hash : reference.hash
  ).slice(0, 7);
  return (
    <LinkControls
      label={`commit ${abbrev}`}
      expanded={expanded}
      toggle={toggle}
    />
  );
}
