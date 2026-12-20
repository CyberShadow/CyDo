import { createIncremarkParser } from "@incremark/core";
import type { Html, Paragraph, RootContent, Text } from "mdast";
import { expect, it } from "vitest";
import {
  CydoMarkedAstBuilder,
  SuggestionMarkedAstBuilder,
} from "./markdownParser";
import { assembleRawHtml, blockLines, rootProvenance } from "./rawHtml";

function html(value: string): Html {
  return { type: "html", value };
}

function text(value: string): Text {
  return { type: "text", value };
}

function paragraph(value: string): Paragraph {
  return { type: "paragraph", children: [text(value)] };
}

it("wraps a list item's Markdown block and reports its original sibling range", () => {
  const body = paragraph("Body");
  const { children, coverage } = assembleRawHtml([
    html("<details><summary>S</summary>"),
    body,
    html("</details>"),
  ]);

  expect(children).toMatchObject([
    {
      type: "htmlElement",
      tagName: "details",
      children: [{ tagName: "summary", children: [text("S")] }, body],
    },
  ]);
  const [details] = children;
  if (details?.type !== "htmlElement")
    throw new Error("Expected details element");
  expect(details.children[1]).toBe(body);
  expect(coverage).toEqual([
    { start: { index: 0, htmlOffset: 0 }, end: { index: 2, htmlOffset: 10 } },
  ]);
});

it("keeps trailing Markdown inside an unclosed disclosure", () => {
  const first = paragraph("First");
  const last = paragraph("Last");
  const { children, coverage } = assembleRawHtml([
    html("<details>"),
    first,
    last,
  ]);

  expect(children).toMatchObject([
    { tagName: "details", children: [first, last] },
  ]);
  expect(coverage).toEqual([
    { start: { index: 0, htmlOffset: 0 }, end: { index: 2 } },
  ]);
});

it("closes an aligned HTML paragraph before a Markdown paragraph", () => {
  const body = paragraph("Body");
  const { children, coverage } = assembleRawHtml([
    html('<p align="center">'),
    body,
    html("</p>"),
  ]);

  expect(children).toMatchObject([
    { tagName: "p", attrs: { align: "center" }, children: [] },
    body,
    { tagName: "p", children: [] },
  ]);
  expect(children[1]).toBe(body);
  expect(coverage).toEqual([
    { start: { index: 0, htmlOffset: 0 }, end: { index: 0, htmlOffset: 18 } },
    { start: { index: 1 }, end: { index: 1 } },
    undefined,
  ]);
});

it("does not mistake an author attribute for a Markdown placeholder", () => {
  const body = paragraph("Markdown");
  const { children } = assembleRawHtml([
    html('<p DATA-CYDO-MD="1" data-cydo-md-1="1">Author text</p>'),
    body,
  ]);

  expect(children).toMatchObject([
    { tagName: "p", children: [text("Author text")] },
    body,
  ]);
  expect(children[0]).not.toHaveProperty("attrs.data-cydo-md");
  expect(children[0]).not.toHaveProperty("attrs.data-cydo-md-1");
  expect(children[1]).toBe(body);
});

it("drops a Markdown block swallowed by an HTML comment", () => {
  const { children } = assembleRawHtml([
    html("<div><!--"),
    paragraph("Hidden"),
    html("--></div>"),
  ]);

  expect(children).toMatchObject([{ tagName: "div", children: [] }]);
});

it("drops a placeholder consumed by an unfinished opening tag", () => {
  const { children } = assembleRawHtml([html("<div "), paragraph("Swallowed")]);

  expect(children).toMatchObject([
    {
      type: "htmlElement",
      tagName: "div",
      // The unmatched placeholder closing tag creates an empty HTML p.
      children: [{ type: "htmlElement", tagName: "p", children: [] }],
    },
  ]);
  expect(children[0]).toHaveProperty("attrs", {});
});

it("maps image dimensions and leaves URL classification to the renderer", () => {
  const { children } = assembleRawHtml([
    html(
      '<img src="https://e.org/a.png" onerror="x" width="20"><a href="javascript:alert(1)">Label</a>',
    ),
  ]);

  expect(children).toMatchObject([
    {
      type: "image",
      url: "https://e.org/a.png",
      data: { hProperties: { width: "20" } },
    },
    { type: "link", url: "javascript:alert(1)", children: [text("Label")] },
  ]);
  expect(children[0]).toHaveProperty("data.hProperties", { width: "20" });
});

it("drops unsafe subtrees, unwraps unknown tags and filters attributes", () => {
  const { children } = assembleRawHtml([
    html(
      '<div class="c" id="i" style="s" onclick="o" align="center"><script>script text</script><style>style text</style><svg><text>svg text</text></svg><center>Visible</center></div>',
    ),
  ]);

  expect(children).toMatchObject([
    { tagName: "div", children: [text("Visible")] },
  ]);
  expect(children[0]).toHaveProperty("attrs", { align: "center" });
});

it("reuses the entire children array when there is no HTML", () => {
  const input = [paragraph("Plain Markdown")];
  const { children, coverage } = assembleRawHtml(input);
  expect(children).toBe(input);
  expect(coverage).toBeUndefined();
});

it("copies ancestors of inline HTML and preserves unchanged siblings and input", () => {
  const before = text("Press ");
  const label = text("Ctrl");
  const inline: Paragraph = {
    type: "paragraph",
    children: [before, html("<kbd>"), label, html("</kbd>")],
  };
  const sibling = paragraph("Unchanged");
  const quote: RootContent = {
    type: "blockquote",
    children: [inline, sibling],
  };
  const input = [quote];
  const snapshot = structuredClone(input);

  const { children, coverage } = assembleRawHtml(input);

  expect(children).not.toBe(input);
  expect(children[0]).not.toBe(quote);
  expect(children[0]?.type).toBe("blockquote");
  if (children[0]?.type !== "blockquote")
    throw new Error("Expected blockquote");
  const [assembled, unchanged] = children[0].children;
  expect(assembled).not.toBe(inline);
  expect(unchanged).toBe(sibling);
  expect(assembled?.type).toBe("paragraph");
  if (assembled?.type !== "paragraph") throw new Error("Expected paragraph");
  expect(assembled.children).toMatchObject([
    before,
    { tagName: "kbd", children: [label] },
  ]);
  expect(assembled.children[0]).toBe(before);
  expect(input).toEqual(snapshot);
  expect(coverage).toBeUndefined();
});

it("reports distinct offsets for adjacent elements from one HTML node", () => {
  const { coverage } = assembleRawHtml([html("<div>x</div>\n<div>y</div>")]);
  expect(coverage).toEqual([
    { start: { index: 0, htmlOffset: 0 }, end: { index: 0, htmlOffset: 12 } },
    { start: { index: 0, htmlOffset: 12 }, end: { index: 0, htmlOffset: 13 } },
    { start: { index: 0, htmlOffset: 13 }, end: { index: 0, htmlOffset: 25 } },
  ]);
});

it.each([
  [
    "<b><div>x</b>y</div>",
    [
      [0, 13],
      [3, 20],
    ],
  ],
  [
    "<table>text<tr><td>x</td></tr></table>",
    [
      [7, 11],
      [0, 38],
    ],
  ],
] as const)("reports overlapping extents for %s", (value, extents) => {
  const { coverage } = assembleRawHtml([html(value)]);
  expect(coverage).toEqual(
    extents.map(([start, end]) => ({
      start: { index: 0, htmlOffset: start },
      end: { index: 0, htmlOffset: end },
    })),
  );
});

function parseRoot(source: string, astBuilder = CydoMarkedAstBuilder) {
  const parser = createIncremarkParser({
    gfm: true,
    breaks: false,
    astBuilder,
  } as Parameters<typeof createIncremarkParser>[0]);
  const update = parser.append(source);
  const originals = update.ast.children;
  const ranges = new Map(
    [...parser.getCompletedBlocks(), ...update.pending].map((block) => [
      block.node,
      { start: block.startOffset, end: block.endOffset },
    ]),
  );
  return { originals, ranges, source, assembly: assembleRawHtml(originals) };
}

it("maps a region exactly when its HTML value is a strict prefix of the range", () => {
  const html = "<pre>body</pre>";
  const input = parseRoot(html + "\n ");
  const [original] = input.originals;
  expect(original).toMatchObject({ type: "html", value: html + "\n" });
  expect(input.ranges.get(original!)).toEqual({
    start: 0,
    end: html.length + 2,
  });

  const [region] = input.assembly.children;
  expect(rootProvenance(input).sources.get(region!)).toBe(html);
});

it("maps the exact span of an HTML region following a directive", () => {
  const directive = ":::note\n<div>x</div>\n:::\n";
  const html = "<div>y</div>";
  const input = parseRoot(directive + html);
  const [original] = input.originals.slice(-1);
  expect(original).toMatchObject({ type: "html", value: html });
  expect(input.ranges.get(original!)).toEqual({
    start: directive.length,
    end: directive.length + html.length,
  });

  const [region] = input.assembly.children.slice(-1);
  expect(region).toMatchObject({ type: "htmlElement", tagName: "div" });
  expect(rootProvenance(input).sources.get(region!)).toBe(html);
});

it("omits the source for an HTML region with an explicitly unanchored range", () => {
  const input = parseRoot("<div>y</div>");
  const [original] = input.originals;
  input.ranges.set(original!, {
    start: input.source.length + 1,
    end: 2 * input.source.length + 1,
  });

  const [region] = input.assembly.children;
  expect(region).toMatchObject({ type: "htmlElement", tagName: "div" });
  expect(rootProvenance(input).sources.has(region!)).toBe(false);
});

it("suppresses exactly the overlapping outputs and keeps adjacent sources", () => {
  const input = parseRoot(
    "Before\n\n<table><div>Fostered</div><tr><td>Cell</td></tr></table>\n\nAfter",
  );
  const blocks = input.assembly.children.filter((node) => node.type !== "text");
  expect(blocks).toMatchObject([
    { type: "paragraph" },
    { type: "htmlElement", tagName: "div" },
    { type: "htmlElement", tagName: "table" },
    { type: "paragraph" },
  ]);
  const [before, fostered, table, after] = blocks;
  const { sources, suppressed } = rootProvenance(input);

  expect([...suppressed]).toHaveLength(2);
  expect(suppressed.has(fostered!)).toBe(true);
  expect(suppressed.has(table!)).toBe(true);
  expect(sources.has(fostered!)).toBe(false);
  expect(sources.has(table!)).toBe(false);
  expect(sources.get(before!)).toBe("Before");
  expect(sources.get(after!)).toBe("After");
});

it("maps a region spanning two placeholder boundaries around an HTML segment", () => {
  const body = "First\n\n<div>middle</div>\n\nLast";
  const input = parseRoot("Before\n\n" + body + "\n\nAfter");
  expect(input.originals.map((node) => node.type)).toEqual([
    "paragraph",
    "paragraph",
    "html",
    "paragraph",
    "paragraph",
  ]);
  // parse5 can't extend a region past the HTML that encloses it. Supply
  // coverage with placeholder endpoints to exercise both boundary mappings.
  const region = input.assembly.children.find(
    (node) => node.type === "htmlElement" && node.tagName === "div",
  )!;
  expect(region).toBeDefined();
  const assembly: ReturnType<typeof assembleRawHtml> = {
    ...input.assembly,
    children: [region],
    coverage: [{ start: { index: 1 }, end: { index: 3 } }],
  };

  expect(rootProvenance({ ...input, assembly }).sources.get(region)).toBe(
    body + "\n",
  );
});

it.each<[string, string | undefined]>([
  ["<svg><text>hidden</text></svg>", undefined],
  ["<svg>", "</svg>"],
  ["<math><mi>hidden</mi></math>", undefined],
  ["<svg><text>", "</text></svg>"],
  ["<math><mi>", "</mi></math>"],
])(
  "drops inline foreign content after a text prefix (%s)",
  (opening, closing) => {
    const before = text("Prefix ");
    const after = text(" suffix");
    const hidden: RootContent = { type: "strong", children: [text("hidden")] };
    const { children } = assembleRawHtml([
      before,
      html(opening),
      ...(closing ? [hidden, html(closing)] : []),
      after,
    ]);

    expect(children).toEqual([before, after]);
  },
);

it("keeps a phrasing placeholder in an HTML paragraph until a block closes it", () => {
  const emphasis: RootContent = {
    type: "emphasis",
    children: [text("inside")],
  };
  const { children } = assembleRawHtml([
    html("<p>Before "),
    emphasis,
    html("<div>After</div>"),
  ]);

  expect(children).toMatchObject([
    { tagName: "p", children: [text("Before "), emphasis] },
    { tagName: "div", children: [text("After")] },
  ]);
});

it("foster parents a phrasing placeholder before its table", () => {
  const emphasis: RootContent = {
    type: "emphasis",
    children: [text("Fostered")],
  };
  const { children } = assembleRawHtml([
    html("<table>"),
    emphasis,
    html("<tr><td>Cell</td></tr></table>"),
  ]);

  expect(children).toMatchObject([
    emphasis,
    {
      tagName: "table",
      children: [
        {
          tagName: "tbody",
          children: [
            {
              tagName: "tr",
              children: [{ tagName: "td", children: [text("Cell")] }],
            },
          ],
        },
      ],
    },
  ]);
});

it("keeps a phrasing placeholder in the repaired position of misnested formatting", () => {
  const emphasis: RootContent = {
    type: "emphasis",
    children: [text("inside")],
  };
  const { children } = assembleRawHtml([
    html("<b><div>"),
    emphasis,
    html("</b>after</div>"),
  ]);

  expect(children).toMatchObject([
    { tagName: "b", children: [] },
    {
      tagName: "div",
      children: [{ tagName: "b", children: [emphasis] }, text("after")],
    },
  ]);
});

it.each([
  ["A\nB", 0, 2, "A"],
  ["A\n\n \nB", 0, 5, "A"],
  ["\n \nA", 0, 4, "A"],
  ["- a \n- b \n\nTail", 0, 9, "- a \n- b "],
  ["\u00a0A", 0, 2, "\u00a0A"],
  ["    a", 0, 5, "    a"],
  ["     a", 0, 6, "     a"],
  [" \t", 0, 2, ""],
])(
  "recovers block lines in %j from [%i, %i)",
  (source, start, end, expected) => {
    expect(blockLines(source, { start, end })).toBe(expected);
  },
);

it("rejects an empty block range", () => {
  expect(() => blockLines("A", { start: 0, end: 0 })).toThrow(
    "nonempty block range",
  );
});

it.each([
  "Paragraph",
  "\u00a0Paragraph",
  "# ATX heading",
  "Setext heading\n==============",
  "    Indented code",
  "     More indented code",
  "\tTab-indented code",
  "- a \n- b ",
  "1. Parent\n   1. Nested",
  "```text\nfirst\n\nlast\n```",
  "| A | B |\n| --- | --- |\n| a | b |",
  "> A quote\nlazy continuation",
  "<div>HTML</div>",
  ":::note\nDirective\n:::",
  "[id]: https://example.test/",
  "***",
])("recovers exact root lines for %j across separators", (fixture) => {
  for (const separator of ["\n\n", "\n \n", "\n\t\n\n", "\n\n\n"]) {
    for (const blocks of [
      [fixture, "After"],
      ["Before", fixture, "After"],
      ["Before", fixture],
    ]) {
      const source = blocks.join(separator);
      const { originals, ranges } = parseRoot(
        source,
        SuggestionMarkedAstBuilder,
      );
      expect(
        originals.map((node) => blockLines(source, ranges.get(node)!)),
        source,
      ).toEqual(blocks);
    }
  }
});
