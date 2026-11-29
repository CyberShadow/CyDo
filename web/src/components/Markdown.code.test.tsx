// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { afterEach, expect, it, vi } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { Markdown } from "./Markdown";

const roots = ownedRoots();
afterEach(() => vi.unstubAllGlobals());

it.each(["", "\n"])(
  "renders and copies exact chat fence text with trailing blank %j",
  async (blank) => {
    const root = roots.create();
    const text = "```\n  const alpha = 2;\n" + blank + "```";
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText } });
    await act(() => {
      roots.render(<Markdown text={text} enableSourceToggle={false} />, root);
    });

    const code = root.querySelector("pre code")!;
    expect(code.textContent).toBe("  const alpha = 2;\n");
    const copy = root.querySelector<HTMLButtonElement>(
      'button[title="Copy to clipboard"]',
    )!;
    await act(() => {
      copy.click();
    });
    expect(writeText).toHaveBeenCalledExactlyOnceWith(code.textContent);
  },
);
