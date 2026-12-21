import closedIcon from "../icons/disclosure-closed.svg?raw";
import openIcon from "../icons/disclosure-open.svg?raw";
import { iconHtml } from "../icons/iconHtml";

export function DisclosureIcon({
  open,
  class: extraClass,
}: {
  open: boolean;
  class?: string;
}) {
  return (
    <span
      class={extraClass ? `disclosure-icon ${extraClass}` : "disclosure-icon"}
      aria-hidden="true"
      dangerouslySetInnerHTML={iconHtml(open ? openIcon : closedIcon)}
    />
  );
}
