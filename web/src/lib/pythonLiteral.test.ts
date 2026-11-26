import { beforeAll, expect, it } from "vitest";
import type { Node } from "web-tree-sitter";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { decodePythonLiteral } from "./pythonLiteral";
import { prepareEmbedProjection } from "./sourceTree";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { withTreeSitterTree } from "./treeSitterTree";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

function withLiteral<T>(source: string, check: (node: Node) => T): Promise<T> {
  return withTreeSitterTree("python", source, (root) => {
    expect(root.hasError).toBe(false);
    const literal = root.firstNamedChild!.firstNamedChild!;
    expect(literal.type).toBe("string");
    return check(literal);
  });
}

const quotes = ["'", '"', "'''", '"""'] as const;

const escapes = [
  ["\\\\", "\\"],
  ["\\'", "'"],
  ['\\"', '"'],
  ["\\a", "\x07"],
  ["\\b", "\b"],
  ["\\f", "\f"],
  ["\\n", "\n"],
  ["\\r", "\r"],
  ["\\t", "\t"],
  ["\\v", "\v"],
  ["\\0", "\0"],
  ["\\7", "\x07"],
  ["\\12", "\n"],
  ["\\123", "S"],
  ["\\1234", "S4"],
  ["\\xAf", "\u00af"],
  ["\\u03A9", "Ω"],
  ["\\ud800", "\ud800"],
  ["\\U00000041", "A"],
  ["\\U0001F600", "😀"],
  ["\\q", "\\q"],
  ["\\\n", ""],
  ["\\\r\n", ""],
  ["\\\r", ""],
] as const;

it.each(
  quotes.flatMap((quote) =>
    escapes.map(([escape, decoded]) => ({
      quote,
      spelling: JSON.stringify(escape),
      source: quote + "a" + escape + "z" + quote,
      text: "a" + decoded + "z",
    })),
  ),
)("decodes $spelling in $quote quotes", async ({ quote, source, text }) => {
  await expect(withLiteral(source, decodePythonLiteral)).resolves.toMatchObject(
    {
      kind: "text",
      prefix: "",
      quote,
      value: { text },
    },
  );
});

it.each(
  quotes.flatMap((quote) =>
    ["\\x4", "\\u123", "\\U1234567", "\\U00110000", "\\N{BULLET}"].map(
      (escape) => ({ quote, escape, source: quote + escape + quote }),
    ),
  ),
)("returns undecodable for $escape in $quote quotes", async ({ source }) => {
  await expect(withLiteral(source, decodePythonLiteral)).resolves.toEqual({
    kind: "undecodable",
  });
});

it.each([
  ["r", "r", "\\n"],
  ["R", "r", "\\n"],
  ["u", "u", "\n"],
  ["U", "u", "\n"],
] as const)("decodes the %s text prefix", async (prefix, normalized, text) => {
  await expect(
    withLiteral(prefix + "'\\n'", decodePythonLiteral),
  ).resolves.toMatchObject({
    kind: "text",
    prefix: normalized,
    quote: "'",
    value: { text },
  });
});

it.each([
  ...["b", "B", "br", "bR", "Br", "BR", "rb", "rB", "Rb", "RB"].map(
    (prefix) => ({ prefix, content: "literal", kind: "bytes" }),
  ),
  ...["f", "F", "fr", "fR", "Fr", "FR", "rf", "rF", "Rf", "RF"].map(
    (prefix) => ({ prefix, content: "{name}", kind: "f-string" }),
  ),
  { prefix: "ur", content: "literal", kind: "undecodable" },
])("classifies prefix $prefix as $kind", async ({ prefix, content, kind }) => {
  await expect(
    withLiteral(prefix + "'" + content + "'", decodePythonLiteral),
  ).resolves.toEqual({ kind });
});

it.each(["", "r"] as const)(
  "normalizes literal CRLF and CR with prefix %j",
  async (prefix) => {
    await expect(
      withLiteral(prefix + "'''a\r\nb\rc'''", decodePythonLiteral),
    ).resolves.toMatchObject({
      kind: "text",
      prefix,
      quote: "'''",
      value: { text: "a\nb\nc" },
    });
  },
);

it.each([
  { quote: "'", content: "" },
  { quote: '"', content: "" },
  { quote: "'''", content: "" },
  { quote: "'", content: "\\\n" },
  { quote: '"""', content: "\\\r\n" },
] as const)(
  "decodes empty content in $quote quotes ($content)",
  async ({ quote, content }) => {
    await expect(
      withLiteral(quote + content + quote, decodePythonLiteral),
    ).resolves.toEqual({
      kind: "text",
      prefix: "",
      quote,
      hasEscape: content !== "",
      endsWithContinuation: content !== "",
      value: { text: "", projection: { points: [{ child: 0, parent: 0 }] } },
    });
  },
);

it.each([
  {
    name: "mixed-width escapes after a literal emoji",
    prefix: "",
    content: "😀\\n\\x42\\u0043z",
    text: "😀\nBCz",
    offsets: [0, 1, 2, 4, 8, 14, 15],
  },
  {
    name: "leading, internal and trailing continuations",
    prefix: "",
    content: "\\\na\\\r\nb\\\r",
    text: "ab",
    offsets: [0, 3, 9],
  },
  {
    name: "an astral escape whose surrogate midpoint is unprojectable",
    prefix: "",
    content: "a\\U0001F600z",
    text: "a😀z",
    offsets: [0, 1, null, 11, 12],
  },
  {
    name: "a raw escaped quote and literal backslash-n",
    prefix: "r",
    content: "a\\'\\nz",
    text: "a\\'\\nz",
    offsets: [0, 1, 2, 3, 4, 5, 6],
  },
  {
    name: "raw CRLF and bare CR",
    prefix: "r",
    content: "a\r\nb\rc",
    text: "a\nb\nc",
    offsets: [0, 1, 3, 4, 5, 6],
  },
] as const)("projects $name", async ({ prefix, content, text, offsets }) => {
  const quote = "'''";
  await withLiteral(prefix + quote + content + quote, (node) => {
    const literal = decodePythonLiteral(node);
    expect(literal.kind).toBe("text");
    if (literal.kind !== "text") throw new Error("Expected a text literal");
    const { value } = literal;
    expect(value.text).toBe(text);
    expect(value.projection.points.at(-1)?.parent).toBe(content.length);
    const project = prepareEmbedProjection({
      kind: "embed",
      span: { start: 0, end: content.length },
      content: { language: "python", text, segments: [] },
      projection: value.projection,
      origin: {
        language: "python",
        construct: "string-literal",
        attributes: {},
      },
    })!();
    expect(offsets.map((_, offset) => project(offset))).toEqual(offsets);
  });
});

it("preserves an escaped quote in a raw literal consisting of that escape", async () => {
  await expect(
    withLiteral("r'\\''", decodePythonLiteral),
  ).resolves.toMatchObject({
    kind: "text",
    prefix: "r",
    quote: "'",
    value: { text: "\\'" },
  });
});

it.each([
  { prefix: "r", childType: "escape_sequence" },
  { prefix: "", childType: "interpolation" },
])(
  "throws on a named $childType in content with prefix $prefix",
  async ({ prefix, childType }) => {
    await withLiteral(prefix + "'x'", (node) => {
      const content = node.namedChildren.find(
        ({ type }) => type === "string_content",
      )!;
      expect(decodePythonLiteral(node).kind).toBe("text");
      const unexpected = {
        type: childType,
        isNamed: true,
        text: content.text,
        startIndex: content.startIndex,
        endIndex: content.endIndex,
      };
      Object.defineProperties(content, {
        children: { value: [unexpected] },
        namedChildren: { value: [unexpected] },
      });
      const children = node.namedChildren.map((child) =>
        child.type === "string_content" ? content : child,
      );
      Object.defineProperties(node, {
        children: { value: children },
        namedChildren: { value: children },
      });
      expect(() => decodePythonLiteral(node)).toThrow();
    });
  },
);

it("classifies a bare CR continuation outside an escape node", async () => {
  await expect(
    withLiteral('"""A\\\rB"""', decodePythonLiteral),
  ).resolves.toMatchObject({
    kind: "text",
    hasEscape: true,
    endsWithContinuation: false,
    value: { text: "AB" },
  });
});

it.each(["", "r"])(
  "classifies an unrecognized backslash with prefix %s",
  async (prefix) => {
    await expect(
      withLiteral(prefix + "'a\\qb'", decodePythonLiteral),
    ).resolves.toMatchObject({
      kind: "text",
      hasEscape: prefix === "",
      value: { text: "a\\qb" },
    });
  },
);
