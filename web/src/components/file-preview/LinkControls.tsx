import type { ComponentChildren } from "preact";
import { ExpandToggle } from "./ExpandToggle";

export function LinkControls({
  label,
  expanded,
  toggle,
  children,
}: {
  label: string;
  expanded: boolean;
  toggle: () => void;
  children?: ComponentChildren;
}) {
  return (
    <span class="local-file-link-controls" data-markdown="">
      {children}
      <ExpandToggle label={label} expanded={expanded} toggle={toggle} />
    </span>
  );
}
