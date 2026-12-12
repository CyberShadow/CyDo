import { createIncremarkParser, MarkedAstBuilder } from "@incremark/core";
import { expect, it, vi } from "vitest";
import { CydoMarkedAstBuilder } from "./markdownParser";

function parser(breaks: boolean) {
  return createIncremarkParser({
    gfm: true,
    breaks,
    astBuilder: CydoMarkedAstBuilder,
  } as Parameters<typeof createIncremarkParser>[0]);
}

it.each([true, false])(
  "preserves native inline HTML with breaks=%s",
  (breaks) => {
    const parsed = parser(breaks).append(
      "Press <kbd>Ctrl</kbd><br> x <!-- c --> **<sup>2</sup>**",
    );
    expect(parsed.ast.children).toMatchObject([
      {
        type: "paragraph",
        children: [
          { type: "text", value: "Press " },
          { type: "html", value: "<kbd>" },
          { type: "text", value: "Ctrl" },
          { type: "html", value: "</kbd>" },
          { type: "html", value: "<br>" },
          { type: "text", value: " x " },
          { type: "html", value: "<!-- c -->" },
          { type: "text", value: " " },
          {
            type: "strong",
            children: [
              { type: "html", value: "<sup>" },
              { type: "text", value: "2" },
              { type: "html", value: "</sup>" },
            ],
          },
        ],
      },
    ]);
  },
);

it("preserves comparison text, autolinks and HTML-like link titles", () => {
  const parsed = parser(false).append(
    'a < b\n\n<https://x.org>\n\n[l](u "<b>")',
  );
  expect(parsed.ast.children).toMatchObject([
    { type: "paragraph", children: [{ type: "text", value: "a < b" }] },
    { type: "paragraph", children: [{ type: "link", url: "https://x.org" }] },
    { type: "paragraph", children: [{ type: "link", url: "u", title: "<b>" }] },
  ]);
});

it("recognizes an inline tag when the streamed token completes", () => {
  const streaming = parser(false);
  expect(streaming.append("Press <kb").ast.children).toMatchObject([
    { type: "paragraph", children: [{ type: "text", value: "Press <kb" }] },
  ]);
  expect(streaming.append("d>Ctrl</kbd>").ast.children).toMatchObject([
    {
      type: "paragraph",
      children: [
        { type: "text", value: "Press " },
        { type: "html", value: "<kbd>" },
        { type: "text", value: "Ctrl" },
        { type: "html", value: "</kbd>" },
      ],
    },
  ]);
});

it("rejects an upstream builder that already configures inline transformers", () => {
  // A derived constructor gets its instance from super(), so replace the base
  // constructor for this test while leaving the CyDo constructor intact.
  const original = Reflect.getPrototypeOf(CydoMarkedAstBuilder);
  const upstream = vi.fn(function () {
    return { transformContext: { customInlineTransformers: {} } };
  });
  expect(original).toBe(MarkedAstBuilder);
  Object.setPrototypeOf(CydoMarkedAstBuilder, upstream);
  try {
    expect(() => Reflect.construct(CydoMarkedAstBuilder, [])).toThrow();
    expect(upstream).toHaveBeenCalledOnce();
  } finally {
    Object.setPrototypeOf(CydoMarkedAstBuilder, original);
  }
});

it.each([
  [":::note\nplain\n:::\n", "After"],
  [":::note\nplain\n:::\n", "After [b][ref]."],
  [":::note\n:::aside\nplain\n:::\n:::\n", "After"],
] as const)(
  "keeps a directive's tail in its own source span (%j, %j)",
  (directive, tail) => {
    const source = directive + tail + "\n\nThen one.";
    const { children } = new CydoMarkedAstBuilder().parse(source);
    expect(
      children.map(({ position }) =>
        source.slice(position?.start.offset, position?.end.offset),
      ),
    ).toEqual([directive, tail, "Then one."]);
  },
);
