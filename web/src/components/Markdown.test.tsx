// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { Markdown } from "./Markdown";

const roots = ownedRoots();

function show(root: HTMLDivElement, text: string) {
  return act(() => {
    roots.render(<Markdown text={text} enableSourceToggle={false} />, root);
  });
}

it.each([
  ["heading between paragraphs", "First.\r\n\r\n## Checks\r\n\r\nLast."],
  [
    "fence and soft break",
    "~~~ts info\r\nconst a = 1;\r\n~~~\r\n\r\nFirst\r\nsecond.",
  ],
  ["list", "- First\r\n  - Nested\r\n- Last"],
  ["table", "| A | B |\r\n| --- | --- |\r\n| 1 | 2 |"],
  ["lone CR", "First\r\r## Checks\r\rLast."],
  ["mixed endings", "First\r\nsecond\n\n## Checks\r\rLast."],
])(
  "renders %s identically after normalizing line endings",
  async (_name, text) => {
    const original = roots.create();
    const normalized = roots.create();
    await show(original, text);
    await show(normalized, text.replace(/\r\n?/g, "\n"));

    expect(original.innerHTML).toBe(normalized.innerHTML);
  },
);

it("preserves the rendered paragraph when CRLF arrives in separate chunks", async () => {
  const streamed = roots.create();
  const normalized = roots.create();
  await show(streamed, "a\r");
  const paragraph = streamed.querySelector("p")!;

  await show(streamed, "a\r\nb");
  await show(normalized, "a\nb");

  expect(streamed.innerHTML).toBe(normalized.innerHTML);
  expect(streamed.querySelector("p")).toBe(paragraph);
});
