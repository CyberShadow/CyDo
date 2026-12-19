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
  [
    "CRLF marker after a removed row",
    "--- a/guide.md\r\n+++ b/guide.md\r",
    "@@ -1 +1 @@\r\n-# Before\r\n\\ No newline at end of file\r\n+# Updated\r",
    "Updated",
  ],
  [
    "CRLF marker after a completed hunk",
    "--- /dev/null\r\n+++ b/guide.md\r",
    "@@ -0,0 +1 @@\r\n+# Added\r\n\\ No newline at end of file\r",
    "Added",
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

it("renders Begin Patch update rows without line numbers", async () => {
  const root = roots.create();
  const patch =
    "*** Begin Patch\n*** Update File: x.txt\n@@ tail\n-old\n+new\n*** End of File\n*** End Patch";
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

  expect(root.querySelector(".diff-header")?.textContent).toBe("@@ tail");
  expect(root.querySelector(".diff-removed")?.textContent).toContain("old");
  expect(root.querySelector(".diff-added")?.textContent).toContain("new");
  expect(
    [...root.querySelectorAll(".diff-gutter")].map(
      (gutter) => gutter.textContent,
    ),
  ).toEqual(["", "", "", ""]);
});
