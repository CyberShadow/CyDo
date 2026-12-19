import { h } from "preact";
import renderToString from "preact-render-to-string";
import { expect, it } from "vitest";
import { selectFileDiffViews } from "../../lib/fileDiff";
import type { GitDiffHunk } from "../../generated/protocol";
import { FileDiffPreview } from "../file-preview/FileDiffPreview";
import { fileDiffSourceFromGit } from "./GitFileDiff";

const hunk: GitDiffHunk = {
  old_start: 0,
  old_lines: 0,
  new_start: 1,
  new_lines: 1,
  lines: ["+# Guide"],
};

const patchHunk = {
  oldStart: 1,
  oldLines: 0,
  newStart: 1,
  newLines: 1,
  lines: ["+# Guide"],
};

it("keeps the complete texts and source hunks for a newly added file", () => {
  expect(
    fileDiffSourceFromGit({
      kind: "text",
      hunks: [hunk],
      texts: { old_text: "", new_text: "# Guide\n" },
    }),
  ).toEqual({
    kind: "texts",
    oldText: "",
    newText: "# Guide\n",
    hunks: [patchHunk],
  });
});

it.each([{}, { texts: null }])(
  "uses source hunks when complete texts are unavailable (%j)",
  (textFields) => {
    expect(
      fileDiffSourceFromGit({ kind: "text", hunks: [hunk], ...textFields }),
    ).toEqual({ kind: "hunks", hunks: [patchHunk] });
  },
);

it("offers only a per-hunk Markdown render when blob texts are unavailable", () => {
  const source = fileDiffSourceFromGit({ kind: "text", hunks: [hunk] });
  expect(selectFileDiffViews("over-cap-prefix.md", source)).toEqual({
    kind: "markdown-hunks",
    hunks: [patchHunk],
  });
  expect(selectFileDiffViews("over-cap.svg", source)).toBeNull();
});

it("renders a Git insertion with its unified header coordinates", () => {
  const source = fileDiffSourceFromGit({
    kind: "text",
    hunks: [
      {
        old_start: 1,
        old_lines: 0,
        new_start: 2,
        new_lines: 1,
        lines: ["+middle"],
      },
    ],
  });
  const html = renderToString(
    h(FileDiffPreview, { path: "example.txt", source }),
  );
  expect(html).toContain('<div class="diff-header">@@ -1,0 +2,1 @@</div>');
});
