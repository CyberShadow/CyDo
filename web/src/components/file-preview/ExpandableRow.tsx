import type { ComponentChildren } from "preact";
import { useState } from "preact/hooks";
import { ExpandToggle } from "./ExpandToggle";
import { isPlainLinkClick } from "./linkClick";

export function ExpandableRow({
  description,
  label,
  summary,
  meta,
  children,
}: {
  description: string;
  label: ComponentChildren;
  summary?: ComponentChildren;
  meta?: ComponentChildren;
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
        {label}
        {summary}
        {(children || meta) && (
          <span class="local-file-link-controls">
            {children && (
              <ExpandToggle
                label={description}
                expanded={expanded}
                toggle={toggle}
              />
            )}
            {meta}
          </span>
        )}
      </div>
      {expanded && children && (
        <div class="local-file-expansion expandable-row-frame">
          <div class="local-file-expansion-body">{children}</div>
        </div>
      )}
    </div>
  );
}
