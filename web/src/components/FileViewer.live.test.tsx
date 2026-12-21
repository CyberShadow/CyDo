// @vitest-environment jsdom
import { serverEndpoints } from "../serverEndpoints";
import { render } from "preact";
import { useState } from "preact/hooks";
import { act } from "preact/test-utils";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import "../test-support/shikiFullTokenization";
import { heldResponse } from "../test-support/heldResponse";
import { actPoll } from "../test-support/preactAct";
import { HighlightGateContext } from "../highlight";
import {
  applyPatchChanges,
  fileEditPayloadFromNormalizedChange,
} from "../lib/fileChanges";
import { joinSourceHighlight } from "../test-support/sourceHighlight";
import { LocalFileContext } from "./LocalFileContext";
import type { Block, TrackedFile } from "../types";
import {
  FileViewer,
  fileViewerModeForSelection,
  type ViewMode,
} from "./FileViewer";

const path = "/workspace/live.md";
const access = {
  tid: 7,
  baseDir: "/workspace",
  ancestorPaths: [],
  openInFileViewer() {},
};
const linkedPaths: readonly string[] = [path];
const edited: TrackedFile = {
  path,
  edits: [
    {
      toolUseId: "write",
      messageId: "assistant-1",
      filePath: path,
      type: "write",
      op: "add",
      status: "applied",
      source: "claude-tool",
      payload: { mode: "full_content", content: "# Original edit" },
    },
  ],
};

function Viewer({
  file,
  linkedFiles,
  initialMode,
  agentCwd,
  writeResult,
  editBlock,
}: {
  file?: TrackedFile;
  linkedFiles: readonly string[];
  initialMode?: ViewMode;
  agentCwd?: string;
  writeResult?: Block["result"];
  editBlock?: Block;
}) {
  const [viewMode, setViewMode] = useState(initialMode);
  const [selectedEdit, setSelectedEdit] = useState<number | null>(null);
  return (
    <LocalFileContext.Provider value={{ ...access, agentCwd }}>
      <FileViewer
        trackedFiles={new Map(file ? [[file.path, file]] : [])}
        linkedFiles={linkedFiles}
        blocks={
          new Map<string, Block>([
            [
              "write",
              {
                itemId: "write",
                type: "tool_use",
                text: "",
                completed: true,
                creationOrder: 0,
                result: writeResult,
              },
            ],
            ...(editBlock ? [[editBlock.itemId, editBlock] as const] : []),
          ])
        }
        selectedFile={file?.path ?? path}
        selectedEditIndex={selectedEdit}
        viewMode={viewMode}
        height={400}
        itemIdMap={new Map()}
        onSelectFile={() => {}}
        onSelectEdit={setSelectedEdit}
        onChangeViewMode={setViewMode}
        onClose={() => {}}
        onResize={() => {}}
        onScrollToToolCall={() => {}}
      />
    </LocalFileContext.Provider>
  );
}

describe("FileViewer Live view", () => {
  let root: HTMLDivElement;
  let live: ReturnType<typeof heldResponse>;
  const fetchPreview = vi.fn<typeof fetch>();

  beforeEach(() => {
    root = document.createElement("div");
    document.body.append(root);
    fetchPreview.mockReset();
    live = heldResponse(new Response("# Live preview"));
    fetchPreview.mockReturnValue(live.pending);
    vi.stubGlobal("fetch", fetchPreview);
    vi.stubGlobal(
      "IntersectionObserver",
      class {
        constructor(
          private callback: (entries: { isIntersecting: boolean }[]) => void,
        ) {}

        observe() {
          this.callback([{ isIntersecting: true }]);
        }

        disconnect() {}
      },
    );
  });

  afterEach(async () => {
    await act(() => {
      render(null, root);
    });
    root.remove();
    vi.unstubAllGlobals();
  });

  function tabs() {
    return Array.from(
      root.querySelectorAll<HTMLButtonElement>(".content-viewer-tabs button"),
    );
  }

  function joinDiffHighlight() {
    return actPoll({
      description: "highlighted line diff",
      ready: () => root.querySelector(".diff-code.syntax-code") === null,
    });
  }

  it("shows a unified delete's actual removed text after an external edit", async () => {
    const section = applyPatchChanges(
      "--- a/workspace/live.md\n+++ /dev/null\n@@ -1 +0,0 @@\n-# Externally changed\n",
    )[0]!;
    const file: TrackedFile = {
      path,
      edits: [
        edited.edits[0]!,
        {
          ...edited.edits[0]!,
          toolUseId: "delete",
          op: "delete",
          source: "codex-apply_patch-history",
          payload: fileEditPayloadFromNormalizedChange(section),
        },
      ],
    };
    await act(() => {
      render(
        <Viewer file={file} linkedFiles={linkedPaths} initialMode="diff" />,
        root,
      );
    });
    expect(root.querySelector(".diff-view")?.textContent).toContain(
      "Externally changed",
    );
    const toggle = root.querySelector<HTMLButtonElement>(
      ".markdown-toggle-btn",
    );
    expect(toggle).not.toBeNull();
    await act(() => {
      toggle?.click();
    });
    expect
      .soft(root.querySelector(".markdown-diff")?.textContent)
      .toContain("Externally changed");
    expect
      .soft(root.querySelector(".markdown-diff")?.textContent)
      .not.toContain("Original edit");
    for (const name of ["Source", "Rendered"]) {
      const tab = tabs().find((button) => button.textContent === name)!;
      await act(() => {
        tab.click();
      });
      expect
        .soft(root.querySelector(".content-viewer-body")?.textContent, name)
        .toContain("Externally changed");
    }
  });

  it.each(["diff", "cumulative"] as const)(
    "renders whole Markdown on demand in %s",
    async (mode) => {
      const opening =
        "# Guide\n\nOutside hunk context.\n\n" +
        Array.from({ length: 10 }, (_, i) => `Paragraph ${i}.\n\n`).join("");
      const file: TrackedFile = {
        ...edited,
        edits: [
          {
            ...edited.edits[0]!,
            op: "update",
            source: "codex-fileChange",
            payload: {
              mode: "file_diff",
              before: opening + "The light is red.",
              after: opening + "The light is green.",
            },
          },
        ],
      };
      await act(() => {
        render(
          <Viewer file={file} linkedFiles={[]} initialMode={mode} />,
          root,
        );
      });

      await joinDiffHighlight();
      const diff = root.querySelector(".diff-view")!;
      expect(diff.textContent).not.toContain("Outside hunk context.");
      expect(root.querySelector(".diff-added")?.textContent).toContain("green");
      expect(
        Array.from(
          diff.querySelectorAll(".diff-gutter"),
          (gutter) => gutter.textContent,
        ).some((text) => /^\d+$/.test(text)),
      ).toBe(true);
      expect(root.querySelector(".markdown-diff")).toBeNull();
      await showRenderedDiff();
      expect(root.querySelector(".markdown-diff h1")?.textContent).toBe(
        "Guide",
      );
      expect(root.querySelector(".markdown-diff")?.textContent).toContain(
        "Outside hunk context.",
      );
      expect(root.querySelector(".markdown-diff del")?.textContent.trim()).toBe(
        "red",
      );
      expect(root.querySelector(".markdown-diff ins")?.textContent.trim()).toBe(
        "green",
      );
    },
  );

  function selectTab(label: string) {
    return act(() => {
      tabs()
        .find((tab) => tab.textContent === label)!
        .click();
    });
  }

  function selectEdit(index: number) {
    return act(() => {
      root.querySelectorAll<HTMLElement>(".edit-history-item")[index]!.click();
    });
  }

  const renderedDiffToggle = 'button[title="Show rendered"]';

  function showRenderedDiff() {
    return act(() => {
      root.querySelector<HTMLButtonElement>(renderedDiffToggle)!.click();
    });
  }

  it.each([true, false])(
    "offers SVG rendering only with whole texts (whole=%s)",
    async (whole) => {
      const svgPath = "/workspace/image.svg";
      const before =
        '<svg xmlns="http://www.w3.org/2000/svg"><circle r="1"/></svg>';
      const after = before.replace('r="1"', 'r="2"');
      const file: TrackedFile = {
        path: svgPath,
        edits: [
          {
            ...edited.edits[0]!,
            filePath: svgPath,
            op: "update",
            source: "codex-fileChange",
            payload: whole
              ? { mode: "file_diff", before, after }
              : {
                  mode: "hunks",
                  hunks: [
                    {
                      oldStart: 1,
                      oldLines: 1,
                      newStart: 1,
                      newLines: 1,
                      lines: ["-" + before, "+" + after],
                    },
                  ],
                },
          },
        ],
      };
      await act(() => {
        render(
          <Viewer file={file} linkedFiles={[]} initialMode="diff" />,
          root,
        );
      });
      await joinDiffHighlight();
      expect(root.querySelector(".diff-view")).not.toBeNull();
      if (!whole) {
        expect(root.querySelector(renderedDiffToggle)).toBeNull();
        return;
      }
      await showRenderedDiff();
      const images = root.querySelectorAll(".svg-diff-preview img");
      expect(images).toHaveLength(2);
      for (const [index, svg] of [before, after].entries()) {
        const src = images[index]!.getAttribute("src")!;
        expect(src).toMatch(/^data:image\/svg\+xml/);
        expect(decodeURIComponent(src.slice(src.indexOf(",") + 1))).toContain(
          svg,
        );
      }
    },
  );

  it("renders unpositioned Markdown chunks with gaps and blank gutters", async () => {
    const first = { ...edited.edits[0]!, source: "codex-fileChange" as const };
    const [change] = applyPatchChanges(
      `*** Begin Patch
*** Update File: ${path}
@@ First anchor
-# Old first
+# New first
@@ Second anchor
-# Old second
+# New second
*** End Patch`,
    );
    const file: TrackedFile = {
      ...edited,
      edits: [
        first,
        {
          ...first,
          toolUseId: "native",
          source: "codex-apply_patch-history",
          op: "update",
          payload: fileEditPayloadFromNormalizedChange(change!),
        },
      ],
    };
    await act(() => {
      render(<Viewer file={file} linkedFiles={[]} initialMode="diff" />, root);
    });
    const body = root.querySelector(".content-viewer-body")!;
    expect(body.textContent).toContain("@@ First anchor");
    expect(body.textContent).toContain("@@ Second anchor");
    const gutters = [...body.querySelectorAll(".diff-gutter")];
    expect(gutters.length).toBeGreaterThan(0);
    expect(gutters.map((gutter) => gutter.textContent).join("")).toBe("");
    await showRenderedDiff();
    expect(
      [...body.querySelectorAll(".markdown-hunk-diff .markdown-diff")].map(
        (section) => section.textContent,
      ),
    ).toEqual([
      expect.stringContaining("New first"),
      expect.stringContaining("New second"),
    ]);
    await selectTab("Cumulative");
    expect(body.textContent).toContain(
      "Cumulative diff unavailable: edit #2 has no positioned line diff.",
    );
    await selectTab("Source");
    expect(
      [...body.querySelectorAll(".source-line")].map((line) =>
        line.textContent.trim(),
      ),
    ).toEqual(["# New first", "# New second"]);
    const sourceGutters = [
      ...body.querySelectorAll(".source-line .source-gutter"),
    ];
    expect(sourceGutters.map((gutter) => gutter.textContent)).toEqual(["", ""]);
    const expectGapIcons = () => {
      const gaps = [...body.querySelectorAll(".source-gap")];
      expect(gaps.map((gap) => gap.textContent.trim())).toEqual(["", "", ""]);
      for (const gap of gaps) {
        expect(gap.getAttribute("role")).toBe("img");
        expect(gap.getAttribute("aria-label")).toBe("Lines not available");
        expect(gap.querySelector(".source-gap-icon svg")).not.toBeNull();
      }
    };
    expectGapIcons();
    await selectTab("Rendered");
    expect(
      [...body.querySelectorAll("h1")].map((heading) => heading.textContent),
    ).toEqual(["New first", "New second"]);
    expectGapIcons();
  });

  it("keeps an unresolved Codex edit selectable and blocks later cumulative diffs", async () => {
    const first = { ...edited.edits[0]!, source: "codex-fileChange" as const };
    const file: TrackedFile = {
      ...edited,
      edits: [
        first,
        {
          ...first,
          toolUseId: "unknown",
          op: "update",
          source: "codex-fileChange",
          payload: { mode: "none" },
        },
      ],
    };
    const latest: TrackedFile = {
      ...file,
      edits: [
        ...file.edits,
        {
          ...first,
          toolUseId: "latest",
          op: "update",
          payload: {
            mode: "file_diff",
            before: "# External edit",
            after: "# Latest edit",
          },
        },
      ],
    };
    await act(() => {
      render(<Viewer file={file} linkedFiles={[]} initialMode="diff" />, root);
    });
    const body = root.querySelector(".content-viewer-body")!;
    const unavailable =
      "Cumulative diff unavailable: edit #2 has no line diff.";
    for (const selection of [null, 1]) {
      if (selection !== null) await selectEdit(selection);
      expect(tabs().map((tab) => tab.textContent)).toEqual(
        expect.arrayContaining(["Diff", "Cumulative"]),
      );
      await selectTab("Diff");
      expect(body.textContent).toBe("No diff available for this edit.");
      await selectTab("Cumulative");
      expect(body.textContent).toBe(unavailable);
    }
    await selectEdit(0);
    await selectTab("Diff");
    expect(body.querySelector(".diff-added")?.textContent).toContain(
      "Original edit",
    );
    await act(() => {
      render(
        <Viewer file={latest} linkedFiles={[]} initialMode="diff" />,
        root,
      );
    });
    await selectEdit(2);
    expect(body.querySelector(".diff-added")?.textContent).toContain(
      "Latest edit",
    );
    await selectTab("Cumulative");
    expect(body.textContent).toBe(unavailable);
  });

  it.each([undefined, "diff", "cumulative"] as const)(
    "opens an all-unknown history in Live by default and honors explicit %s",
    async (initialMode) => {
      const file: TrackedFile = {
        ...edited,
        edits: [
          {
            ...edited.edits[0]!,
            op: "update",
            source: "codex-fileChange",
            payload: { mode: "none" },
          },
        ],
      };
      await act(() => {
        render(
          <Viewer file={file} linkedFiles={[]} initialMode={initialMode} />,
          root,
        );
      });
      expect(tabs().map((tab) => tab.textContent)).toEqual([
        "Source",
        "Diff",
        "Cumulative",
        "Rendered",
        "Live",
      ]);
      expect(
        tabs().find((tab) => tab.classList.contains("active"))?.textContent,
      ).toBe(
        initialMode === "diff"
          ? "Diff"
          : initialMode === "cumulative"
            ? "Cumulative"
            : "Live",
      );
      await selectTab("Diff");
      expect(root.querySelector(".content-viewer-body")?.textContent).toBe(
        "No diff available for this edit.",
      );
      await selectTab("Cumulative");
      expect(root.querySelector(".content-viewer-body")?.textContent).toBe(
        "Cumulative diff unavailable: edit #1 has no line diff.",
      );
    },
  );

  it("defaults to Source for a known text file with Live available", async () => {
    const textPath = "/workspace/known.txt";
    const file: TrackedFile = {
      path: textPath,
      edits: edited.edits.map((edit) => ({ ...edit, filePath: textPath })),
    };
    await act(() => {
      render(<Viewer file={file} linkedFiles={[textPath]} />, root);
    });
    expect(
      tabs().find((tab) => tab.classList.contains("active"))?.textContent,
    ).toBe("Source");
    expect(root.querySelector(".content-viewer-body")?.textContent).toContain(
      "Original edit",
    );
    expect(fetchPreview).not.toHaveBeenCalled();
  });

  describe.each(["diff", "cumulative"] as const)(
    "%s hunk-only Markdown",
    (mode) => {
      it.each([
        [
          "update",
          "insertion",
          {
            oldStart: 1,
            oldLines: 0,
            newStart: 1,
            newLines: 1,
            lines: ["+# Guide"],
          },
          ".diff-added",
          "hunks",
        ],
        [
          "update",
          "deletion",
          {
            oldStart: 1,
            oldLines: 1,
            newStart: 1,
            newLines: 0,
            lines: ["-# Guide"],
          },
          ".diff-removed",
          "hunks",
        ],
        [
          "add",
          "creation",
          {
            oldStart: 1,
            oldLines: 0,
            newStart: 1,
            newLines: 1,
            lines: ["+# Guide"],
          },
          ".diff-added",
          "whole",
        ],
        [
          "delete",
          "removal",
          {
            oldStart: 1,
            oldLines: 1,
            newStart: 1,
            newLines: 0,
            lines: ["-# Guide"],
          },
          ".diff-removed",
          "hunks",
        ],
      ] as const)(
        "renders the expected preview for %s %s",
        async (op, _label, hunk, lineSelector, presentation) => {
          const file: TrackedFile = {
            ...edited,
            edits: [
              {
                ...edited.edits[0]!,
                type: "edit",
                op,
                source: "claude-bashEditDiff",
                payload: {
                  mode: "hunks",
                  hunks: [{ ...hunk, lines: [...hunk.lines] }],
                },
              },
            ],
          };
          await act(() => {
            render(
              <Viewer file={file} linkedFiles={[]} initialMode={mode} />,
              root,
            );
          });
          await joinDiffHighlight();
          expect(root.querySelector(lineSelector)?.textContent).toContain(
            "# Guide",
          );
          const toggle = root.querySelector<HTMLButtonElement>(
            'button[title="Show rendered"]',
          );
          expect(toggle).not.toBeNull();
          await act(() => {
            toggle!.click();
          });
          expect(root.querySelector(".markdown-diff")?.textContent).toContain(
            "Guide",
          );
          expect(Boolean(root.querySelector(".markdown-hunk-diff"))).toBe(
            presentation === "hunks",
          );
        },
      );
    },
  );

  it("keeps separated Markdown line hunks and renders them separately", async () => {
    const file: TrackedFile = {
      ...edited,
      edits: [
        {
          ...edited.edits[0]!,
          type: "edit",
          op: "update",
          source: "claude-bashEditDiff",
          payload: {
            mode: "hunks",
            hunks: [
              {
                oldStart: 1,
                oldLines: 2,
                newStart: 1,
                newLines: 2,
                lines: ["-# Old heading", "+# New heading", " "],
              },
              {
                oldStart: 8,
                oldLines: 1,
                newStart: 8,
                newLines: 1,
                lines: ["-Old ending", "+New ending"],
              },
            ],
          },
        },
      ],
    };
    await act(() => {
      render(<Viewer file={file} linkedFiles={[]} initialMode="diff" />, root);
    });

    await joinDiffHighlight();
    const removedGutters = root.querySelectorAll(".diff-removed .diff-gutter");
    expect(
      Array.from(removedGutters, (gutter) => gutter.textContent).filter(
        Boolean,
      ),
    ).toEqual(["1", "8"]);
    await act(() => {
      root
        .querySelector<HTMLButtonElement>('button[title="Show rendered"]')!
        .click();
    });
    expect(
      root.querySelectorAll(".markdown-hunk-diff .markdown-diff"),
    ).toHaveLength(2);
  });

  it.each(["cancelled", "pending"] as const)(
    "matches the cumulative line diff for a %s history entry",
    async (status) => {
      const first = {
        ...edited.edits[0]!,
        source: "codex-fileChange" as const,
      };
      const file: TrackedFile = {
        ...edited,
        edits: [
          first,
          {
            ...first,
            toolUseId: status,
            op: "update",
            status,
            payload: { mode: "full_content", content: "# Later edit" },
          },
          ...(status === "cancelled"
            ? [
                {
                  ...first,
                  toolUseId: "later",
                  op: "update" as const,
                  payload: {
                    mode: "full_content" as const,
                    content: "# Latest edit",
                  },
                },
              ]
            : []),
        ],
      };
      await act(() => {
        render(
          <Viewer file={file} linkedFiles={[]} initialMode="cumulative" />,
          root,
        );
      });
      if (status === "cancelled") {
        await act(() => {
          root
            .querySelector<HTMLElement>(".edit-history-item.cancelled")!
            .click();
        });
        expect(
          root.querySelector(".edit-history-item.selected")?.textContent,
        ).toContain("#2");
      }

      await joinDiffHighlight();
      const expected = status === "cancelled" ? "Original edit" : "Later edit";
      const unexpected =
        status === "cancelled" ? "Latest edit" : "Original edit";
      expect(root.querySelector(".diff-added")?.textContent).toContain(
        expected,
      );
      expect(root.querySelector(".diff-view")?.textContent).not.toContain(
        unexpected,
      );

      await act(() => {
        root
          .querySelector<HTMLButtonElement>('button[title="Show rendered"]')!
          .click();
      });
      expect(root.querySelector(".markdown-diff")?.textContent).toContain(
        expected,
      );
      expect(root.querySelector(".markdown-diff")?.textContent).not.toContain(
        unexpected,
      );
    },
  );

  it.each(["diff", "cumulative"] as const)(
    "shows a supplied update with an unknown original in %s",
    async (mode) => {
      const file: TrackedFile = {
        ...edited,
        edits: [
          { ...edited.edits[0]!, op: "update", source: "codex-fileChange" },
        ],
      };
      await act(() => {
        render(
          <HighlightGateContext.Provider value={false}>
            <Viewer file={file} linkedFiles={[]} initialMode={mode} />
          </HighlightGateContext.Provider>,
          root,
        );
      });
      const body = root.querySelector(".content-viewer-body");
      expect(body?.textContent).toContain(
        mode === "diff"
          ? "Original edit"
          : "Cumulative diff unavailable: edit #1 has no line diff.",
      );
      expect(body?.querySelector(".diff-view")).toBeNull();
    },
  );

  it.each([false, true])(
    "uses a whole before-document for Claude Write only when creation is proven (%s)",
    async (created) => {
      const file: TrackedFile = {
        ...edited,
        edits: [
          {
            ...edited.edits[0]!,
            op: "write",
            status: created ? "applied" : "pending",
          },
        ],
      };
      const writeResult = created
        ? {
            toolUseId: "write",
            content: "",
            toolResult: { type: "create", originalFile: null },
          }
        : undefined;
      await act(() => {
        render(
          <HighlightGateContext.Provider value={false}>
            <Viewer
              file={file}
              linkedFiles={[]}
              initialMode="diff"
              writeResult={writeResult}
            />
          </HighlightGateContext.Provider>,
          root,
        );
      });
      if (!created) {
        expect(root.querySelector(".content-viewer-body h1")?.textContent).toBe(
          "Original edit",
        );
        expect(root.querySelector(".diff-view")).toBeNull();
        return;
      }
      expect(root.querySelector(".diff-added")?.textContent).toContain(
        "Original edit",
      );
      await act(() => {
        root
          .querySelector<HTMLButtonElement>('button[title="Show rendered"]')!
          .click();
      });
      expect(root.querySelector(".markdown-diff")?.textContent).toContain(
        "Original edit",
      );
      expect(root.querySelector(".markdown-hunk-diff")).toBeNull();
    },
  );

  it("uses the actual Claude before-document after an intervening untracked change", async () => {
    const first = edited.edits[0]!;
    const file: TrackedFile = {
      ...edited,
      edits: [
        { ...first, toolUseId: "setup" },
        {
          ...first,
          toolUseId: "write",
          source: "claude-tool",
          op: "write",
          payload: { mode: "full_content", content: "# Result" },
        },
      ],
    };
    await act(() => {
      render(
        <Viewer
          file={file}
          linkedFiles={[]}
          initialMode="diff"
          writeResult={{
            toolUseId: "write",
            content: [],
            toolResult: {
              type: "update",
              originalFile: "# External edit",
              structuredPatch: [
                {
                  oldStart: 1,
                  oldLines: 1,
                  newStart: 1,
                  newLines: 1,
                  lines: ["-# External edit", "+# Result"],
                },
              ],
            },
          }}
        />,
        root,
      );
    });
    await joinDiffHighlight();
    expect(root.querySelector(".diff-removed")?.textContent).toContain(
      "External edit",
    );
    await act(() => {
      root.querySelector<HTMLButtonElement>('[title="Show rendered"]')!.click();
    });
    expect(root.querySelector(".markdown-diff")?.textContent).toContain(
      "External edit",
    );
    expect(root.querySelector(".markdown-diff")?.textContent).not.toContain(
      "Original edit",
    );
  });

  it("shows a path-only deletion and explains why its diff range is unavailable", async () => {
    const [change] = applyPatchChanges(
      `*** Begin Patch\n*** Delete File: ${path}\n*** End Patch`,
    );
    const file: TrackedFile = {
      ...edited,
      edits: [
        {
          ...edited.edits[0]!,
          op: "delete",
          source: "codex-apply_patch-history",
          payload: fileEditPayloadFromNormalizedChange(change!),
        },
      ],
    };
    await act(() => {
      render(<Viewer file={file} linkedFiles={[]} initialMode="diff" />, root);
    });
    const body = root.querySelector(".content-viewer-body");
    expect(body?.textContent).toContain("File deleted in this change.");
    expect(body?.textContent).toContain("No diff available for this edit.");
    await act(() => {
      tabs()
        .find((tab) => tab.textContent === "Cumulative")!
        .click();
    });
    expect(body?.textContent).toContain(
      "Cumulative diff unavailable: edit #1 has no line diff.",
    );
  });

  it.each(["source", "rendered"] as const)(
    "shows removed fragments in %s for a first tracked deletion",
    async (mode) => {
      const [change] = applyPatchChanges(
        "--- a/live.md\n+++ /dev/null\n@@ -1 +0,0 @@\n-# Removed heading",
      );
      const file: TrackedFile = {
        ...edited,
        edits: [
          {
            ...edited.edits[0]!,
            op: "delete",
            source: "codex-apply_patch-history",
            payload: fileEditPayloadFromNormalizedChange(change!),
          },
        ],
      };
      await act(() => {
        render(
          <HighlightGateContext.Provider value={false}>
            <Viewer file={file} linkedFiles={[]} initialMode={mode} />
          </HighlightGateContext.Provider>,
          root,
        );
      });
      const body = root.querySelector(".content-viewer-body");
      expect(body?.textContent).toContain("File deleted in this change.");
      expect(body?.textContent).toContain("Removed heading");
      expect(body?.textContent).not.toContain("Source content not available");
    },
  );

  it("selects the Claude Edit hunk without an original after a tracked creation", async () => {
    const first = edited.edits[0]!;
    const file: TrackedFile = {
      ...edited,
      edits: [
        first,
        {
          ...first,
          toolUseId: "edit",
          type: "edit",
          op: "edit",
          payload: { mode: "none" },
        },
      ],
    };
    const editBlock: Block = {
      itemId: "edit",
      type: "tool_use",
      text: "",
      completed: true,
      creationOrder: 1,
      input: { old_string: "Original edit", new_string: "Changed edit" },
      result: {
        toolUseId: "edit",
        content: "",
        toolResult: {
          structuredPatch: [
            {
              oldStart: 1,
              oldLines: 1,
              newStart: 1,
              newLines: 1,
              lines: ["-# Original edit", "+# Changed edit"],
            },
          ],
        },
      },
    };
    await act(() => {
      render(
        <Viewer
          file={file}
          linkedFiles={[]}
          initialMode="diff"
          editBlock={editBlock}
        />,
        root,
      );
    });
    await act(() => {
      root
        .querySelectorAll<HTMLButtonElement>(".edit-history-item")[1]!
        .click();
    });
    await joinDiffHighlight();
    expect(
      root.querySelector(".edit-history-item.selected")?.textContent,
    ).toContain("#2");
    expect(root.querySelector(".diff-removed")?.textContent).toContain(
      "Original edit",
    );
    expect(root.querySelector(".diff-added")?.textContent).toContain(
      "Changed edit",
    );
  });

  it("shows unavailable Source after an unresolved applied update", async () => {
    const first = edited.edits[0]!;
    const file: TrackedFile = {
      ...edited,
      edits: [
        first,
        {
          ...first,
          toolUseId: "unknown",
          op: "update",
          source: "codex-fileChange",
          payload: { mode: "none" },
        },
      ],
    };
    await act(() => {
      render(
        <Viewer file={file} linkedFiles={[]} initialMode="source" />,
        root,
      );
    });
    const body = root.querySelector(".content-viewer-body");
    expect(body?.textContent).toContain(
      "Source is unavailable for this selection.",
    );
    expect(body?.textContent).not.toContain("Original edit");
  });

  it("renders whole documents throughout a known hunk creation, edit, and deletion", async () => {
    const first = edited.edits[0]!;
    const file: TrackedFile = {
      ...edited,
      edits: [
        {
          ...first,
          source: "claude-bashEditDiff",
          payload: {
            mode: "hunks",
            hunks: [
              {
                oldStart: 1,
                oldLines: 0,
                newStart: 1,
                newLines: 1,
                lines: ["+# Before"],
              },
            ],
          },
        },
        {
          ...first,
          toolUseId: "update",
          op: "update",
          source: "claude-bashEditDiff",
          payload: {
            mode: "hunks",
            hunks: [
              {
                oldStart: 1,
                oldLines: 1,
                newStart: 1,
                newLines: 1,
                lines: ["-# Before", "+# After"],
              },
            ],
          },
        },
        {
          ...first,
          toolUseId: "delete",
          op: "delete",
          source: "claude-bashEditDiff",
          payload: {
            mode: "hunks",
            hunks: [
              {
                oldStart: 1,
                oldLines: 1,
                newStart: 1,
                newLines: 0,
                lines: ["-# After"],
              },
            ],
          },
        },
      ],
    };
    await act(() => {
      render(<Viewer file={file} linkedFiles={[]} initialMode="diff" />, root);
    });
    await joinDiffHighlight();
    expect(root.querySelector(".diff-removed")?.textContent).toContain("After");
    await act(() => {
      root
        .querySelector<HTMLButtonElement>('button[title="Show rendered"]')!
        .click();
    });
    expect(root.querySelector(".markdown-hunk-diff")).toBeNull();
    expect(root.querySelector(".markdown-diff del")?.textContent).toContain(
      "After",
    );
    await act(() => {
      tabs()
        .find((tab) => tab.textContent === "Cumulative")!
        .click();
      root
        .querySelectorAll<HTMLButtonElement>(".edit-history-item")[1]!
        .click();
    });
    await joinDiffHighlight();
    expect(root.querySelector(".diff-added")?.textContent).toContain("After");
    await act(() => {
      root
        .querySelector<HTMLButtonElement>('button[title="Show rendered"]')!
        .click();
    });
    expect(root.querySelector(".markdown-hunk-diff")).toBeNull();
    expect(root.querySelector(".markdown-diff")?.textContent).toContain(
      "After",
    );
    expect(root.querySelector(".markdown-diff")?.textContent).not.toContain(
      "Before",
    );
  });

  it.each(["source", "rendered"] as const)(
    "shows current content in %s when selecting a cancelled row",
    async (initialMode) => {
      const first = edited.edits[0]!;
      const file: TrackedFile = {
        ...edited,
        edits: [
          first,
          {
            ...first,
            toolUseId: "cancelled",
            op: "update",
            status: "cancelled",
            payload: { mode: "full_content", content: "# Cancelled content" },
          },
        ],
      };
      await act(() => {
        render(
          <Viewer
            file={file}
            linkedFiles={[]}
            initialMode={initialMode}
            writeResult={{
              toolUseId: "write",
              content: "",
              toolResult: { type: "create" },
            }}
          />,
          root,
        );
      });
      await act(() => {
        root
          .querySelector<HTMLElement>(".edit-history-item.cancelled")!
          .click();
      });
      if (initialMode === "source") {
        await actPoll({
          description: "highlighted file source",
          ready: () => root.querySelector("pre span[style*='color']") !== null,
        });
      }
      const body = root.querySelector(".content-viewer-body");
      expect(body?.textContent).toContain("Original edit");
      expect(body?.textContent).not.toContain("Cancelled content");
      if (initialMode === "rendered")
        expect(body?.querySelector("h1")?.textContent).toBe("Original edit");
    },
  );

  it("shows the latest resolved edit in Diff when the selected row was cancelled", async () => {
    const first = edited.edits[0]!;
    const file: TrackedFile = {
      ...edited,
      edits: [
        first,
        { ...first, toolUseId: "cancelled", op: "update", status: "cancelled" },
        {
          ...first,
          toolUseId: "later",
          op: "update",
          payload: { mode: "full_content", content: "# Later edit" },
        },
      ],
    };
    await act(() => {
      render(<Viewer file={file} linkedFiles={[]} initialMode="diff" />, root);
    });
    await act(() => {
      root.querySelector<HTMLElement>(".edit-history-item.cancelled")!.click();
    });
    await joinDiffHighlight();
    expect(
      root.querySelector(".edit-history-item.selected")?.textContent,
    ).toContain("#2");
    expect(root.querySelector(".diff-added")?.textContent).toContain(
      "Later edit",
    );
    await act(() => {
      root
        .querySelector<HTMLButtonElement>('button[title="Show rendered"]')!
        .click();
    });
    expect(root.querySelector(".markdown-diff ins")?.textContent).toContain(
      "Later",
    );
    expect(root.querySelector(".markdown-hunk-diff")).toBeNull();
  });

  it("renders a deleted tracked Markdown file as a removal in Cumulative", async () => {
    const content = "This paragraph was removed.";
    const file: TrackedFile = {
      ...edited,
      edits: [
        {
          ...edited.edits[0]!,
          type: "edit",
          op: "delete",
          source: "codex-fileChange",
          payload: { mode: "full_content", content },
        },
      ],
    };
    await act(() => {
      render(
        <Viewer file={file} linkedFiles={[]} initialMode="cumulative" />,
        root,
      );
    });

    await joinDiffHighlight();
    expect(root.querySelector(".diff-removed")?.textContent).toContain(content);
    await act(() => {
      root
        .querySelector<HTMLButtonElement>('button[title="Show rendered"]')!
        .click();
    });

    const diff = root.querySelector(".markdown-diff");
    expect(diff?.querySelector("del")?.textContent).toBe(content);
    expect(diff?.textContent.trim()).toBe(content);
    expect(diff?.querySelector("ins")).toBeNull();
  });

  it("keeps a relative tracked key in the edit viewer without Live", async () => {
    const relative = "docs/report.md";
    const file = {
      ...edited,
      path: relative,
      edits: edited.edits.map((edit) => ({ ...edit, filePath: relative })),
    };
    await act(() => {
      render(<Viewer file={file} linkedFiles={[]} initialMode="live" />, root);
    });

    expect(tabs().map((tab) => tab.textContent)).toEqual([
      "Source",
      "Diff",
      "Cumulative",
      "Rendered",
    ]);
    expect(
      root.querySelector(".file-tree-item.selected")?.getAttribute("title"),
    ).toBe(relative);
    expect(
      root.querySelector(".content-viewer-tabs .active")?.textContent,
    ).toBe("Rendered");
    expect(root.querySelector(".edit-history")).not.toBeNull();
    expect(fetchPreview).not.toHaveBeenCalled();
  });

  it.each([
    {
      agentCwd: "/agent",
      expectedHref: `${serverEndpoints.liveFile}?tid=7&path=%2Fagent%2Fdocs%2Fnotes.txt`,
    },
    { agentCwd: undefined, expectedHref: undefined },
  ])(
    "uses the session directory $agentCwd for relative tracked documents in Rendered",
    async ({ agentCwd, expectedHref }) => {
      const relative = "docs/report.md";
      const file = {
        ...edited,
        path: relative,
        edits: edited.edits.map((edit) => ({
          ...edit,
          filePath: relative,
          payload: {
            mode: "full_content" as const,
            content: "[Notes](notes.txt)",
          },
        })),
      };
      await act(() => {
        render(
          <Viewer
            file={file}
            linkedFiles={[]}
            initialMode="rendered"
            agentCwd={agentCwd}
          />,
          root,
        );
      });

      const content = root.querySelector(".content-viewer-body .markdown")!;
      expect(content.textContent.trimEnd()).toBe("Notes");
      expect(content.querySelector("a")?.getAttribute("href")).toBe(
        expectedHref,
      );
      expect(content.querySelector(".local-file-link-inert")?.textContent).toBe(
        expectedHref === undefined ? "Notes" : undefined,
      );
      expect(fetchPreview).not.toHaveBeenCalled();
    },
  );

  it.each(["rendered", "live"] as const)(
    "collapses a cycle back to the selected document in %s view",
    async (initialMode) => {
      const content = "![cycle](cycle.md)";
      const outer = heldResponse(new Response(content));
      const cycle = heldResponse(new Response("![back](live.md)"));
      fetchPreview.mockImplementation((url) => {
        if (
          url ===
          `${serverEndpoints.liveFile}?tid=7&path=%2Fworkspace%2Fcycle.md`
        ) {
          return cycle.pending;
        }
        return outer.pending;
      });
      const file = {
        ...edited,
        edits: edited.edits.map((edit) => ({
          ...edit,
          payload: { mode: "full_content" as const, content },
        })),
      };
      await act(() => {
        render(
          <Viewer file={file} linkedFiles={[]} initialMode={initialMode} />,
          root,
        );
      });

      if (initialMode === "live") await outer.deliver();
      await cycle.deliver();
      const inner =
        '.content-viewer-body button[aria-label="Expand /workspace/live.md"]';
      await actPoll({
        description: "collapsed embed of the selected document",
        ready: () => root.querySelector(inner) !== null,
      });
      expect(root.querySelector(inner)?.getAttribute("aria-expanded")).toBe(
        "false",
      );
      expect(
        root.querySelectorAll(
          ".content-viewer-body figure.local-file-expansion",
        ),
      ).toHaveLength(1);
      expect(fetchPreview.mock.calls.map(([url]) => url)).toEqual([
        ...(initialMode === "live"
          ? [`${serverEndpoints.liveFile}?tid=7&path=%2Fworkspace%2Flive.md`]
          : []),
        `${serverEndpoints.liveFile}?tid=7&path=%2Fworkspace%2Fcycle.md`,
      ]);
      await joinSourceHighlight(
        root.querySelector("figure.local-file-expansion")!,
      );
      if (initialMode === "live") await joinSourceHighlight(root);
    },
  );

  it.each(["rendered", "live"] as const)(
    "renders file soft wraps without a line break in %s",
    async (initialMode) => {
      const content = "Wrapped prose\ncontinues here.";
      const response = heldResponse(new Response(content));
      fetchPreview.mockReturnValue(response.pending);
      const file = {
        ...edited,
        edits: edited.edits.map((edit) => ({
          ...edit,
          payload: { mode: "full_content" as const, content },
        })),
      };
      await act(() => {
        render(
          <Viewer file={file} linkedFiles={[]} initialMode={initialMode} />,
          root,
        );
      });
      if (initialMode === "live") await response.deliver();
      const selector = ".content-viewer-body .markdown p";
      await actPoll({
        description: "rendered Markdown file paragraph",
        ready: () => root.querySelector(selector) !== null,
      });
      expect(root.querySelector(selector)?.textContent).toBe(content);
      expect(root.querySelector(`${selector} br`)).toBeNull();
      if (initialMode === "live") await joinSourceHighlight(root);
    },
  );

  it("resets Markdown expansion overrides when the selected document changes", async () => {
    async function show(path: string, content: string) {
      const file: TrackedFile = {
        path,
        edits: edited.edits.map((edit) => ({
          ...edit,
          filePath: path,
          payload: { mode: "full_content", content },
        })),
      };
      await act(() => {
        render(
          <Viewer file={file} linkedFiles={[]} initialMode="rendered" />,
          root,
        );
      });
    }

    await show("/workspace/a.md", "[open](other.md)");
    const expand = root.querySelector<HTMLButtonElement>(
      'button[aria-label="Expand /workspace/other.md"]',
    )!;
    await act(() => {
      expand.click();
    });
    expect(root.querySelector(".content-viewer-body figure")).not.toBeNull();

    await show("/workspace/b.md", "![self](b.md)");
    expect(
      root
        .querySelector('button[aria-label="Expand /workspace/b.md"]')
        ?.getAttribute("aria-expanded"),
    ).toBe("false");
    expect(root.querySelector(".content-viewer-body figure")).toBeNull();
    expect(fetchPreview.mock.calls.map(([url]) => url)).toEqual([
      `${serverEndpoints.liveFile}?tid=7&path=%2Fworkspace%2Fother.md`,
    ]);
  });

  it("defaults to Live for an unlinked file with only a cancelled edit", async () => {
    const cancelled: TrackedFile = {
      ...edited,
      edits: edited.edits.map((edit) => ({ ...edit, status: "cancelled" })),
    };
    await act(() => {
      render(<Viewer file={cancelled} linkedFiles={[]} />, root);
    });

    expect(tabs().map((tab) => tab.textContent)).toEqual([
      "Source",
      "Diff",
      "Cumulative",
      "Rendered",
      "Live",
    ]);
    expect(
      tabs().find((tab) => tab.classList.contains("active"))?.textContent,
    ).toBe("Live");
    await live.deliver();
    await actPoll({
      description: "live content for the tracked file",
      ready: () => root.querySelector(".content-viewer-body h1") !== null,
    });
    expect(root.querySelector(".content-viewer-body h1")?.textContent).toBe(
      "Live preview",
    );
    expect(fetchPreview).toHaveBeenCalledExactlyOnceWith(
      `${serverEndpoints.liveFile}?tid=7&path=%2Fworkspace%2Flive.md`,
      expect.objectContaining({ cache: "no-store" }),
    );
    await joinSourceHighlight(root);
  });

  it.each(["complete", "different fragment layout"] as const)(
    "resets a partial document's expansion overrides on a %s snapshot",
    async (snapshot) => {
      const link = "[open](other.md)";
      const unrelated = "[unrelated](unrelated.md)";
      const partialEdit = (
        startLine: number,
        text: string,
      ): TrackedFile["edits"][number] => ({
        ...edited.edits[0]!,
        type: "edit",
        op: "update",
        source: "claude-bashEditDiff",
        payload: {
          mode: "hunks",
          hunks: [
            {
              oldStart: startLine,
              oldLines: 1,
              newStart: startLine,
              newLines: 1,
              lines: ["-old", `+${text}`],
            },
          ],
        },
      });
      async function show(edits: TrackedFile["edits"]) {
        await act(() => {
          render(
            <Viewer
              file={{ ...edited, edits }}
              linkedFiles={[]}
              initialMode="rendered"
            />,
            root,
          );
        });
      }
      const first = partialEdit(5, link);
      await show([first]);
      expect(
        root.querySelector(".content-viewer-body .source-gap")?.textContent,
      ).toContain("Lines 1-4");
      await act(() => {
        root
          .querySelector<HTMLButtonElement>(
            'button[aria-label="Expand /workspace/other.md"]',
          )!
          .click();
      });
      expect(root.querySelector(".content-viewer-body figure")).not.toBeNull();

      if (snapshot === "complete") {
        await show([
          first,
          {
            ...edited.edits[0]!,
            payload: {
              mode: "full_content",
              content: `${unrelated}\n\nParagraph\n\n${link}`,
            },
          },
        ]);
        expect(
          root.querySelector(".content-viewer-body .source-gap"),
        ).toBeNull();
        expect(
          root
            .querySelector(
              'button[aria-label="Expand /workspace/unrelated.md"]',
            )
            ?.getAttribute("aria-expanded"),
        ).toBe("false");
      } else {
        await show([partialEdit(3, link)]);
        expect(
          root.querySelector(".content-viewer-body .source-gap")?.textContent,
        ).toContain("Lines 1-2");
      }
      expect(
        root
          .querySelector('button[aria-label="Expand /workspace/other.md"]')
          ?.getAttribute("aria-expanded"),
      ).toBe("false");
      expect(root.querySelector(".content-viewer-body figure")).toBeNull();
      expect(fetchPreview.mock.calls.map(([url]) => url)).toEqual([
        `${serverEndpoints.liveFile}?tid=7&path=%2Fworkspace%2Fother.md`,
      ]);
    },
  );

  it("renders only the Live tab and preview for a file without edits", async () => {
    await act(() => {
      render(<Viewer linkedFiles={linkedPaths} initialMode="live" />, root);
    });

    expect(tabs().map((tab) => tab.textContent)).toEqual(["Live"]);
    expect(root.querySelector(".edit-history")).toBeNull();
    await live.deliver();
    await actPoll({
      description: "rendered Live preview",
      ready: () => root.querySelector(".content-viewer-body h1") !== null,
    });
    expect(
      root.querySelector(".content-viewer-tabs > :not(button)"),
    ).toBeNull();
    expect(root.querySelector(".content-viewer-body h1")?.textContent).toBe(
      "Live preview",
    );
    await joinSourceHighlight(root);
  });

  it.each([
    ["linked", linkedPaths],
    ["unlinked", []],
  ] as const)(
    "offers Live alongside edit tabs for a %s file",
    async (_, linkedFiles) => {
      await act(() => {
        render(
          <Viewer
            file={edited}
            linkedFiles={linkedFiles}
            initialMode="source"
          />,
          root,
        );
      });

      expect(tabs().map((tab) => tab.textContent)).toEqual([
        "Source",
        "Diff",
        "Cumulative",
        "Rendered",
        "Live",
      ]);
      expect(fetchPreview).not.toHaveBeenCalled();
      expect(root.querySelector(".edit-history")).not.toBeNull();

      await actPoll({
        description: "highlighted edit source",
        ready: () =>
          root.querySelector(".source-line span[style*='color']") !== null,
      });
      await act(() => {
        tabs()
          .find((tab) => tab.textContent === "Live")!
          .click();
      });

      expect(fetchPreview).toHaveBeenCalledExactlyOnceWith(
        `${serverEndpoints.liveFile}?tid=7&path=%2Fworkspace%2Flive.md`,
        expect.objectContaining({ cache: "no-store" }),
      );
      await live.deliver();
      await actPoll({
        description: "rendered Live preview",
        ready: () => root.querySelector(".content-viewer-body h1") !== null,
      });
      expect(root.querySelector(".content-viewer-body h1")?.textContent).toBe(
        "Live preview",
      );
      await joinSourceHighlight(root);
    },
  );
});

describe("fileViewerModeForSelection", () => {
  const modes = ["source", "diff", "cumulative", "rendered", "live"] as const;

  it.each([undefined, ...modes])(
    "selects Live for a file without edits from %s",
    (previous) => {
      expect(fileViewerModeForSelection(previous, path, false, true)).toBe(
        "live",
      );
    },
  );

  it.each([
    ["/workspace/edited.md", "rendered"],
    ["/workspace/edited.txt", "source"],
  ])("selects the default for %s without a previous mode", (nextPath, mode) => {
    expect(fileViewerModeForSelection(undefined, nextPath, true, true)).toBe(
      mode,
    );
  });

  it.each(modes)("preserves %s for a file with edits", (previous) => {
    expect(fileViewerModeForSelection(previous, path, true, true)).toBe(
      previous,
    );
  });
});
