import { expect, it } from "vitest";
import { outlineTextPrefix } from "../conversationOutline";
import { plainText } from "./plainText";

it.each([
  [
    "heading, emphasis and links",
    "# **One** *two* [three](https://example.test)",
    "One two three",
  ],
  [
    "quotes, lists and code spans",
    "> - one\n> - `two *three*`",
    "one two *three*",
  ],
  ["fenced code", "```js\nconst **value** = 1;\n```", "const **value** = 1;"],
  [
    "two paragraphs in a note directive",
    ":::note\nFirst paragraph.\n\nSecond paragraph.\n:::\n\n",
    "First paragraph. Second paragraph.",
  ],
  [
    "a nested aside directive with a blockquote",
    ":::note\nBefore.\n\n:::aside\nInside.\n\n> Quoted text.\n:::\n\nAfter.\n:::\n\n",
    "Before. Inside. Quoted text. After.",
  ],
  [
    "adjacent inline nodes in strikethrough",
    "~~un**break**able~~",
    "unbreakable",
  ],
  [
    "suggestion tags",
    "Try <suggestion>**this**</suggestion> now",
    "Try this now",
  ],
  [
    "resolved references",
    "See [the guide][guide] and ![a diagram][guide] today.\n\n[guide]: /guide",
    "See the guide and a diagram today.",
  ],
  [
    "unresolved references",
    "See [the guide][guide] and ![a diagram][guide] today.",
    "See [the guide][guide] and ![a diagram][guide] today.",
  ],
  ["a bracketed tag", "Log [INFO] ready", "Log [INFO] ready"],
  [
    "a direct image with entities in its alt text",
    "See ![fish &amp; chips &#33;](/meal.png) today.",
    "See fish & chips ! today.",
  ],
  [
    "a local image with a code span in its alt text",
    "See ![a `code *span*`](/diagram.png) today.",
    "See a code *span* today.",
  ],
  ["whitespace", "\uFEFF  one\t\n\ntwo\u00a0three  ", "one two three"],
  ["Unicode truncation", "🙂".repeat(80) + "界", "🙂".repeat(80)],
])("makes a plain-text preview from %s", (_description, source, expected) => {
  expect(plainText(source)).toBe(expected);
});

it.each([
  ["inline emphasis", "**text", "**text**", "**text"],
  ["inline code", "`text", "`text`", "`text"],
  ["link", "[text](url", "[text](url)", "[text](url"],
  [
    "an open HTML comment",
    "Visible\n\n<!-- hidden",
    "Visible\n\n<!-- hidden -->",
    "Visible <!-- hidden",
  ],
  [
    "references with a retained definition",
    "[guide]: /guide\n\nSee [the guide][guide] and ![a diagram][guide]",
    "[guide]: /guide\n\nSee [the guide][guide] and ![a diagram][guide] today.",
    "See the guide and a diagram",
  ],
  [
    "references with an omitted definition",
    "See [the guide][guide] and ![a diagram][guide].",
    "See [the guide][guide] and ![a diagram][guide].\n\n[guide]: /guide",
    "See [the guide][guide] and ![a diagram][guide].",
  ],
  ["fenced code", "```js\n**text**", "```js\n**text**\n```", "**text**"],
])(
  "parses %s cut at the 512-code-point boundary",
  (_description, cut, full, expected) => {
    const padding = "\n".repeat(512 - Array.from(cut).length);
    expect(plainText(outlineTextPrefix(padding + full))).toBe(expected);
  },
);
