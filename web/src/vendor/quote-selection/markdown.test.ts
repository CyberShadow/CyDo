// @vitest-environment jsdom
import { afterEach, expect, it } from "vitest";
import { mockMultiRangeSelection } from "../../test-support/multiRangeSelection";
import { MarkdownQuote, rangeToMarkdown, selectionToMarkdown } from "./index";
import { extractFragment, insertMarkdownSyntax } from "./markdown";

function mount(html: string) {
  const root = document.createElement("div");
  root.innerHTML = html;
  document.body.append(root);
  return root;
}

afterEach(() => {
  window.getSelection()!.removeAllRanges();
  document.body.replaceChildren();
});

function contents(element: Node) {
  const range = document.createRange();
  range.selectNodeContents(element);
  return range;
}

function convert(range: Range) {
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);
  return fragment;
}

it("replaces a fully selected code block with its exact source and excludes Copy", () => {
  const source = "~~~ts x\nconst a;\n~~~";
  const root = mount(
    "<div><button>Copy</button><pre><code>const a;</code></pre></div>",
  );
  root.firstElementChild!.setAttribute("data-markdown", source);

  const fragment = convert(contents(root));
  expect(fragment.childNodes).toHaveLength(1);
  const replacement = fragment.querySelector<HTMLElement>("p > span")!;
  expect(replacement.style.whiteSpace).toBe("pre-wrap");
  expect(replacement.textContent).toBe(source);
});

it("uses the outer source when a fully selected block contains an annotated widget", () => {
  const root = mount(
    '<p data-markdown="Original paragraph"><span data-markdown="Widget source">Rendered widget</span></p>',
  );
  expect(convert(contents(root)).textContent).toBe("Original paragraph");
});

it("converts a whole widget and surrounding emphasis in a partial paragraph", () => {
  const root = mount(
    '<p data-markdown="Original paragraph">Skip keep <span data-markdown="[42](/task/42)">chip text</span> <strong>this</strong> too.</p>',
  );
  const paragraph = root.querySelector("p")!;
  const range = contents(paragraph);
  range.setStart(paragraph.firstChild!, 5);
  range.setEndBefore(paragraph.lastChild!);

  expect(convert(range).textContent).toBe("keep [42](/task/42) **this**");
});

it("removes a fully selected element with an empty annotation", () => {
  const root = mount('Before<figure data-markdown="">Preview</figure>After');
  expect(convert(contents(root)).textContent).toBe("BeforeAfter");
});

it("includes a whole block selected at text boundaries without changing the live range", () => {
  const root = mount('<p data-markdown="*first* last"><em>first</em> last</p>');
  const start = root.querySelector("em")!.firstChild as Text;
  const end = root.querySelector("p")!.lastChild as Text;
  const range = document.createRange();
  range.setStart(start, 0);
  range.setEnd(end, end.length);
  const selection = window.getSelection()!;
  selection.addRange(range);

  expect(convert(selection.getRangeAt(0)).textContent).toBe("*first* last");
  const live = selection.getRangeAt(0);
  expect(live.startContainer).toBe(start);
  expect(live.startOffset).toBe(0);
  expect(live.endContainer).toBe(end);
  expect(live.endOffset).toBe(end.length);
});

it("falls back for a partially cloned block at either boundary", () => {
  const root = mount(
    '<p data-markdown="First secret">Skip <em>first</em>.</p><p data-markdown="Last secret"><em>last</em> skip.</p>',
  );
  const range = document.createRange();
  range.setStart(root.firstElementChild!.firstChild!, 5);
  range.setEnd(root.lastElementChild!.lastChild!, 0);

  const fragment = convert(range);
  expect(Array.from(fragment.children, (child) => child.textContent)).toEqual([
    "_first_.",
    "_last_",
  ]);
});

it("keeps source and legacy code conversion in document order", () => {
  const root = mount(
    '<h1 data-markdown="Title&#10;=====">Title</h1><pre><code>Tool output</code></pre>',
  );
  const fragment = convert(contents(root));
  expect(Array.from(fragment.children, (child) => child.textContent)).toEqual([
    "Title\n=====",
    "```\nTool output\n```\n\n",
  ]);
});

it("accepts a selection starting in an SVG label", () => {
  const root = mount("<svg><text>Diagram label</text></svg>");
  const range = contents(root.querySelector("text")!);
  range.setStart(root.querySelector("text")!.firstChild!, 8);

  expect(() => convert(range)).not.toThrow();
});

it("prefixes each line of a fully selected source block", () => {
  const root = mount('<p data-markdown="line1&#10;line2">Rendered text</p>');
  window.getSelection()!.addRange(contents(root));

  expect(new MarkdownQuote().quotedText).toBe("> line1\n> line2\n\n");
});

it("preserves inline source whitespace through legacy paragraph conversion", () => {
  const source = "[log](<./a  b.txt>\n  'Run output')";
  const root = mount(
    '<p data-markdown="Original paragraph">Before <span>log</span> after.</p><p>Next.</p>',
  );
  root.querySelector("span")!.setAttribute("data-markdown", source);
  const range = contents(root);
  range.setStart(root.firstElementChild!.firstChild!, 2);

  const fragment = convert(range);
  const replacement = fragment.querySelector("span")!;
  expect(replacement.style.whiteSpace).toBe("pre-wrap");
  expect(replacement.textContent).toBe(source);
  expect(fragment.firstElementChild!.textContent).toBe(`fore ${source} after.`);
});

it.each([0, 9])(
  "preserves literal placeholder-like text for index %s",
  (index) => {
    const widget = "[42](/task/42)";
    const root = mount(
      `<p data-markdown="whole">Before \uE000<br>\uE000:${index}: ` +
        `<span data-markdown="${widget}">Task 42</span> after.</p><p>Next.</p>`,
    );
    const range = document.createRange();
    range.setStart(root.firstElementChild!.firstChild!, 2);
    range.setEnd(root.lastElementChild!.firstChild!, 4);
    const fragment = convert(range);

    expect(fragment.firstElementChild!.textContent).toBe(
      `fore \uE000\uE000:${index}: ${widget} after.`,
    );
  },
);

it("skips private code points used in text or attributes", () => {
  const source = "[\uE000](/task/1)";
  const root = mount(
    `<p data-markdown="q">A\uE001 <span data-markdown="${source}">x</span> <a href="/\uE002">l</a></p><p>Next</p>`,
  );
  const range = contents(root);
  range.setStart(root.firstElementChild!.firstChild!, 1);
  range.setEnd(root.lastElementChild!.firstChild!, 0);

  expect(convert(range).firstElementChild!.textContent).toBe(
    `\uE001 ${source} [l](/\uE002)`,
  );
});

const titledSource = '[file](./file "x\ny")';
const titledWidget = `Skip <span data-markdown='${titledSource}'>file</span> after.`;

it("prefixes continuation lines of a multiline source in a partial blockquote", () => {
  const root = mount(
    `<blockquote data-markdown="q"><p>${titledWidget}</p></blockquote><p>Next</p>`,
  );
  const range = contents(root);
  range.setStart(root.querySelector("blockquote p")!.firstChild!, 5);
  range.setEnd(root.lastElementChild!.firstChild!, 0);

  expect(convert(range).textContent).toBe(
    '> [file](./file "x\n> y") after.\n\n',
  );
});

it("indents continuation lines of a multiline source in a partial list item", () => {
  const root = mount(
    `<ul data-markdown="q"><li>${titledWidget}</li><li>Next</li></ul>`,
  );
  const range = contents(root);
  range.setStart(root.querySelector("li")!.firstChild!, 5);
  range.setEnd(root.querySelector("li:last-child")!.firstChild!, 4);

  expect(convert(range).textContent).toBe(
    '* [file](./file "x\n  y") after.* Next',
  );
});

it("keeps a multiline source exact when the selection lies in one paragraph", () => {
  const root = mount(`<p data-markdown="q">${titledWidget}</p>`);
  const paragraph = root.firstElementChild!;
  const range = contents(paragraph);
  range.setStart(paragraph.firstChild!, 5);
  range.setEnd(paragraph.lastChild!, 4);

  const fragment = convert(range);
  const span = fragment.querySelector("span")!;
  expect(span.style.whiteSpace).toBe("pre-wrap");
  expect(span.textContent).toBe(titledSource);
  expect(fragment.textContent).toBe(titledSource + " aft");
});

it("allocates supplementary markers when every BMP private code point is occupied", () => {
  const bmp = Array.from({ length: 0x1900 }, (_, i) =>
    String.fromCodePoint(0xe000 + i),
  ).join("");
  const source = "two  spaces\nsecond line";
  const root = mount(`<p>${bmp}</p><p>Rendered source</p>`);
  root.lastElementChild!.setAttribute("data-markdown", source);
  const fragment = convert(contents(root));

  expect(fragment.firstElementChild!.textContent).toBe(bmp);
  expect(fragment.lastElementChild!.textContent).toBe(source);
});

it("returns unquoted Markdown while preserving a backward selection", () => {
  const root = mount(
    '<p data-markdown="*first*&#10;last"><em>first</em> last</p>',
  );
  const start = root.querySelector("em")!.firstChild!;
  const end = root.querySelector("p")!.lastChild!;
  const selection = window.getSelection()!;
  selection.setBaseAndExtent(end, 5, start, 0);

  expect(rangeToMarkdown(selection.getRangeAt(0))).toBe("*first*\nlast");
  expect(selection.rangeCount).toBe(1);
  expect(selection.anchorNode).toBe(end);
  expect(selection.anchorOffset).toBe(5);
  expect(selection.focusNode).toBe(start);
  expect(selection.focusOffset).toBe(0);
});

it.each(["first", "last"] as const)(
  "restores all ranges when the %s range in document order is backward",
  (activePosition) => {
    const root = mount("<p>First range</p><p>Unselected</p><p>Last range</p>");
    const first = contents(root.firstElementChild!.firstChild!);
    const last = contents(root.lastElementChild!.firstChild!);
    const [active, inactive] =
      activePosition === "first" ? [first, last] : [last, first];
    const multi = mockMultiRangeSelection();
    const { selection } = multi;
    try {
      const { startContainer, endContainer, endOffset } = active;
      active.setStart(startContainer, 1);
      selection.addRange(inactive);
      const anchor = active.cloneRange();
      anchor.collapse(false);
      selection.addRange(anchor);
      selection.extend(startContainer, 1);

      rangeToMarkdown(selection.getRangeAt(0));

      expect(selection.rangeCount).toBe(2);
      const restored = [selection.getRangeAt(0), selection.getRangeAt(1)].sort(
        (a, b) => a.compareBoundaryPoints(Range.START_TO_START, b),
      );
      for (const [index, original] of [first, last].entries()) {
        expect(restored[index]!.startContainer).toBe(original.startContainer);
        expect(restored[index]!.startOffset).toBe(original.startOffset);
        expect(restored[index]!.endContainer).toBe(original.endContainer);
        expect(restored[index]!.endOffset).toBe(original.endOffset);
      }
      expect(selection.anchorNode).toBe(endContainer);
      expect(selection.anchorOffset).toBe(endOffset);
      expect(selection.focusNode).toBe(startContainer);
      expect(selection.focusOffset).toBe(1);
      expect(selection.direction).toBe("backward");
    } finally {
      multi.restore();
    }
  },
);

it.each(["backward", "none"] as const)(
  "restores all ranges and active endpoints for a %s multi-range selection",
  (direction) => {
    const root = mount("<p>First range</p><p>Last range</p>");
    const first = contents(root.firstElementChild!.firstChild!);
    const last = contents(root.lastElementChild!.firstChild!);
    const multi = mockMultiRangeSelection();
    const { selection } = multi;
    try {
      if (direction === "backward") {
        selection.setBaseAndExtent(
          first.endContainer,
          first.endOffset,
          first.startContainer,
          first.startOffset,
        );
        last.setStart(last.startContainer, 3);
        last.collapse(true);
      } else {
        selection.addRange(first);
      }
      selection.addRange(last);
      if (direction === "none") multi.markDirectionless();
      expect(selection.direction).toBe(direction);
      const expectedActive = last.cloneRange();
      const expected = [first.cloneRange(), expectedActive];

      rangeToMarkdown(first);

      expect(selection.rangeCount).toBe(2);
      const restored = [selection.getRangeAt(0), selection.getRangeAt(1)].sort(
        (a, b) => a.compareBoundaryPoints(Range.START_TO_START, b),
      );
      for (const [index, original] of expected.entries()) {
        expect(
          restored[index]!.compareBoundaryPoints(
            Range.START_TO_START,
            original,
          ),
        ).toBe(0);
        expect(
          restored[index]!.compareBoundaryPoints(Range.END_TO_END, original),
        ).toBe(0);
      }
      expect(selection.anchorNode).toBe(expectedActive.startContainer);
      expect(selection.anchorOffset).toBe(expectedActive.startOffset);
      expect(selection.focusNode).toBe(expectedActive.endContainer);
      expect(selection.focusOffset).toBe(expectedActive.endOffset);
      if (direction === "backward") {
        expect(selection.direction).toBe("backward");
      }
    } finally {
      multi.restore();
    }
  },
);

it("joins all selected ranges in document order before prefixing the quote", () => {
  const root = mount(
    '<p data-markdown="*First*">First</p><p>Unselected</p><p data-markdown="**Last**">Last</p>',
  );
  const multi = mockMultiRangeSelection();
  try {
    multi.selection.addRange(contents(root.lastElementChild!));
    multi.selection.addRange(contents(root.firstElementChild!));

    expect(new MarkdownQuote().quotedText).toBe(
      "> *First*\n> \n> **Last**\n\n",
    );
  } finally {
    multi.restore();
  }
});

it("omits collapsed Firefox ranges from selection markdown and quotes", () => {
  const text = mount("abcdef").firstChild!;
  const multi = mockMultiRangeSelection();
  try {
    for (const [start, end] of [
      [0, 0],
      [0, 1],
      [1, 1],
    ] as const) {
      const range = document.createRange();
      range.setStart(text, start);
      range.setEnd(text, end);
      multi.selection.addRange(range);
    }

    expect(selectionToMarkdown(window.getSelection()!)).toBe("a");
    expect(new MarkdownQuote().quotedText).toBe("> a\n\n");
  } finally {
    multi.restore();
  }
});

it("quotes marked inline HTML before converting its enclosing link", () => {
  const root = mount(
    '<a href="https://x"><kbd data-markdown-html title="a&quot;b">K</kbd></a>',
  );
  expect(convert(contents(root)).textContent).toBe(
    '[<kbd title="a&quot;b">K</kbd>](https://x)',
  );
});

it("flattens unmarked inline HTML", () => {
  const root = mount("<kbd>K</kbd>");
  expect(convert(contents(root)).textContent).toBe("K");
});

it("uses the code filter for marked inline code", () => {
  const root = mount("<code data-markdown-html>K</code>");
  expect(convert(contents(root)).textContent).toBe("`K`");
});
