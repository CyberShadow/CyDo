// @vitest-environment jsdom
import type { ComponentProps } from "preact";
import { act } from "preact/test-utils";
import { expect, it, onTestFinished, vi } from "vitest";
import HtmlDiff from "htmldiff-js";
import { HighlightGateContext } from "../../highlight";
import { ownedRoots } from "../../test-support/preactAct";
import { withTaskLinks } from "../../test-support/taskLinks";
import {
  MarkdownQuote,
  rangeToMarkdown,
  selectionToMarkdown,
} from "../../vendor/quote-selection";
import { FileDiffPreview } from "./FileDiffPreview";

const roots = ownedRoots();
const markdownTexts = {
  kind: "texts",
  oldText: "The light is red today.",
  newText: "The light is green today.",
} as const;

const sourceMetadata =
  "[data-markdown-path], [data-markdown-old-line], [data-markdown-new-line], [data-markdown-verbatim]";

async function renderPreview(props: ComponentProps<typeof FileDiffPreview>) {
  const root = roots.create();
  await act(() => {
    roots.render(
      withTaskLinks(
        <HighlightGateContext.Provider value={false}>
          <FileDiffPreview {...props} />
        </HighlightGateContext.Provider>,
      ),
      root,
    );
  });
  return root;
}

it("starts Markdown text changes in the line diff and renders the changes on demand", async () => {
  const execute = vi.spyOn(HtmlDiff, "execute");
  onTestFinished(() => {
    execute.mockRestore();
  });
  const root = await renderPreview({
    path: "guide.md",
    source: {
      kind: "texts",
      oldText: "The *light* is red today.",
      newText: "The *light* is green today.",
    },
  });

  expect(
    root.querySelector(".diff-view")?.getAttribute("data-markdown-path"),
  ).toBe("guide.md");
  expect(root.querySelector(".diff-removed")?.textContent).toContain("red");
  expect(root.querySelector(".diff-added")?.textContent).toContain("green");
  expect(root.querySelector(".markdown-diff")).toBeNull();
  expect(execute).not.toHaveBeenCalled();

  const toggle = root.querySelector<HTMLButtonElement>(
    '.markdown-toggle-btn[title="Show rendered"]',
  );
  expect(toggle).not.toBeNull();
  await act(() => {
    toggle!.click();
  });

  expect(execute).toHaveBeenCalledTimes(1);
  expect(root.querySelector(".diff-view")).toBeNull();
  expect(root.querySelector(".markdown-diff p del")?.textContent.trim()).toBe(
    "red",
  );
  expect(root.querySelector(".markdown-diff p ins")?.textContent.trim()).toBe(
    "green",
  );
  expect(root.querySelector(sourceMetadata)).toBeNull();
  const range = document.createRange();
  range.selectNode(root.querySelector(".markdown-diff em")!);
  expect(rangeToMarkdown(range)).toBe("_light_");
});

it("quotes labels in a rendered SVG diff as prose without a citation", async () => {
  const root = await renderPreview({
    path: "guide.svg",
    source: {
      kind: "texts",
      oldText: '<svg width="20"></svg>',
      newText: '<svg width="40"></svg>',
    },
  });

  expect(
    root.querySelector(".diff-view")?.getAttribute("data-markdown-path"),
  ).toBe("guide.svg");
  await act(() => {
    root
      .querySelector<HTMLButtonElement>('button[title="Show rendered"]')!
      .click();
  });

  expect(root.querySelectorAll(".svg-diff-preview img")).toHaveLength(2);
  expect(root.querySelector(sourceMetadata)).toBeNull();
  const range = document.createRange();
  range.selectNodeContents(root.querySelector(".svg-diff-label")!);
  expect(rangeToMarkdown(range)).toBe("Before");
});

it("starts new Markdown content as a rendered document", async () => {
  const root = await renderPreview({
    path: "guide.md",
    source: { kind: "content", content: "# Guide\n\nRead this first." },
  });

  expect(root.querySelector("h1")?.textContent).toBe("Guide");
  expect(root.querySelector("p")?.textContent).toBe("Read this first.");
  expect(root.querySelector("pre.write-content")).toBeNull();
  expect(
    root.querySelector('.markdown-toggle-btn[title="Show source"]'),
  ).not.toBeNull();
});

it("shows new TypeScript content as source without a rendered toggle", async () => {
  const content = "export const count = 1;";
  const root = await renderPreview({
    path: "example.ts",
    source: { kind: "content", content },
  });

  expect(root.querySelector("pre.write-content")?.textContent).toBe(content);
  expect(root.querySelector(".markdown-toggle-btn")).toBeNull();
});

it("renders SVG content without a file path", async () => {
  const content =
    '<svg xmlns="http://www.w3.org/2000/svg"><text>Preview</text></svg>';
  const root = await renderPreview({
    path: undefined,
    source: { kind: "content", content },
  });

  const src = root.querySelector('img[alt="SVG preview"]')?.getAttribute("src");
  expect(src).toBe(`data:image/svg+xml,${encodeURIComponent(content)}`);
});

it("opens the raw agent payload from the outer toggle", async () => {
  const text =
    "@@ -1 +1 @@\n-The light is red today.\n+The light is green today.";
  const root = await renderPreview({
    path: "guide.md",
    source: markdownTexts,
    raw: { text, language: null },
  });

  expect(root.querySelector(".diff-view")).not.toBeNull();
  expect(root.querySelectorAll(".markdown-toggle-btn")).toHaveLength(2);
  const outerToggle = root.querySelector<HTMLButtonElement>(
    '.markdown-toggle-btn[title="Show source"]',
  );
  expect(outerToggle).not.toBeNull();
  await act(() => {
    outerToggle!.click();
  });

  expect(root.querySelector("pre")?.textContent).toContain(text);
  expect(root.querySelector(".diff-view")).toBeNull();
  expect(root.querySelectorAll(".markdown-toggle-btn")).toHaveLength(1);
});

it.each([
  {
    label: "with a path-only citation",
    path: "src/example.ts",
    citation: "In src/example.ts:\n",
  },
  { label: "without a citation", path: undefined, citation: "" },
])("quotes a patch preview $label", async ({ path, citation }) => {
  const patchText = "@@ -1 +1 @@\n-const count = 1;\n+const count = 2;";
  const root = await renderPreview({
    path,
    source: { kind: "patch", patchText, hunks: null },
  });
  const pre = root.querySelector("pre")!;
  // jsdom needs explicit white-space for verbatim selection.
  pre.style.whiteSpace = "pre";
  const range = document.createRange();
  range.selectNodeContents(pre);
  const selection = window.getSelection()!;
  onTestFinished(() => {
    selection.removeAllRanges();
  });
  selection.addRange(range);

  expect(pre.getAttribute("data-markdown-path")).toBe(path ?? null);
  expect(selectionToMarkdown(selection)).toBe(citation + patchText);
  expect(new MarkdownQuote().quotedText).toBe(
    `${citation}> @@ -1 +1 @@\n> -const count = 1;\n> +const count = 2;\n\n`,
  );
});

it("shows hunk line numbers for non-renderable text changes without a toggle", async () => {
  const root = await renderPreview({
    path: "example.ts",
    source: {
      kind: "texts",
      oldText: "const count = 1;",
      newText: "const count = 2;",
      hunks: [
        {
          oldStart: 27,
          oldLines: 1,
          newStart: 31,
          newLines: 1,
          lines: ["-const count = 1;", "+const count = 2;"],
        },
      ],
    },
  });

  expect(root.querySelector(".markdown-toggle-btn")).toBeNull();
  expect(root.querySelector(".diff-removed .diff-gutter")?.textContent).toBe(
    "27",
  );
  const addedGutters = root.querySelectorAll(".diff-added .diff-gutter");
  expect(addedGutters[1]?.textContent).toBe("31");
});

it("lazily renders Markdown hunks in order with the existing hunk headers", async () => {
  const execute = vi.spyOn(HtmlDiff, "execute");
  onTestFinished(() => {
    execute.mockRestore();
  });
  const root = await renderPreview({
    path: "guide.md",
    source: {
      kind: "hunks",
      hunks: [
        {
          oldStart: 1,
          oldLines: 1,
          newStart: 1,
          newLines: 1,
          lines: ["-The door is open.", "+The door is closed."],
        },
        {
          oldStart: 12,
          oldLines: 1,
          newStart: 12,
          newLines: 1,
          lines: ["-The light is red.", "+The light is green."],
        },
      ],
    },
  });
  expect(execute).not.toHaveBeenCalled();
  await act(() => {
    root
      .querySelector<HTMLButtonElement>('button[title="Show rendered"]')!
      .click();
  });
  expect(execute).toHaveBeenCalledTimes(2);
  const sections = root.querySelectorAll(".markdown-hunk-diff section");
  expect(sections).toHaveLength(2);
  expect(sections[0]!.querySelector("del")?.textContent.trim()).toBe("open");
  expect(sections[0]!.querySelector("ins")?.textContent.trim()).toBe("closed");
  expect(sections[1]!.firstElementChild?.textContent).toBe("@@ -12,1 +12,1 @@");
  expect(sections[1]!.querySelector("del")?.textContent.trim()).toBe("red");
  expect(sections[1]!.querySelector("ins")?.textContent.trim()).toBe("green");
});

it("keeps SVG hunks in the line diff without a rendered toggle", async () => {
  const root = await renderPreview({
    path: "guide.svg",
    source: {
      kind: "hunks",
      hunks: [
        {
          oldStart: 1,
          oldLines: 1,
          newStart: 1,
          newLines: 1,
          lines: ['-<svg width="20"></svg>', '+<svg width="40"></svg>'],
        },
      ],
    },
  });
  expect(root.querySelector(".diff-view")).not.toBeNull();
  expect(root.querySelector(".markdown-toggle-btn")).toBeNull();
});

it("renders one Markdown section per native chunk with its original anchor", async () => {
  const root = await renderPreview({
    path: "guide.md",
    source: {
      kind: "hunks",
      hunks: [
        { context: null, lines: ["-first", "+intro"], endOfFile: false },
        { context: "fn foo", lines: ["-last", "+conclusion"], endOfFile: true },
      ],
    },
  });
  const toggle = root.querySelector<HTMLButtonElement>(
    'button[title="Show rendered"]',
  );
  expect(toggle).not.toBeNull();
  await act(() => {
    toggle!.click();
  });

  const sections = [...root.querySelectorAll(".markdown-hunk-diff section")];
  expect(
    sections.map(
      (section) => section.querySelector(".diff-header")?.textContent,
    ),
  ).toEqual(["@@", "@@ fn foo"]);
  expect(
    sections.map((section) => section.querySelector("ins")?.textContent.trim()),
  ).toEqual(["intro", "conclusion"]);
});
