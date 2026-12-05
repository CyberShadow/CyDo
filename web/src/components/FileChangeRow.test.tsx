// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { HighlightGateContext } from "../highlight";
import { applyPatchChanges } from "../lib/fileChanges";
import { ownedRoots } from "../test-support/preactAct";
import { withTaskLinks } from "../test-support/taskLinks";
import { ApplyPatchChanges } from "./FileChangeRow";

const roots = ownedRoots();
const patchText = [
  "diff --git a/guide.md b/guide.md",
  "deleted file mode 100644",
  "--- a/guide.md",
  "+++ /dev/null",
  "@@ -1 +0,0 @@",
  "-# Deleted guide",
  "",
  "",
  "diff --git a/changed.txt b/changed.txt",
  "--- a/changed.txt",
  "+++ b/changed.txt",
  "@@ -1 +1 @@",
  "-old",
  "+new",
  "",
].join("\n");

it("retains update hunks across blank separators in unified apply_patch", () => {
  const changes = applyPatchChanges(patchText);
  expect(changes).toHaveLength(2);
  expect(changes[1]).toMatchObject({
    op: "update",
    path: "changed.txt",
    patchHunks: [
      {
        oldStart: 1,
        oldLines: 1,
        newStart: 1,
        newLines: 1,
        lines: ["-old", "+new"],
      },
    ],
  });
  expect(changes[0]).toMatchObject({
    op: "delete",
    path: "guide.md",
  });
  expect(changes[0]!.patchHunks).toBeUndefined();
});

it("shows removed lines in both the file row and raw apply_patch source", async () => {
  const root = roots.create();
  await act(() => {
    roots.render(
      withTaskLinks(
        <HighlightGateContext.Provider value={false}>
          <ApplyPatchChanges patchText={patchText} alwaysShowMeta />
        </HighlightGateContext.Provider>,
      ),
      root,
    );
  });

  const rows = root.querySelectorAll(".filechange-change");
  expect(rows).toHaveLength(2);
  expect(rows[0]!.querySelector(".filechange-meta")?.textContent).toContain(
    "guide.md",
  );
  expect(rows[1]!.querySelector(".filechange-meta")?.textContent).toContain(
    "changed.txt",
  );
  expect(rows[1]!.querySelector("pre")?.textContent).toContain("-old");
  expect(rows[1]!.querySelector("pre")?.textContent).toContain("+new");
  const rowSource = rows[0]!.querySelector("pre")?.textContent;
  const rawToggle = root.querySelector<HTMLButtonElement>(
    '.markdown-toggle-btn[title="Show source"]',
  );
  expect(rawToggle).not.toBeNull();
  await act(() => {
    rawToggle!.click();
  });

  const rawSource = root.querySelector("pre")?.textContent;
  expect(rawSource).toContain("-# Deleted guide");
  expect(rawSource).toContain("-old");
  expect(rawSource).toContain("+new");
  expect(rowSource).toEqual(expect.stringContaining("-# Deleted guide"));
});
