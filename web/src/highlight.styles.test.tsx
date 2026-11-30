/** @vitest-environment jsdom */

import { h } from "preact";
import { describe, expect, it } from "vitest";
import { Markdown } from "./components/Markdown";
import { tokenStyle } from "./highlight";
import { actPoll, actStep, ownedRoots } from "./test-support/preactAct";

const roots = ownedRoots();
const color = "#E1E4E8";

describe("tokenStyle", () => {
  // Shiki's FontStyle enum uses None = 0, Italic = 1, Bold = 2,
  // Underline = 4, and Strikethrough = 8.
  it.each([
    { name: "undefined", fontStyle: undefined, expected: {} },
    { name: "none", fontStyle: 0, expected: {} },
    {
      name: "italic",
      fontStyle: 1,
      expected: { "font-style": "italic" },
    },
    {
      name: "bold",
      fontStyle: 2,
      expected: { "font-weight": "bold" },
    },
    {
      name: "underline",
      fontStyle: 4,
      expected: { "text-decoration": "underline" },
    },
    {
      name: "strikethrough",
      fontStyle: 8,
      expected: { "text-decoration": "line-through" },
    },
    {
      name: "combined font styles and decorations",
      fontStyle: 1 | 2 | 4 | 8,
      expected: {
        "font-style": "italic",
        "font-weight": "bold",
        "text-decoration": "underline line-through",
      },
    },
  ])("renders $name while preserving the color", ({ fontStyle, expected }) => {
    expect(tokenStyle({ color, fontStyle })).toEqual({
      color,
      ...expected,
    });
  });
});

it("renders GitHub Dark font styles and colors in a Markdown code fence", async () => {
  const root = roots.create();
  await actStep(() => {
    roots.render(
      h(Markdown, { text: "```markdown\n**bold** and _em_\n```\n" }),
      root,
    );
  });
  await actPoll({
    description: "highlighted Markdown code fence",
    ready: () => root.querySelector("pre code span[style*='color']") !== null,
  });

  const tokens = Array.from(
    root.querySelectorAll<HTMLElement>("pre code span"),
  );
  const bold = tokens.find((token) => token.textContent === "**bold**");
  const emphasis = tokens.find((token) => token.textContent === "_em_");
  expect(bold?.style.color).toBe("rgb(225, 228, 232)");
  expect(bold?.style.fontWeight).toBe("bold");
  expect(emphasis?.style.color).toBe("rgb(225, 228, 232)");
  expect(emphasis?.style.fontStyle).toBe("italic");
});
