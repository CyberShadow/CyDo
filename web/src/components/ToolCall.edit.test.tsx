// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { HighlightGateContext } from "../highlight";
import type { PatchHunk } from "../lib/patches";
import { ownedRoots } from "../test-support/preactAct";
import { withTaskLinks } from "../test-support/taskLinks";
import { ToolCall } from "./ToolCall";

const roots = ownedRoots();

async function renderEdit(
  input: {
    file_path: string;
    old_string: string;
    new_string: string;
    replace_all?: true;
  },
  toolResult?: { originalFile?: string; structuredPatch?: PatchHunk[] },
) {
  const root = roots.create();
  await act(() => {
    roots.render(
      withTaskLinks(
        <HighlightGateContext.Provider value={false}>
          <ToolCall
            name="Edit"
            driver="claude"
            toolUseId="edit-preview"
            input={input}
            result={
              toolResult && {
                toolUseId: "edit-preview",
                content: [],
                toolResult,
              }
            }
          />
          ,
        </HighlightGateContext.Provider>,
      ),
      root,
    );
  });
  return root;
}

async function showRendered(root: ParentNode) {
  const toggle = root.querySelector<HTMLButtonElement>(
    'button[title="Show rendered"]',
  );
  expect(toggle).not.toBeNull();
  await act(() => {
    toggle!.click();
  });
}

it("shows structured line numbers and renders the whole Markdown document", async () => {
  const root = await renderEdit(
    {
      file_path: "/workspace/guide.md",
      old_string: "The light is red.",
      new_string: "The light is green.",
    },
    {
      originalFile: "# Guide\n\nThe light is red.\n",
      structuredPatch: [
        {
          oldStart: 3,
          oldLines: 1,
          newStart: 3,
          newLines: 1,
          lines: ["-The light is red.", "+The light is green."],
        },
      ],
    },
  );

  expect(root.querySelector(".diff-removed .diff-gutter")?.textContent).toBe(
    "3",
  );
  expect(
    root.querySelectorAll(".diff-added .diff-gutter")[1]?.textContent,
  ).toBe("3");

  await showRendered(root);

  expect(root.querySelector(".markdown-diff h1")?.textContent).toBe("Guide");
  expect(root.querySelector(".markdown-diff p del")?.textContent.trim()).toBe(
    "red",
  );
  expect(root.querySelector(".markdown-diff p ins")?.textContent.trim()).toBe(
    "green",
  );
});

it("renders an SVG after image with every replace_all match updated", async () => {
  const originalFile =
    '<svg xmlns="http://www.w3.org/2000/svg"><rect fill="red"/><circle fill="red"/></svg>';
  const updatedFile =
    '<svg xmlns="http://www.w3.org/2000/svg"><rect fill="green"/><circle fill="green"/></svg>';
  const root = await renderEdit(
    {
      file_path: "/workspace/diagram.svg",
      old_string: 'fill="red"',
      new_string: 'fill="green"',
      replace_all: true,
    },
    { originalFile },
  );

  await showRendered(root);

  const [, after] = root.querySelectorAll(".svg-diff-preview img");
  expect(after?.getAttribute("src")).toBe(
    `data:image/svg+xml,${encodeURIComponent(updatedFile)}`,
  );
});

it("renders a pending Markdown edit as a fragment pair without hunk headers", async () => {
  const root = await renderEdit({
    file_path: "/workspace/guide.md",
    old_string: "The light is red.",
    new_string: "The light is green.",
  });
  expect(root.querySelector(".diff-removed")?.textContent).toContain("red");
  await showRendered(root);
  expect(root.querySelector(".markdown-diff ins")?.textContent.trim()).toBe(
    "green",
  );
  expect(root.querySelector(".diff-header")).toBeNull();
});

it("renders structured Markdown hunks when Claude omits the original file", async () => {
  const root = await renderEdit(
    {
      file_path: "/workspace/guide.md",
      old_string: "old input",
      new_string: "new input",
    },
    {
      structuredPatch: [
        {
          oldStart: 9,
          oldLines: 1,
          newStart: 9,
          newLines: 1,
          lines: ["-The light is red.", "+The light is green."],
        },
      ],
    },
  );
  expect(root.querySelector(".diff-removed .diff-gutter")?.textContent).toBe(
    "9",
  );
  await showRendered(root);
  expect(
    root.querySelector(".markdown-hunk-diff .diff-header")?.textContent,
  ).toBe("@@ -9,1 +9,1 @@");
  expect(root.querySelector(".markdown-diff ins")?.textContent.trim()).toBe(
    "green",
  );
});

it("keeps pending SVG fragments in the line diff", async () => {
  const root = await renderEdit({
    file_path: "/workspace/diagram.svg",
    old_string: '<svg width="20"></svg>',
    new_string: '<svg width="40"></svg>',
  });
  expect(root.querySelector(".diff-view")).not.toBeNull();
  expect(root.querySelector(".markdown-toggle-btn")).toBeNull();
});

it("keeps the hunks when the original document does not contain the edit input", async () => {
  const root = await renderEdit(
    {
      file_path: "/workspace/guide.md",
      old_string: "red",
      new_string: "green",
    },
    {
      originalFile: "# Unrelated document",
      structuredPatch: [
        {
          oldStart: 9,
          oldLines: 1,
          newStart: 9,
          newLines: 1,
          lines: ["-The light is red.", "+The light is green."],
        },
      ],
    },
  );
  expect(root.querySelector(".diff-removed .diff-gutter")?.textContent).toBe(
    "9",
  );
  expect(root.querySelector(".diff-removed")?.textContent).toContain("red");
  await showRendered(root);
  expect(
    root
      .querySelector(".markdown-hunk-diff .markdown-diff del")
      ?.textContent.trim(),
  ).toBe("red");
  expect(
    root
      .querySelector(".markdown-hunk-diff .markdown-diff ins")
      ?.textContent.trim(),
  ).toBe("green");
  expect(root.querySelector(".markdown-diff")?.textContent).not.toContain(
    "Unrelated document",
  );
});
