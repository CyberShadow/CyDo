/** @vitest-environment jsdom */

import { h, render } from "preact";
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { actPoll } from "../test-support/preactAct";
import { MdastRenderer } from "./MdastRenderer";

it("leaves nothing on the page when real Mermaid rejects a diagram", async () => {
  const root = document.createElement("div");
  document.body.appendChild(root);
  try {
    void act(() => {
      render(
        h(MdastRenderer, {
          blockRanges: new Map(),
          rawHtml: false,
          source: "",
          ast: {
            type: "root",
            children: [
              { type: "code", lang: "mermaid", value: "graph TD; A--" },
            ],
          },
        }),
        root,
      );
    });

    await actPoll({
      description: "Mermaid error message",
      ready: () => root.querySelector(".mermaid-error-msg") !== null,
    });
    expect(root.querySelector(".mermaid-error-msg")?.textContent).toContain(
      "Parse error",
    );
    expect([...document.body.children]).toEqual([root]);
  } finally {
    await act(() => {
      render(null, root);
    });
    root.remove();
  }
});
