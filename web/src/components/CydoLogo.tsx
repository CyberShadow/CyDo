import cydoIcon from "../icons/cydo-13.svg?raw";
import { iconHtml } from "../icons/iconHtml";

export function CydoLogo({
  class: cls = "cydo-tool-logo",
}: {
  class?: string;
}) {
  return (
    <span
      class={cls}
      aria-hidden="true"
      dangerouslySetInnerHTML={iconHtml(cydoIcon)}
    />
  );
}
