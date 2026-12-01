import type { ComponentChildren } from "preact";
import { useState } from "preact/hooks";
import { PathDisplay } from "../PathDisplay";
import { ExpandToggle } from "./ExpandToggle";
import { isPlainLinkClick } from "./linkClick";

export function ExpandableRow({
  description,
  label,
  labelHref,
  summary,
  controls,
  caption,
  children,
}: {
  description: string;
  label: ComponentChildren;
  labelHref?: string;
  summary?: ComponentChildren;
  controls?: ComponentChildren;
  caption?: string;
  children?: ComponentChildren;
}) {
  const [expanded, setExpanded] = useState(false);

  function toggle() {
    setExpanded((previous) => !previous);
  }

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
    <div class="expandable-row">
      <div
        class="tool-path-wrap expandable-row-header"
        onClick={children ? onRowClick : undefined}
      >
        <span class="expandable-row-label">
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
        </span>
        <span class="expandable-row-summary">{summary}</span>
        <span class="local-file-link-controls">
          {children && (
            <ExpandToggle
              label={description}
              expanded={expanded}
              toggle={toggle}
            />
          )}
          {controls}
        </span>
      </div>
      {expanded && children && (
        <figure class="local-file-expansion expandable-row-frame">
          {caption !== undefined && (
            <figcaption class="local-file-expansion-caption" title={caption}>
              <PathDisplay path={caption} />
            </figcaption>
          )}
          <div class="local-file-expansion-body">{children}</div>
        </figure>
      )}
    </div>
  );
}
