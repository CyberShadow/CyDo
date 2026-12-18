// @vitest-environment jsdom
import { render } from "preact";
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { withTaskLinks } from "../test-support/taskLinks";
import { ToolCall, toolResultView } from "./ToolCall";

it("mounts the exact result tree returned by the builder", async () => {
  const call = {
    name: "Bash",
    driver: "claude",
    input: { command: "printf x" },
    result: {
      toolUseId: "bash",
      content: "output",
      toolResult: { stdout: "output", stderr: "note", durationMs: 125 },
    },
  };
  const rendered = document.createElement("div");
  const extracted = document.createElement("div");
  try {
    await act(() => {
      render(withTaskLinks(<ToolCall {...call} />), rendered);
    });
    const view = toolResultView(call, {
      semantic: null,
      localFileAccess: null,
    });
    await act(() => {
      render(withTaskLinks(view.body), extracted);
    });
    const section = rendered
      .querySelector(".tool-result-section")!
      .cloneNode(true) as HTMLElement;
    section.querySelector(".tool-result-header")!.remove();
    expect(view.hasContent).toBe(true);
    expect(extracted.innerHTML).toBe(section.innerHTML);
  } finally {
    await act(() => {
      render(null, rendered);
      render(null, extracted);
    });
  }
});
