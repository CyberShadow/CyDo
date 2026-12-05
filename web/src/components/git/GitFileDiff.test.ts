import { expect, it } from "vitest";
import { selectFileDiffViews } from "../../lib/fileDiff";
import type { GitDiffHunk } from "../../generated/protocol";
import { fileDiffSourceFromGit } from "./GitFileDiff";

const hunk: GitDiffHunk = {
  old_start: 0,
  old_lines: 0,
  new_start: 1,
  new_lines: 1,
  lines: ["+# Guide"],
};

const patchHunk = {
  oldStart: 0,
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
