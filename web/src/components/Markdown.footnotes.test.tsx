// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import {
  extractFragment,
  insertMarkdownSyntax,
} from "../vendor/quote-selection/markdown";
import { Markdown } from "./Markdown";

const roots = ownedRoots();

async function show(text: string) {
  const root = roots.create();
  await act(() => {
    roots.render(<Markdown text={text} enableSourceToggle={false} />, root);
  });
  return root.querySelector(".markdown")!;
}

it("renders literal footnote markers and labels in chat and replays their quote", async () => {
  const blocks = ["See [^note].", "[^note]: *Footnote text*"];
  const markdown = await show(blocks.join("\n\n"));
  const verify = (root: Element) => {
    const [reference, definition] = root.querySelectorAll("p");
    expect(reference?.textContent).toBe("See [^note].");
    expect(definition?.textContent).toBe("[^note]: Footnote text");
    expect(definition?.querySelector("em")?.textContent).toBe("Footnote text");
    expect(root.querySelector("a")).toBeNull();
  };
  verify(markdown);

  const range = document.createRange();
  range.selectNodeContents(markdown);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);
  const quoted = [...fragment.children].map((child) => child.textContent);
  expect(quoted).toEqual(blocks);
  verify(await show(quoted.join("\n\n")));
});

it("preserves a footnote marker in a partial quote", async () => {
  const markdown = await show("Before [^note] after.");
  const paragraph = markdown.querySelector("p")!;
  const range = document.createRange();
  range.setStart(paragraph.firstChild!, 7);
  range.setEnd(paragraph.lastChild!, 1);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);
  expect(fragment.textContent).toBe("[^note] ");
  expect(
    (await show(fragment.textContent)).querySelector(
      'span[data-markdown="[^note]"]',
    )?.textContent,
  ).toBe("[^note]");
});

it("keeps the label of a URL-only footnote definition", async () => {
  const markdown = await show("[^url]: https://example.org");
  expect(markdown.textContent).toBe("[^url]: https://example.org");
  expect(markdown.querySelector("a")?.getAttribute("href")).toBe(
    "https://example.org/",
  );
});
