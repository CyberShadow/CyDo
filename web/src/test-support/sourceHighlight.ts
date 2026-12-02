import { act } from "preact/test-utils";
import { actPoll } from "./preactAct";

// The rendered view can be ready while its source view is still tokenizing.
export function joinSourceHighlight(root: ParentNode): Promise<void> {
  void act(() => {
    root
      .querySelector<HTMLButtonElement>('button[title="Show source"]')!
      .click();
  });
  return actPoll({
    description: "highlighted file source",
    ready: () => root.querySelector("pre span[style*='color']") !== null,
  });
}
