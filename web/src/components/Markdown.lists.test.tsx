// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { Markdown } from "./Markdown";
import { MarkdownDiffPreview } from "./file-preview/MarkdownDiffPreview";

const roots = ownedRoots();

// These shapes come from marked.parse. Discard whitespace between elements
// and the diff's change wrappers while retaining paragraph and checkbox order.
function listShape(node: Node): string {
  if (node instanceof HTMLInputElement) {
    expect(node.type).toBe("checkbox");
    expect(node.disabled).toBe(true);
    return node.checked ? "[x]" : "[ ]";
  }
  if (node instanceof Text)
    return node.data.replace(/\n\s*/g, "").replaceAll("\u00a0", " ");
  const content = Array.from(node.childNodes, listShape).join("");
  if (!(node instanceof Element)) return content;
  const tag = node.tagName.toLowerCase();
  return ["ul", "ol", "li", "p"].includes(tag)
    ? `<${tag}>${content}</${tag}>`
    : content;
}

it.each([
  ["ordinary tight", "- one\n- two", "<ul><li>one</li><li>two</li></ul>"],
  [
    "ordinary loose",
    "- one\n\n- two",
    "<ul><li><p>one</p></li><li><p>two</p></li></ul>",
  ],
  [
    "task tight",
    "- [x] done\n- [ ] next",
    "<ul><li>[x] done</li><li>[ ] next</li></ul>",
  ],
  [
    "task loose",
    "- [x] done\n\n  Second paragraph\n\n- [ ] next",
    "<ul><li><p>[x] done</p><p>Second paragraph</p></li><li><p>[ ] next</p></li></ul>",
  ],
  [
    "nested loose inside tight",
    "- outer\n  1. inner\n\n  2. next\n- peer",
    "<ul><li>outer<ol><li><p>inner</p></li><li><p>next</p></li></ol></li><li>peer</li></ul>",
  ],
])(
  "matches marked's %s list structure in chat and diff",
  async (_name, source, expected) => {
    const chat = roots.create();
    const diff = roots.create();
    await act(() => {
      roots.render(<Markdown text={source} />, chat);
      roots.render(
        <MarkdownDiffPreview
          oldText=""
          newText={source}
          sourceText=""
          defaultSource={false}
        />,
        diff,
      );
    });

    expect(listShape(chat.querySelector(".markdown")!)).toBe(expected);
    expect(listShape(diff.querySelector(".markdown-diff")!)).toBe(expected);
  },
);
