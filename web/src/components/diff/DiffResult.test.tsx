// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { HighlightGateContext } from "../../highlight";
import { ownedRoots } from "../../test-support/preactAct";
import { withTaskLinks } from "../../test-support/taskLinks";
import { DiffResult } from "./DiffResult";

const roots = ownedRoots();

it.each([
  [
    "insert first line",
    "--- a/guide.md\n+++ b/guide.md",
    "@@ -0,0 +1 @@\n+# Inserted",
    "Inserted",
  ],
  [
    "delete first line",
    "--- a/guide.md\n+++ b/guide.md",
    "@@ -1 +0,0 @@\n-# Removed",
    "Removed",
  ],
  [
    "add entire file",
    "--- /dev/null\n+++ b/guide.md",
    "@@ -0,0 +1 @@\n+# Added",
    "Added",
  ],
  [
    "delete entire file",
    "--- a/guide.md\n+++ /dev/null",
    "@@ -1 +0,0 @@\n-# Removed",
    "Removed",
  ],
  ["hunks without file headers", "", "@@ -0,0 +1 @@\n+# Inserted", null],
] as const)("%s", async (_label, headers, hunk, rendered) => {
  const root = roots.create();
  const patch = headers ? `${headers}\n${hunk}\n` : hunk;
  await act(() => {
    roots.render(
      withTaskLinks(
        <HighlightGateContext.Provider value={false}>
          <DiffResult content={patch} />
        </HighlightGateContext.Provider>,
      ),
      root,
    );
  });

  expect(root.querySelector(".diff-view")).not.toBeNull();
  const toggle = root.querySelector<HTMLButtonElement>(
    '.markdown-toggle-btn[title="Show rendered"]',
  );
  if (rendered === null) {
    expect(toggle).toBeNull();
  } else {
    expect(toggle).not.toBeNull();
    await act(() => {
      toggle!.click();
    });
    expect(
      root.querySelector(".markdown-hunk-diff .diff-header"),
    ).not.toBeNull();
    expect(
      root.querySelector(".markdown-hunk-diff .markdown-diff")?.textContent,
    ).toContain(rendered);
  }
});
