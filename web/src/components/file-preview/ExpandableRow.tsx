import type { ComponentChildren } from "preact";
import { useState } from "preact/hooks";
import { ExpandToggle } from "./ExpandToggle";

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

  return (
    <div>
      <div class="tool-path-wrap">
        {label}
        {summary}
        {(children || meta) && (
          <span class="local-file-link-controls">
            {children && (
              <ExpandToggle
                label={description}
                expanded={expanded}
                toggle={() => {
                  setExpanded(!expanded);
                }}
              />
            )}
            {meta}
          </span>
        )}
      </div>
      {expanded && children && (
        <div class="local-file-expansion-body">{children}</div>
      )}
    </div>
  );
}
