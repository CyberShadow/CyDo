import type { ComponentChildren } from "preact";
import { useState } from "preact/hooks";
import { CopyButton } from "../CopyButton";
import { ExpandToggle } from "./ExpandToggle";
import { isPlainLinkClick } from "./linkClick";

export function ExpandableCard({
  description,
  label,
  labelHref,
  annotation,
  summary,
  controls,
  copyPath,
  children,
  collapseHostedPreview,
}: {
  description: string;
  label: ComponentChildren;
  labelHref?: string;
  annotation?: ComponentChildren;
  summary?: ComponentChildren;
  controls?: ComponentChildren;
  copyPath?: string;
  children?: ComponentChildren;
  collapseHostedPreview?: () => void;
}) {
  const [localExpanded, setExpanded] = useState(false);

  const hosted = collapseHostedPreview !== undefined;
  const expanded = hosted || localExpanded;
  function toggleLocal() {
    setExpanded((previous) => !previous);
  }
  const toggle = collapseHostedPreview ?? toggleLocal;

  function onRowClick(event: MouseEvent) {
    if (
      isPlainLinkClick(event) &&
      window.getSelection()?.isCollapsed !== false &&
      !(event.target as Element).closest("a, button, .git-commit-chip")
    ) {
      toggle();
    }
  }

  return (
    <figure
      class={
        hosted ? "expandable-card local-file-expansion" : "expandable-card"
      }
      data-expanded={expanded}
      data-markdown={hosted ? "" : undefined}
    >
      <figcaption
        title={hosted ? description : undefined}
        class="tool-path-wrap expandable-card-header"
        onClick={children ? onRowClick : undefined}
      >
        <span class="expandable-card-label">
          {labelHref === undefined ? (
            label
          ) : (
            <a
              href={labelHref}
              target="_blank"
              rel="noopener noreferrer"
              onClick={(event) => {
                if (!isPlainLinkClick(event)) return;
                event.preventDefault();
                if (window.getSelection()?.isCollapsed !== false) toggle();
              }}
            >
              {label}
            </a>
          )}
          {copyPath !== undefined && <CopyButton text={copyPath} />}
          {annotation}
        </span>
        <span class="expandable-card-summary">{summary}</span>
        <span class="local-file-link-controls">
          {children && !hosted && (
            <ExpandToggle
              label={description}
              expanded={expanded}
              toggle={toggle}
            />
          )}
          {controls}
        </span>
      </figcaption>
      {expanded && children && (
        <div class="local-file-expansion-body expandable-card-body">
          {children}
        </div>
      )}
    </figure>
  );
}
