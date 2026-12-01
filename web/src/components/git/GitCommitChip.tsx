import { useRef } from "preact/hooks";
import type { ComponentChildren } from "preact";
import type { GitCommitReference } from "../../generated/protocol";
import { isGitObjectHash } from "../../lib/gitObjectUri";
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
  written: { text: string; node?: ComponentChildren };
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
  const hashLabel =
    written.text === "" ||
    (isGitObjectHash(written.text) &&
      resolvedHash.startsWith(written.text.toLowerCase()));
  const unresolved = subject.kind === "unresolved";
  const canToggle = showToggle && !unresolved;
  const resolvedTitle =
    subject.kind === "resolved"
      ? [subject.hash, subject.subject].filter(Boolean).join(" · ")
      : hashLabel
        ? reference.hash
        : (title ?? reference.hash);
  const chipTitle = unresolved
    ? subject.reason
    : !hashLabel &&
        (subject.kind !== "resolved" || written.text !== subject.subject)
      ? `${resolvedTitle}\n${written.text}`
      : resolvedTitle;
  function toggleChip(event: MouseEvent) {
    if (isPlainLinkClick(event) && ownsLinkClick(event)) toggle();
  }

  return (
    <span
      ref={element}
      class={`task-link task-link-chip git-commit-chip${unresolved ? " local-file-link-inert" : ""}`}
      title={chipTitle}
      onClick={canToggle ? toggleChip : undefined}
    >
      <span
        class={
          unresolved
            ? "task-link-title markdown-task-reference-label"
            : "task-link-title"
        }
      >
        <code class="git-commit-hash">{abbrev}</code>
        {!hashLabel && <> {written.node ?? written.text}</>}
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
