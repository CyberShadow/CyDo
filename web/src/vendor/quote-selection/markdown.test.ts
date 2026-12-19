// @vitest-environment jsdom
import { afterEach, expect, it } from "vitest";
import { mockMultiRangeSelection } from "../../test-support/multiRangeSelection";
import {
  MarkdownQuote,
  rangeToMarkdown,
  selectionToLines,
  selectionToMarkdown,
} from "./index";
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

it("quotes a selection inside a verbatim list-item region", () => {
  const root = mount(
    '<ul><li>See <a>x</a><div style="white-space:pre-wrap">  a *b*\n+ c_d_</div></li></ul>',
  );
  const selection = window.getSelection()!;
  selection.addRange(contents(root.querySelector("li > div")!.firstChild!));

  expect(new MarkdownQuote().quotedText).toBe(">   a *b*\n> + c_d_\n\n");
  expect(selectionToMarkdown(selection)).toBe("  a *b*\n+ c_d_");
});

it("keeps list prose and following verbatim lines in separate quote pieces", () => {
  const root = mount(
    '<ul><li>See <a href="/x">x</a><div style="white-space:pre-wrap">  a *b*\n+ c_d_</div></li></ul>',
  );
  const item = root.querySelector("li")!;
  const range = contents(item);
  range.setStart(item.firstChild!, 0);
  range.setEndAfter(item.lastElementChild!);
  const selection = window.getSelection()!;
  selection.addRange(range);

  expect(selectionToLines(selection)).toEqual([
    { text: "* See [x](/x)", quoted: true },
    { text: "", quoted: true },
    { text: "  a *b*", quoted: true },
    { text: "+ c_d_", quoted: true },
  ]);
  expect(new MarkdownQuote().quotedText).toBe(
    "> * See [x](/x)\n> \n>   a *b*\n> + c_d_\n\n",
  );
});

it("drops the list prefix on a verbatim region before the next item", () => {
  // jsdom's Selection.toString() does not insert breaks between block elements.
  const root = mount(
    '<ul><li>Skip <div style="white-space:pre-wrap">  a *b*\n+ c_d_</div></li>\n<li>Second <strong>item</strong></li></ul>',
  );
  const range = contents(root.querySelector("ul")!);
  range.setStart(root.querySelector("li > div")!.firstChild!, 0);
  window.getSelection()!.addRange(range);

  expect(new MarkdownQuote().quotedText).toBe(
    ">   a *b*\n> + c_d_\n> \n> * Second **item**\n\n",
  );
});

const partialCodeBlock =
  '<pre style="white-space:pre"><code>const a = 1;\n  const *b* = 2;\nlast</code></pre>';

const selectionDirections = ["forward", "backward"] as const;

function selectEndpoints(
  start: Node,
  startOffset: number,
  end: Node,
  endOffset: number,
  direction: (typeof selectionDirections)[number] = "forward",
) {
  const selection = window.getSelection()!;
  if (direction === "backward")
    selection.setBaseAndExtent(end, endOffset, start, startOffset);
  else selection.setBaseAndExtent(start, startOffset, end, endOffset);
  return selection;
}

it.each(selectionDirections)(
  "keeps inner and outer siblings after a partial nested code block (%s)",
  (direction) => {
    const root = mount(
      `<ul><li>Outer A<ul><li>Inner 1${partialCodeBlock}</li><li>Inner 2</li></ul></li>\n<li id="end">Outer B end</li></ul>`,
    );
    const selection = selectEndpoints(
      root.querySelector("code")!.firstChild!,
      6,
      root.querySelector("#end")!.firstChild!,
      7,
      direction,
    );

    expect
      .soft(selectionToMarkdown(selection))
      .toBe("a = 1;\n  const *b* = 2;\nlast\n\n  * Inner 2\n* Outer B");
    expect(new MarkdownQuote().quotedText).toBe(
      "> a = 1;\n>   const *b* = 2;\n> last\n> \n>   * Inner 2\n> * Outer B\n\n",
    );
  },
);

it.each(selectionDirections)(
  "keeps outer items before a partial code block at the start of a nested item (%s)",
  (direction) => {
    const root = mount(
      `<ul><li>Prev item</li>\n<li>Outer A<ul><li>${partialCodeBlock}</li></ul></li></ul>`,
    );
    const selection = selectEndpoints(
      root.querySelector("li")!.firstChild!,
      2,
      root.querySelector("code")!.firstChild!,
      5,
      direction,
    );

    expect
      .soft(selectionToMarkdown(selection))
      .toBe("* ev item\n* Outer A\n\nconst");
    expect(new MarkdownQuote().quotedText).toBe(
      "> * ev item\n> * Outer A\n> \n> const\n\n",
    );
  },
);

it.each(selectionDirections)(
  "keeps list prose before a partial code block in a nested blockquote (%s)",
  (direction) => {
    const root = mount(
      `<ul><li>Prose<blockquote>${partialCodeBlock}</blockquote></li></ul>`,
    );
    const selection = selectEndpoints(
      root.querySelector("li")!.firstChild!,
      0,
      root.querySelector("code")!.firstChild!,
      5,
      direction,
    );

    expect.soft(selectionToMarkdown(selection)).toBe("* Prose\n\nconst");
    expect(new MarkdownQuote().quotedText).toBe("> * Prose\n> \n> const\n\n");
  },
);

it("uses one separator for adjacent verbatim regions with intervening blockquote whitespace", () => {
  const root = mount(
    `<blockquote>${partialCodeBlock}\n  <pre style="white-space:pre">second</pre></blockquote><p>Tail end</p>`,
  );
  const selection = selectEndpoints(
    root.querySelector("code")!.firstChild!,
    6,
    root.querySelector("p")!.firstChild!,
    4,
  );

  expect
    .soft(selectionToMarkdown(selection))
    .toBe("a = 1;\n  const *b* = 2;\nlast\n\nsecond\n\nTail");
  expect(new MarkdownQuote().quotedText).toBe(
    "> a = 1;\n>   const *b* = 2;\n> last\n> \n> second\n> \n> Tail\n\n",
  );
});

it("keeps an authored empty blockquote between partial verbatim regions", () => {
  const root = mount(
    `<blockquote>${partialCodeBlock}<blockquote data-markdown=">"></blockquote>${partialCodeBlock}</blockquote>`,
  );
  const [first, second] = root.querySelectorAll("code");
  const selection = selectEndpoints(
    first!.firstChild!,
    6,
    second!.firstChild!,
    5,
  );

  expect
    .soft(selectionToMarkdown(selection))
    .toBe("a = 1;\n  const *b* = 2;\nlast\n\n>\n\nconst");
  expect(new MarkdownQuote().quotedText).toBe(
    "> a = 1;\n>   const *b* = 2;\n> last\n> \n> >\n> \n> const\n\n",
  );
});

it.each([
  [
    1,
    "Intro\n1. alpha\n2. bravo\n\ncode\n\n   then\n3. charlie\n4. delta",
    "> Intro\n> 1. alpha\n> 2. bravo\n> \n> code\n> \n>    then\n> 3. charlie\n> 4. delta\n\n",
  ],
  [
    9,
    "Intro\n9. alpha\n10. bravo\n\ncode\n\n    then\n11. charlie\n12. delta",
    "> Intro\n> 9. alpha\n> 10. bravo\n> \n> code\n> \n>     then\n> 11. charlie\n> 12. delta\n\n",
  ],
])(
  "keeps ordered list numbers across a verbatim region with start=%i",
  (start, copy, reply) => {
    const root = mount(
      `<p>Intro</p>\n<ol start="${start}"><li>alpha</li>\n<li>bravo<pre style="white-space:pre">code</pre>then</li>\n<li>charlie</li>\n<li id="end">delta end</li></ol>`,
    );
    const selection = selectEndpoints(
      root.querySelector("p")!.firstChild!,
      0,
      root.querySelector("#end")!.firstChild!,
      5,
    );

    expect.soft(selectionToMarkdown(selection)).toBe(copy);
    expect(new MarkdownQuote().quotedText).toBe(reply);
  },
);

it("keeps ordered numbers after a region when starting in the second item", () => {
  const root = mount(
    '<ol><li>alpha</li>\n<li id="start">bravo</li>\n<li>charlie<pre style="white-space:pre">code</pre></li>\n<li>delta</li></ol>\n<p>Tail end</p>',
  );
  const selection = selectEndpoints(
    root.querySelector("#start")!.firstChild!,
    1,
    root.querySelector("p")!.firstChild!,
    4,
  );

  expect
    .soft(selectionToMarkdown(selection))
    .toBe("2\\. ravo\n3\\. charlie\n\ncode\n\n4\\. delta\nTail");
  expect(new MarkdownQuote().quotedText).toBe(
    "> 2\\. ravo\n> 3\\. charlie\n> \n> code\n> \n> 4\\. delta\n> Tail\n\n",
  );
});

it("keeps numbers 10 and 11 when a selection starts inside item 9's code and ends after the list", () => {
  const root = mount(
    '<ol start="9"><li><pre style="white-space:pre-wrap">BoundaryEnd</pre>TailAfterBoundary.</li>\n<li>NumberTen.</li>\n<li>NumberEleven.</li></ol>\n<p>PlainAfterList.</p>',
  );
  const tail = root.querySelector("p")!.firstChild as Text;
  const selection = selectEndpoints(
    root.querySelector("pre")!.firstChild!,
    2,
    tail,
    tail.length,
  );

  expect
    .soft(selectionToMarkdown(selection))
    .toBe(
      "undaryEnd\n\n    TailAfterBoundary.\n10\\. NumberTen.\n11\\. NumberEleven.\nPlainAfterList.",
    );
  expect(new MarkdownQuote().quotedText).toBe(
    "> undaryEnd\n> \n>     TailAfterBoundary.\n> 10\\. NumberTen.\n> 11\\. NumberEleven.\n> PlainAfterList.\n\n",
  );
});

it("uses asterisk bullets when the ordered list is the selection's common ancestor", () => {
  const root = mount(
    '<ol start="9"><li>alpha</li>\n<li>bravo<pre style="white-space:pre">code</pre>then</li>\n<li>charlie</li>\n<li id="end">delta end</li></ol>',
  );
  const selection = selectEndpoints(
    root.querySelector("li")!.firstChild!,
    1,
    root.querySelector("#end")!.firstChild!,
    5,
  );

  expect
    .soft(selectionToMarkdown(selection))
    .toBe("* lpha\n* bravo\n\ncode\n\n  then\n* charlie\n* delta");
  expect(new MarkdownQuote().quotedText).toBe(
    "> * lpha\n> * bravo\n> \n> code\n> \n>   then\n> * charlie\n> * delta\n\n",
  );
});

it("keeps the list continuation indent for prose between two verbatim regions", () => {
  const root = mount(
    '<ul><li><span>xx </span><pre style="white-space:pre">one\n  1</pre>mid<pre style="white-space:pre">two\n  2</pre><span>yy</span></li></ul>',
  );
  const [first, last] = root.querySelectorAll("span");
  const selection = selectEndpoints(
    first!.firstChild!,
    1,
    last!.firstChild!,
    1,
  );

  expect
    .soft(selectionToMarkdown(selection))
    .toBe("* x\n\none\n  1\n\n  mid\n\ntwo\n  2\n\n  y");
  expect(new MarkdownQuote().quotedText).toBe(
    "> * x\n> \n> one\n>   1\n> \n>   mid\n> \n> two\n>   2\n> \n>   y\n\n",
  );
});

it("appends the reference definition after a selection ending in a verbatim region", () => {
  const root = mount(
    `<p>First <a href="/x" data-markdown="[x][ref]" data-markdown-definition='["ref","[ref]: /x"]'>x</a></p>${partialCodeBlock}`,
  );
  const selection = selectEndpoints(
    root.querySelector("p")!.firstChild!,
    0,
    root.querySelector("code")!.firstChild!,
    5,
  );

  expect
    .soft(selectionToMarkdown(selection))
    .toBe("First [x][ref]\n\nconst\n\n[ref]: /x");
  expect(new MarkdownQuote().quotedText).toBe(
    "> First [x][ref]\n> \n> const\n> \n> [ref]: /x\n\n",
  );
});

it("converts prose emphasis, inline code and literal punctuation to Markdown", () => {
  const root = mount("<p>Use <em>x</em>, <code>code</code> and *.</p>");
  expect(rangeToMarkdown(contents(root))).toBe("Use _x_, `code` and \\*.");
});

it("converts normal-whitespace Markdown after verbatim text in a pre-wrap wrapper", () => {
  const root = mount(
    '<div style="white-space:pre-wrap"><div id="source" style="white-space:pre-wrap">Source *text*</div><div style="white-space:normal"><p data-markdown="**first**"><strong>first</strong></p>\n\n<p data-markdown="*second*"><em>second</em></p>\n\n<p data-markdown="_ending_"><em>ending</em></p></div></div>',
  );
  const selection = selectEndpoints(
    root.querySelector("#source")!.firstChild!,
    0,
    root.querySelector("p:last-child em")!.firstChild!,
    3,
  );

  expect
    .soft(selectionToMarkdown(selection))
    .toBe("Source *text*\n\n**first**\n\n*second*\n\n_end_");
  expect(new MarkdownQuote().quotedText).toBe(
    "> Source *text*\n> \n> **first**\n> \n> *second*\n> \n> _end_\n\n",
  );
});

it("escapes punctuation in a partial selection of pre-wrap inline code", () => {
  const root = mount(
    '<p><code style="display:inline;white-space:pre-wrap">a*b*c</code></p>',
  );
  const text = root.querySelector("code")!.firstChild!;
  const range = document.createRange();
  range.setStart(text, 1);
  range.setEnd(text, 4);

  expect(rangeToMarkdown(range)).toBe("\\*b\\*");
});

it("trims leading spaces from fully selected annotated prose", () => {
  const root = mount(
    '<p data-markdown="  Indented **intro**.">Indented <strong>intro</strong>.</p>',
  );

  expect(rangeToMarkdown(contents(root))).toBe("Indented **intro**.");
});

it("separates adjacent verbatim regions in a partial blockquote with one quoted blank line", () => {
  const root = mount(
    '<blockquote><div style="white-space:pre-wrap">Skip first</div><div style="white-space:pre-wrap">second</div></blockquote><p>Tail skip</p>',
  );
  const range = contents(root);
  range.setStart(root.querySelector("blockquote > div")!.firstChild!, 5);
  range.setEnd(root.querySelector("p")!.firstChild!, 4);
  window.getSelection()!.addRange(range);

  expect(new MarkdownQuote().quotedText).toBe(
    "> first\n> \n> second\n> \n> Tail\n\n",
  );
});

it("separates adjacent verbatim regions in one list item and indents following prose", () => {
  const root = mount(
    '<ul><li>Intro <div style="white-space:pre-wrap">first</div><div style="white-space:pre-wrap">second</div>Tail <em>prose</em></li></ul>',
  );
  window.getSelection()!.addRange(contents(root));

  expect(new MarkdownQuote().quotedText).toBe(
    "> * Intro\n> \n> first\n> \n> second\n> \n>   Tail _prose_\n\n",
  );
});

it("uses the source of a fully selected block containing a verbatim region", () => {
  const root = mount(
    '<div data-markdown="**Original source**"><pre style="white-space:pre">Rendered *text*</pre></div>',
  );
  expect(rangeToMarkdown(contents(root))).toBe("**Original source**");
});

it("quotes a partial code block after prose without adding fences", () => {
  const root = mount(
    '<p>Before <em>code</em></p><pre style="white-space:pre"><code>  a *b*\n+ c_d_ tail</code></pre>',
  );
  const range = contents(root);
  const code = root.querySelector("code")!.firstChild as Text;
  range.setEnd(code, code.length - " tail".length);
  window.getSelection()!.addRange(range);

  expect(new MarkdownQuote().quotedText).toBe(
    "> Before _code_\n> \n>   a *b*\n> + c_d_\n\n",
  );
});

it("separates prose and verbatim ranges with one quoted blank line", () => {
  const root = mount(
    '<p data-markdown="*First*">First</p><p>Unselected</p><div style="white-space:pre-wrap">  a *b*\n+ c_d_</div>',
  );
  const multi = mockMultiRangeSelection();
  try {
    multi.selection.addRange(contents(root.lastElementChild!.firstChild!));
    multi.selection.addRange(contents(root.firstElementChild!));

    expect(new MarkdownQuote().quotedText).toBe(
      "> *First*\n> \n>   a *b*\n> + c_d_\n\n",
    );
  } finally {
    multi.restore();
  }
});

it("quotes prose ending at the start of a code block", () => {
  const root = mount(
    '<p>Before <em>code</em></p><pre style="white-space:pre">const a;</pre>',
  );
  const range = contents(root);
  range.setEnd(root.querySelector("pre")!.firstChild!, 0);
  const selection = window.getSelection()!;
  selection.addRange(range);

  expect(new MarkdownQuote().quotedText).toBe("> Before _code_\n\n");
  expect(selectionToMarkdown(selection)).toBe("Before _code_");
});

it("quotes prose starting at the end of a code block", () => {
  const root = mount(
    '<pre style="white-space:pre">const a;</pre><p>After <em>code</em></p>',
  );
  const code = root.querySelector("pre")!.firstChild as Text;
  const range = contents(root);
  range.setStart(code, code.length);
  const selection = window.getSelection()!;
  selection.addRange(range);

  expect(new MarkdownQuote().quotedText).toBe("> After _code_\n\n");
  expect(selectionToMarkdown(selection)).toBe("After _code_");
});

it("quotes the same list-item prose when the selection touches the end of code", () => {
  const root = mount(
    '<ol start="9"><li style="white-space:normal"><pre style="white-space:pre-wrap">BoundaryEnd</pre>TailAfterBoundary.</li></ol>',
  );
  const code = root.querySelector("pre")!.firstChild as Text;
  const prose = root.querySelector("li")!.lastChild!;
  const selection = selectEndpoints(prose, 0, prose, 9);

  const proseCopy = selectionToMarkdown(selection);
  const proseReply = new MarkdownQuote().quotedText;

  selectEndpoints(code, code.length, prose, 9);

  expect.soft(selectionToMarkdown(selection)).toBe(proseCopy);
  expect(new MarkdownQuote().quotedText).toBe(proseReply);
});

it("omits a list marker when the selection only touches a code boundary", () => {
  const root = mount(
    '<ol start="9"><li><pre style="white-space:pre-wrap">BoundaryEnd</pre><p>TailAfterBoundary.</p></li></ol>',
  );
  const code = root.querySelector("pre")!.firstChild as Text;
  const prose = root.querySelector("p")!.firstChild!;
  const selection = selectEndpoints(code, code.length, prose, 0);

  expect(selectionToMarkdown(selection)).toBe("");
  expect(new MarkdownQuote().quotedText).toBe("\n\n");
});

const codePreShell =
  '<div class="code-pre-wrap" data-markdown="code"><pre style="white-space:pre"><code>code</code></pre></div>';

it.each(selectionDirections)(
  "omits a wrapped code-only list item at the end of the selection (%s)",
  (direction) => {
    const root = mount(
      `<ul><li>LeftProse.</li>\n<li>${codePreShell}</li></ul>`,
    );
    const selection = selectEndpoints(
      root.querySelector("li")!.firstChild!,
      1,
      root.querySelector("code")!.firstChild!,
      0,
      direction,
    );

    expect.soft(selectionToMarkdown(selection)).toBe("* eftProse.");
    expect(new MarkdownQuote().quotedText).toBe("> * eftProse.\n\n");
  },
);

it.each(selectionDirections)(
  "omits a wrapped code-only ordered item before prose and a later code region (%s)",
  (direction) => {
    const root = mount(
      `<ol start="9"><li>${codePreShell}</li>\n<li>After prose</li></ol>\n${partialCodeBlock}`,
    );
    const [empty, later] = root.querySelectorAll("code");
    const selection = selectEndpoints(
      empty!.firstChild!,
      4,
      later!.firstChild!,
      5,
      direction,
    );

    expect
      .soft(selectionToMarkdown(selection))
      .toBe("10\\. After prose\n\nconst");
    expect(new MarkdownQuote().quotedText).toBe(
      "> 10\\. After prose\n> \n> const\n\n",
    );
  },
);

it.each(selectionDirections)(
  "omits a code-only blockquote at the end of the selection (%s)",
  (direction) => {
    const root = mount(
      `<p>BeforeQuote.</p>\n<blockquote data-markdown=">">${codePreShell}</blockquote>`,
    );
    const selection = selectEndpoints(
      root.querySelector("p")!.firstChild!,
      1,
      root.querySelector("code")!.firstChild!,
      0,
      direction,
    );

    expect.soft(selectionToMarkdown(selection)).toBe("eforeQuote.");
    expect(new MarkdownQuote().quotedText).toBe("> eforeQuote.\n\n");
  },
);

it.each(selectionDirections)(
  "omits a code-only blockquote at the start of the selection (%s)",
  (direction) => {
    const root = mount(
      `<blockquote data-markdown=">">${codePreShell}</blockquote>\n<p>After prose</p>`,
    );
    const selection = selectEndpoints(
      root.querySelector("code")!.firstChild!,
      4,
      root.querySelector("p")!.firstChild!,
      9,
      direction,
    );

    expect.soft(selectionToMarkdown(selection)).toBe("After pro");
    expect(new MarkdownQuote().quotedText).toBe("> After pro\n\n");
  },
);

it("uses zero for a partial selection of an item numbered zero", () => {
  const root = mount(`<ol start="0"><li>Prose${codePreShell}</li></ol>`);
  const selection = selectEndpoints(
    root.querySelector("li")!.firstChild!,
    1,
    root.querySelector("code")!.firstChild!,
    3,
  );

  expect.soft(selectionToMarkdown(selection)).toBe("0. rose\n\ncod");
  expect(new MarkdownQuote().quotedText).toBe("> 0. rose\n> \n> cod\n\n");
});

it("keeps the numbers of an independent ordered list inside a blockquote", () => {
  const root = mount(
    `<ol><li>alpha</li>\n<li id="start">bravo</li></ol>\n<blockquote><ol><li>charlie<pre style="white-space:pre">code</pre></li>\n<li id="end">delta</li></ol></blockquote>`,
  );
  const selection = selectEndpoints(
    root.querySelector("#start")!.firstChild!,
    1,
    root.querySelector("#end")!.firstChild!,
    4,
  );

  expect
    .soft(selectionToMarkdown(selection))
    .toBe("2\\. ravo\n> 1. charlie\n\ncode\n\n> 2. delt");
  expect(new MarkdownQuote().quotedText).toBe(
    "> 2\\. ravo\n> > 1. charlie\n> \n> code\n> \n> > 2. delt\n\n",
  );
});

it("escapes the number for a partial selection inside the second ordered item", () => {
  const root = mount('<ol><li>alpha</li><li id="start">bravo</li></ol>');
  const item = root.querySelector("#start")!.firstChild!;
  const selection = selectEndpoints(item, 1, item, 4);

  expect.soft(selectionToMarkdown(selection)).toBe("2\\. rav");
  expect(new MarkdownQuote().quotedText).toBe("> 2\\. rav\n\n");
});

it.each([
  [1, 2, 3],
  [9, 10, 11],
])(
  "escapes the original numbers when a selection leaves a list with start=%i",
  (start, second, third) => {
    const root = mount(
      `<ol start="${start}"><li>alpha</li>\n<li id="start">bravo</li>\n<li>charlie</li></ol>\n<p>After prose</p>`,
    );
    const selection = selectEndpoints(
      root.querySelector("#start")!.firstChild!,
      1,
      root.querySelector("p")!.firstChild!,
      9,
    );

    expect
      .soft(selectionToMarkdown(selection))
      .toBe(`${second}\\. ravo\n${third}\\. charlie\nAfter pro`);
    expect(new MarkdownQuote().quotedText).toBe(
      `> ${second}\\. ravo\n> ${third}\\. charlie\n> After pro\n\n`,
    );
  },
);

// jsdom needs literal line breaks and explicit white-space on the common ancestor.
const citedHunk = `<div style="white-space:pre-wrap" data-markdown-path="src/a.c"><div>  <span data-markdown-old-line="20" data-markdown-new-line="10">before</span></div>
<div style="white-space:pre-wrap">- <span style="display:inline;white-space:pre-wrap" data-markdown-old-line="21">old *value*</span></div>
<div>+ <span style="white-space:pre-wrap" data-markdown-new-line="11">new _value_</span></div>
<div>  <span data-markdown-old-line="22" data-markdown-new-line="12">after</span></div></div>`;

const citedHunkQuote =
  ">   before\n> - old *value*\n> + new _value_\n>   after\n\n";

it.each([
  [
    "with a commit ancestor",
    ' data-markdown-commit="abc1234"',
    " from commit abc1234",
  ],
  ["without a commit ancestor", "", ""],
])("cites the new side of a full hunk %s", (_label, attribute, commit) => {
  const root = mount(`<article${attribute}>${citedHunk}</article>`);
  window
    .getSelection()!
    .addRange(contents(root.querySelector("[data-markdown-path]")!));

  expect(new MarkdownQuote().quotedText).toBe(
    `In src/a.c:10-12${commit}:\n${citedHunkQuote}`,
  );
});

it.each(selectionDirections)(
  "cites a partial nested diff before the following inner and outer siblings (%s)",
  (direction) => {
    const root = mount(
      `<ul><li>Outer A<ul><li>Inner 1<figure data-markdown-commit="abc1234" data-markdown="">${citedHunk}</figure></li><li>Inner 2</li></ul></li>\n<li id="end">Outer B end</li></ul>`,
    );
    const selection = selectEndpoints(
      root.querySelector('[data-markdown-old-line="21"]')!.firstChild!,
      2,
      root.querySelector("#end")!.firstChild!,
      7,
      direction,
    );

    expect
      .soft(selectionToMarkdown(selection))
      .toBe(
        "In src/a.c:11-12 from commit abc1234:\nd *value*\n+ new _value_\n  after\n\n  * Inner 2\n* Outer B",
      );
    expect(new MarkdownQuote().quotedText).toBe(
      "In src/a.c:11-12 from commit abc1234:\n> d *value*\n> + new _value_\n>   after\n> \n>   * Inner 2\n> * Outer B\n\n",
    );
  },
);

it("cites the old side for a removed-only selection", () => {
  const root = mount(
    `<article data-markdown-commit="abc1234">${citedHunk}</article>`,
  );
  window
    .getSelection()!
    .addRange(contents(root.querySelector('[data-markdown-old-line="21"]')!));

  expect(new MarkdownQuote().quotedText).toBe(
    "In src/a.c:21 (old) from commit abc1234:\n> old *value*\n\n",
  );
});

it("excludes a row when the selection ends at the start of its code", () => {
  const root = mount(citedHunk);
  const range = contents(root.firstElementChild!);
  range.setEnd(
    root.querySelector('[data-markdown-new-line="11"]')!.firstChild!,
    0,
  );
  window.getSelection()!.addRange(range);

  expect(new MarkdownQuote().quotedText).toBe(
    "In src/a.c:10:\n>   before\n> - old *value*\n> +\n\n",
  );
});

it("cites separate line runs when a selection spans hunks", () => {
  const root =
    mount(`<div style="white-space:pre-wrap" data-markdown-path="src/a.c"><div>@@ -10,2 +10,2 @@</div>
<div><span data-markdown-new-line="10">before</span></div>
<div><span data-markdown-new-line="11">middle</span></div>
<div>@@ -50,1 +50,1 @@</div>
<div><span data-markdown-new-line="50">after</span></div></div>`);
  window.getSelection()!.addRange(contents(root.firstElementChild!));

  expect(new MarkdownQuote().quotedText).toBe(
    "In src/a.c:10-11,50:\n> @@ -10,2 +10,2 @@\n> before\n> middle\n> @@ -50,1 +50,1 @@\n> after\n\n",
  );
});

it("cites only the path when no line numbers are available", () => {
  const root = mount(
    '<div style="white-space:pre-wrap" data-markdown-path="src/a.c">+ added *value*</div>',
  );
  window.getSelection()!.addRange(contents(root.firstElementChild!));

  expect(new MarkdownQuote().quotedText).toBe(
    "In src/a.c:\n> + added *value*\n\n",
  );
});

it("quotes diff lines without a citation when the path is unknown", () => {
  const root = mount(citedHunk.replace(' data-markdown-path="src/a.c"', ""));
  window.getSelection()!.addRange(contents(root.firstElementChild!));

  expect(new MarkdownQuote().quotedText).toBe(citedHunkQuote);
});

const citedHunkWithHeader =
  '<div style="white-space:pre-wrap" data-markdown-path="src/a.c">' +
  '<div style="white-space:pre-wrap">@@ -20,1 +10,1 @@</div>\n' +
  '<div>+ <span data-markdown-new-line="10">added</span></div></div>';

it("quotes prose ending at the start of a cited hunk", () => {
  const root = mount(`<p>Before</p>${citedHunkWithHeader}`);
  const range = contents(root);
  range.setEnd(
    root.querySelector("[data-markdown-path] > div")!.firstChild!,
    0,
  );
  const selection = window.getSelection()!;
  selection.addRange(range);

  expect(new MarkdownQuote().quotedText).toBe("> Before\n\n");
  expect(selectionToMarkdown(selection)).toBe("Before");
});

it("quotes prose starting at the end of a cited hunk", () => {
  const root = mount(`${citedHunk}<p>After</p>`);
  const code = root.querySelector('[data-markdown-new-line="12"]')!
    .firstChild as Text;
  const range = contents(root);
  range.setStart(code, code.length);
  const selection = window.getSelection()!;
  selection.addRange(range);

  expect(new MarkdownQuote().quotedText).toBe("> After\n\n");
  expect(selectionToMarkdown(selection)).toBe("After");
});

it("cites the path when selecting a hunk header by itself", () => {
  const root = mount(citedHunkWithHeader);
  window
    .getSelection()!
    .addRange(contents(root.querySelector("[data-markdown-path] > div")!));

  expect(new MarkdownQuote().quotedText).toBe(
    "In src/a.c:\n> @@ -20,1 +10,1 @@\n\n",
  );
});

it("puts an unquoted blank line between prose and a cited diff", () => {
  const root = mount(`<p>Before</p>${citedHunk}`);
  const selection = window.getSelection()!;
  selection.addRange(contents(root));

  expect(new MarkdownQuote().quotedText).toBe(
    `> Before\n\nIn src/a.c:10-12:\n${citedHunkQuote}`,
  );
  expect(selectionToMarkdown(selection)).toBe(
    "Before\n\nIn src/a.c:10-12:\n  before\n- old *value*\n+ new _value_\n  after",
  );
});

it("separates two cited diffs with an unquoted blank line", () => {
  const root = mount(
    '<div style="white-space:pre-wrap" data-markdown-path="a.c"><span data-markdown-new-line="10">first</span></div>' +
      '<div style="white-space:pre-wrap" data-markdown-path="b.c"><span data-markdown-new-line="50">second</span></div>',
  );
  const selection = window.getSelection()!;
  selection.addRange(contents(root));

  expect(new MarkdownQuote().quotedText).toBe(
    "In a.c:10:\n> first\n\nIn b.c:50:\n> second\n\n",
  );
  expect(selectionToMarkdown(selection)).toBe(
    "In a.c:10:\nfirst\n\nIn b.c:50:\nsecond",
  );
});

it("cites a partial diff nested in a pre-wrap wrapper", () => {
  const root = mount(`<div style="white-space:pre-wrap">${citedHunk}</div>`);
  const line = root.querySelector('[data-markdown-old-line="21"]')!.firstChild!;
  const selection = selectEndpoints(line, 4, line, 9);

  expect
    .soft(selectionToMarkdown(selection))
    .toBe("In src/a.c:21 (old):\n*valu");
  expect(new MarkdownQuote().quotedText).toBe(
    "In src/a.c:21 (old):\n> *valu\n\n",
  );
});

it("keeps separate citations for two diffs nested in a pre-wrap wrapper", () => {
  const root = mount(
    `<div style="white-space:pre-wrap">${citedHunk}<div style="white-space:pre-wrap" data-markdown-path="src/b.c">+ second *value*</div></div>`,
  );
  const selection = selectEndpoints(
    root.querySelector('[data-markdown-new-line="12"]')!.firstChild!,
    1,
    root.querySelector('[data-markdown-path="src/b.c"]')!.firstChild!,
    8,
  );

  expect
    .soft(selectionToMarkdown(selection))
    .toBe("In src/a.c:12:\nfter\n\nIn src/b.c:\n+ second");
  expect(new MarkdownQuote().quotedText).toBe(
    "In src/a.c:12:\n> fter\n\nIn src/b.c:\n> + second\n\n",
  );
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
