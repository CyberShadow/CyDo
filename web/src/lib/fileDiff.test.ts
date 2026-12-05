import { expect, it } from "vitest";
import {
  selectFileDiffViews,
  type FileDiffSource,
  type RenderedSpec,
} from "./fileDiff";
import type { PatchHunk } from "./patches";

const firstHunk: PatchHunk = {
  oldStart: 1,
  oldLines: 2,
  newStart: 1,
  newLines: 2,
  lines: [" # Guide", "-Old", "+New"],
};
const partialHunk = { ...firstHunk, oldStart: 5, newStart: 5 };
const svgBefore = '<svg width="20"></svg>';
const svgAfter = '<svg width="40"></svg>';

it.each<{
  name: string;
  path?: string;
  source: Exclude<FileDiffSource, { kind: "content" }>;
  rendered: RenderedSpec | null;
}>([
  {
    name: "offers a Markdown fragment diff for explicit edit fragments",
    path: "guide.md",
    source: { kind: "fragments", oldText: "**Old**", newText: "**New**" },
    rendered: {
      kind: "markdown-fragments",
      oldText: "**Old**",
      newText: "**New**",
    },
  },
  {
    name: "offers an SVG diff for complete SVG texts",
    path: "drawing.svg",
    source: { kind: "texts", oldText: svgBefore, newText: svgAfter },
    rendered: {
      kind: "diff",
      format: "svg",
      oldText: svgBefore,
      newText: svgAfter,
    },
  },
  {
    name: "offers an SVG diff for a deleted SVG",
    path: "drawing.svg",
    source: { kind: "texts", oldText: svgBefore, newText: "" },
    rendered: { kind: "diff", format: "svg", oldText: svgBefore, newText: "" },
  },
  {
    name: "omits the SVG diff if either side is a fragment",
    path: "drawing.svg",
    source: { kind: "texts", oldText: svgBefore, newText: "<rect />" },
    rendered: null,
  },
  {
    name: "offers separate rendered fragments for Markdown hunks across a gap",
    path: "guide.md",
    source: { kind: "hunks", hunks: [firstHunk, partialHunk] },
    rendered: { kind: "markdown-hunks", hunks: [firstHunk, partialHunk] },
  },
  {
    name: "uses the hunks of a source-preserved Markdown patch",
    path: "guide.md",
    source: {
      kind: "patch",
      patchText: "@@ -1,2 +1,2 @@\n # Guide\n-Old\n+New",
      hunks: [firstHunk],
    },
    rendered: { kind: "markdown-hunks", hunks: [firstHunk] },
  },
  {
    name: "does not render SVG hunks even when they contain complete SVG strings",
    path: "drawing.svg",
    source: {
      kind: "hunks",
      hunks: [
        {
          oldStart: 1,
          oldLines: 1,
          newStart: 1,
          newLines: 1,
          lines: [`-${svgBefore}`, `+${svgAfter}`],
        },
      ],
    },
    rendered: null,
  },
  {
    name: "omits the rendered view for TypeScript texts with hunks",
    path: "example.ts",
    source: {
      kind: "texts",
      oldText: "const count = 1;",
      newText: "const count = 2;",
      hunks: [
        {
          oldStart: 1,
          oldLines: 1,
          newStart: 1,
          newLines: 1,
          lines: ["-const count = 1;", "+const count = 2;"],
        },
      ],
    },
    rendered: null,
  },
])("$name", ({ path, source, rendered }) => {
  expect(selectFileDiffViews(path, source)).toEqual(rendered);
});
