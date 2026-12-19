// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { HighlightGateContext } from "../../highlight";
import { ownedRoots } from "../../test-support/preactAct";
import { HunkDiffView } from "./DiffView";

const roots = ownedRoots();

it("shows native chunk headers and leaves both gutters empty on every row", async () => {
  const root = roots.create();
  await act(() => {
    roots.render(
      <HighlightGateContext.Provider value={false}>
        <HunkDiffView
          filePath="src/example.rs"
          hunks={[
            {
              context: "fn foo",
              lines: [" context", "-old", "+new"],
              endOfFile: false,
            },
            { context: null, lines: ["+tail"], endOfFile: true },
          ]}
        />
      </HighlightGateContext.Provider>,
      root,
    );
  });

  expect(
    [...root.querySelectorAll(".diff-header")].map(
      (header) => header.textContent,
    ),
  ).toEqual(["@@ fn foo", "@@"]);
  expect(
    [...root.querySelectorAll(".diff-gutter")].map(
      (gutter) => gutter.textContent,
    ),
  ).toEqual(Array<string>(8).fill(""));
  expect(root.querySelectorAll('.diff-gutter[data-markdown=""]')).toHaveLength(
    8,
  );
  const diff = root.querySelector(".diff-view")!;
  expect(diff.getAttribute("data-markdown-path")).toBe("src/example.rs");
  expect(
    diff.querySelectorAll("[data-markdown-old-line], [data-markdown-new-line]"),
  ).toHaveLength(0);
});
