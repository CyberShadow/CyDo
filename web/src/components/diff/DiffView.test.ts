// @vitest-environment jsdom
import { h } from "preact";
import { describe, expect, it } from "vitest";
import { HighlightGateContext } from "../../highlight";
import { actStep, ownedRoots } from "../../test-support/preactAct";
import {
  DiffView,
  HunkDiffHeader,
  HunkDiffView,
  pairRemovedAddedLines,
} from "./DiffView";

const roots = ownedRoots();

it("renders a Claude insertion into an empty file with a zero old header start", async () => {
  const root = roots.create();
  await actStep(() => {
    roots.render(
      h(HunkDiffHeader, {
        hunk: {
          oldStart: 1,
          oldLines: 0,
          newStart: 1,
          newLines: 1,
          lines: ["+x"],
        },
      }),
      root,
    );
  });
  expect(root.querySelector(".diff-header")?.textContent).toBe(
    "@@ -0,0 +1,1 @@",
  );
});

it("pairs word highlights across an EOF marker", async () => {
  const root = roots.create();
  await actStep(() => {
    roots.render(
      h(HunkDiffView, {
        hunks: [
          {
            oldStart: 1,
            oldLines: 1,
            newStart: 1,
            newLines: 1,
            lines: [
              "-The table has yellow paint.",
              "\\ No newline at end of file",
              "+The table has orange paint.",
            ],
          },
        ],
      }),
      root,
    );
  });
  expect(
    root.querySelector(".diff-removed .diff-word-removed")?.textContent,
  ).toContain("yellow");
  expect(
    root.querySelector(".diff-added .diff-word-added")?.textContent,
  ).toContain("orange");
  expect(root.textContent).not.toContain("No newline at end of file");
});

// The first pair gets word-level annotations and the dissimilar pair uses
// plain code rows.
const removed = ["const count = 1;", "foo();"];
const added = ["const count = 2;", "bar[]"];
const filePath = "a.ts";

it.each([
  {
    name: "file diff",
    view: () =>
      h(DiffView, {
        filePath,
        oldStr: removed.join("\n") + "\n",
        newStr: added.join("\n") + "\n",
      }),
    gutters: [[], [], [], []],
  },
  {
    name: "hunk diff",
    view: () =>
      h(HunkDiffView, {
        filePath,
        hunks: [
          {
            oldStart: 4,
            oldLines: removed.length,
            newStart: 7,
            newLines: added.length,
            lines: [
              ...removed.map((line) => "-" + line),
              ...added.map((line) => "+" + line),
            ],
          },
        ],
      }),
    gutters: [
      ["4", ""],
      ["5", ""],
      ["", "7"],
      ["", "8"],
    ],
  },
])("dims only code in a pending $name", async ({ view, gutters }) => {
  const root = roots.create();
  await actStep(() => {
    roots.render(
      h(HighlightGateContext.Provider, { value: false }, view()),
      root,
    );
  });

  const rows = [...root.querySelectorAll(".diff-removed, .diff-added")];
  const expected = [
    ...removed.map((code) => ({ code, marker: "- " })),
    ...added.map((code) => ({ code, marker: "+ " })),
  ];
  expect(rows).toHaveLength(expected.length);
  rows.forEach((row, index) => {
    const { code, marker } = expected[index]!;
    expect(row.querySelector(".syntax-code")?.textContent).toBe(code);

    const walker = document.createTreeWalker(row, NodeFilter.SHOW_TEXT);
    const markers: Node[] = [];
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (node.textContent === marker) markers.push(node);
    }
    expect(markers).toHaveLength(1);
    expect(markers[0]!.parentElement!.closest(".syntax-code")).toBeNull();

    const rowGutters = [...row.querySelectorAll(".diff-gutter")];
    expect(rowGutters.map((gutter) => gutter.textContent)).toEqual(
      gutters[index],
    );
    for (const gutter of rowGutters) {
      expect(gutter.closest(".syntax-code")).toBeNull();
    }
  });
});

const citationHunk = {
  oldStart: 10,
  oldLines: 3,
  newStart: 20,
  newLines: 3,
  lines: [" before", "-old", "+new", " after"],
};

it("marks hunk rows with their file and side-specific line numbers", async () => {
  const root = roots.create();
  await actStep(() => {
    roots.render(
      h(
        HighlightGateContext.Provider,
        { value: false },
        h(HunkDiffView, { filePath: "src/a.c", hunks: [citationHunk] }),
      ),
      root,
    );
  });

  const diff = root.querySelector(".diff-view")!;
  expect(diff.getAttribute("data-markdown-path")).toBe("src/a.c");
  expect(
    Array.from(diff.querySelectorAll(".diff-code"), (code) => [
      code.getAttribute("data-markdown-old-line"),
      code.getAttribute("data-markdown-new-line"),
    ]),
  ).toEqual([
    ["10", "20"],
    ["11", null],
    [null, "21"],
    ["12", "22"],
  ]);
  expect(diff.querySelectorAll(".diff-gutter")).toHaveLength(8);
  expect(diff.querySelectorAll('.diff-gutter[data-markdown=""]')).toHaveLength(
    8,
  );
});

it("leaves the path absent on a hunk without a file path", async () => {
  const root = roots.create();
  await actStep(() => {
    roots.render(h(HunkDiffView, { hunks: [citationHunk] }), root);
  });

  expect(
    root.querySelector(".diff-view")!.hasAttribute("data-markdown-path"),
  ).toBe(false);
});

it("marks a fragment diff with its path and omits line numbers", async () => {
  const root = roots.create();
  await actStep(() => {
    roots.render(
      h(
        HighlightGateContext.Provider,
        { value: false },
        h(DiffView, { filePath: "src/a.c", oldStr: "old", newStr: "new" }),
      ),
      root,
    );
  });

  const diff = root.querySelector(".diff-view")!;
  expect(diff.getAttribute("data-markdown-path")).toBe("src/a.c");
  expect(diff.querySelectorAll(".diff-code")).toHaveLength(2);
  expect(
    diff.querySelectorAll("[data-markdown-old-line], [data-markdown-new-line]"),
  ).toHaveLength(0);
});

describe("pairRemovedAddedLines", () => {
  it("returns empty array for empty inputs", () => {
    expect(pairRemovedAddedLines([], [])).toEqual([]);
  });

  it("returns empty array when removed is empty", () => {
    expect(pairRemovedAddedLines([], ["a", "b"])).toEqual([]);
  });

  it("returns empty array when added is empty", () => {
    expect(pairRemovedAddedLines(["a", "b"], [])).toEqual([]);
  });

  it("returns added.length pairs when removed is longer", () => {
    const result = pairRemovedAddedLines(
      ["line1", "line2", "line3"],
      ["line1", "line2"],
    );
    expect(result).toHaveLength(2);
  });

  it("returns removed.length pairs when added is longer", () => {
    const result = pairRemovedAddedLines(
      ["line1", "line2"],
      ["line1", "line2", "line3"],
    );
    expect(result).toHaveLength(2);
  });

  it("marks similar pairs as similar: true", () => {
    // "foo bar" vs "foo baz" — only the last word differs, high similarity
    const result = pairRemovedAddedLines(["foo bar"], ["foo baz"]);
    expect(result).toHaveLength(1);
    expect(result[0]!.similar).toBe(true);
  });

  it("marks dissimilar pairs as similar: false", () => {
    // "abc" vs "xyz" — no shared characters, Dice coefficient = 0
    const result = pairRemovedAddedLines(["abc"], ["xyz"]);
    expect(result).toHaveLength(1);
    expect(result[0]!.similar).toBe(false);
  });

  it("result entries contain the word diff changes array", () => {
    const result = pairRemovedAddedLines(["hello world"], ["hello there"]);
    expect(result).toHaveLength(1);
    expect(Array.isArray(result[0]!.changes)).toBe(true);
    expect(result[0]!.changes.length).toBeGreaterThan(0);
  });

  it("threshold boundary: pair just above 0.4 is similar", () => {
    // "aaaa bbbb" vs "aaaa cccc" — 4 shared chars out of 8+8=16 total,
    // Dice = 2*4/(8+8) = 0.5 > 0.4
    const result = pairRemovedAddedLines(["aaaa bbbb"], ["aaaa cccc"]);
    expect(result[0]!.similar).toBe(true);
  });

  it("threshold boundary: fully dissimilar pair is not similar", () => {
    // "aaaa" vs "bbbb" — Dice = 0 < 0.4
    const result = pairRemovedAddedLines(["aaaa"], ["bbbb"]);
    expect(result[0]!.similar).toBe(false);
  });
});
