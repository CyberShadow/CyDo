import { describe, expect, it } from "vitest";
import {
  decodeApplyPatchInput,
  fileDiffSourceFromChange,
  fileEditPayloadFromNormalizedChange,
  getApplyPatchFileChanges,
  getBashEditDiffFileChanges,
  parseCodexFileChanges,
} from "./fileChanges";
import { InputFields } from "./inputFields";
import type { PatchHunk } from "./patches";

describe("fileChanges", () => {
  it("keeps non-protocol codex fileChange rows unparsed", () => {
    const input = {
      changes: [
        { path: "docs/one.md", kind: { type: "add" }, diff: "# One" },
        {
          file_path: "docs/two.md",
          kind: { type: "update" },
          diff: "@@ -1 +1 @@\n-old\n+new",
        },
      ],
    };
    const parsed = parseCodexFileChanges(input);
    expect(parsed.unparsed).toEqual([input.changes[1]]);
    expect(parsed.changes).toHaveLength(1);
    expect(parsed.changes[0]).toMatchObject({ path: "docs/one.md", op: "add" });
  });

  it("maps add/update/delete kind.type values", () => {
    const input = {
      changes: [
        { path: "a.txt", kind: { type: "add" }, diff: "new" },
        {
          path: "b.txt",
          kind: { type: "update" },
          diff: "@@ -1 +1 @@\n-old\n+new",
        },
        { path: "c.txt", kind: { type: "delete" }, diff: "old" },
      ],
    };
    const parsed = parseCodexFileChanges(input);
    expect(parsed.changes.map((c) => c.op)).toEqual([
      "add",
      "update",
      "delete",
    ]);
  });

  it("builds file edit payloads for add/update/delete normalized changes", () => {
    expect(
      fileEditPayloadFromNormalizedChange({
        path: "docs/new.md",
        op: "add",
        label: "Add",
        content: "# hello",
        raw: {},
      }),
    ).toEqual({ mode: "full_content", content: "# hello" });

    expect(
      fileEditPayloadFromNormalizedChange({
        path: "docs/old.md",
        op: "delete",
        label: "Delete",
        content: "old text",
        raw: {},
      }),
    ).toEqual({ mode: "full_content", content: "old text" });

    expect(
      fileEditPayloadFromNormalizedChange({
        path: "docs/update.md",
        op: "update",
        label: "Patch",
        patchHunks: [
          {
            oldStart: 1,
            oldLines: 1,
            newStart: 1,
            newLines: 1,
            lines: ["-old", "+new"],
          },
        ],
        raw: {},
      }),
    ).toEqual({
      mode: "hunks",
      hunks: [
        {
          oldStart: 1,
          oldLines: 1,
          newStart: 1,
          newLines: 1,
          lines: ["-old", "+new"],
        },
      ],
    });
  });

  it.each([
    {
      input: { input: "a", patchText: "b", patch: "c", diff: "d" },
      selected: "a",
    },
    {
      input: { input: "  ", patchText: "b", patch: "c", diff: "d" },
      selected: "b",
    },
    { input: { patch: "c", diff: "d" }, selected: "c" },
    { input: { diff: "d" }, selected: "d" },
    { input: {}, selected: undefined },
  ])(
    "selects the first nonblank patch alias ($selected)",
    ({ input, selected }) => {
      expect(decodeApplyPatchInput(new InputFields(input))?.patchText).toBe(
        selected,
      );
    },
  );

  it("normalizes apply_patch sections into per-file file changes", () => {
    const input = {
      input: [
        "*** Begin Patch",
        "*** Add File: docs/new.md",
        "+# New",
        "*** Update File: docs/existing.md",
        "@@ heading",
        "-old",
        "+new",
        "*** Delete File: docs/removed.md",
        "*** End Patch",
        "",
      ].join("\n"),
    };
    const changes = getApplyPatchFileChanges(input);
    expect(changes).toHaveLength(3);
    expect(changes[0]).toMatchObject({
      path: "docs/new.md",
      op: "add",
      content: "# New\n",
    });
    expect(changes[1]).toMatchObject({
      path: "docs/existing.md",
      op: "update",
    });
    expect(changes[2]).toMatchObject({
      path: "docs/removed.md",
      op: "delete",
    });
    expect(changes[2]).not.toHaveProperty("content");
    expect(fileEditPayloadFromNormalizedChange(changes[2]!)).toEqual({
      mode: "none",
    });
  });
});

describe("fileDiffSourceFromChange", () => {
  const hunks: PatchHunk[] = [
    {
      oldStart: 1,
      oldLines: 1,
      newStart: 1,
      newLines: 1,
      lines: ["-old", "+new"],
    },
  ];
  const patchText = "@@ -1 +1 @@\n-old\n+new";

  it.each([
    ["docs/new.md", "# New"],
    ["src/new.ts", "export const count = 1;"],
    ["empty.md", ""],
    ["empty.svg", ""],
    ["empty.txt", ""],
  ])("uses content for a Codex add of %s", (path, diff) => {
    const {
      changes: [change],
    } = parseCodexFileChanges({
      changes: [{ path, kind: { type: "add" }, diff }],
    });

    expect(fileDiffSourceFromChange(change!, false)).toEqual({
      kind: "content",
      content: diff,
    });
  });

  it("uses the before and empty after texts for a Codex delete", () => {
    const {
      changes: [change],
    } = parseCodexFileChanges({
      changes: [
        { path: "docs/old.md", kind: { type: "delete" }, diff: "# Old" },
      ],
    });

    expect(fileEditPayloadFromNormalizedChange(change!)).toEqual({
      mode: "full_content",
      content: "# Old",
    });
    expect(fileDiffSourceFromChange(change!, false)).toEqual({
      kind: "texts",
      oldText: "# Old",
      newText: "",
    });
  });

  it.each(["empty.md", "empty.svg", "empty.txt"])(
    "omits a preview for a Codex delete of %s",
    (path) => {
      const {
        changes: [change],
      } = parseCodexFileChanges({
        changes: [{ path, kind: { type: "delete" }, diff: "" }],
      });

      expect(fileDiffSourceFromChange(change!, false)).toBeNull();
    },
  );

  it("uses line-numbered hunks for a Codex patch update", () => {
    const {
      changes: [change],
    } = parseCodexFileChanges({
      changes: [
        { path: "docs/guide.md", kind: { type: "update" }, diff: patchText },
      ],
    });

    expect(fileEditPayloadFromNormalizedChange(change!)).toEqual({
      mode: "hunks",
      hunks,
    });
    expect(fileDiffSourceFromChange(change!, false)).toEqual({
      kind: "hunks",
      hunks,
    });
  });

  it("uses unpositioned chunks for a native update and preserves raw text on request", () => {
    const nativeText = "*** Update File: docs/guide.md\n@@ heading\n-old\n+new";
    const [change] = getApplyPatchFileChanges({
      input: `*** Begin Patch
${nativeText}
*** End Patch`,
    });
    const chunks = [
      { context: "heading", lines: ["-old", "+new"], endOfFile: false },
    ];

    expect(fileEditPayloadFromNormalizedChange(change!)).toEqual({
      mode: "chunks",
      chunks,
    });
    expect(change?.patchChunks).toEqual(chunks);
    expect(change?.patchHunks).toBeUndefined();
    expect(fileDiffSourceFromChange(change!, true)).toEqual({
      kind: "patch",
      patchText: nativeText,
      hunks: chunks,
    });
    expect(fileDiffSourceFromChange(change!, false)).toEqual({
      kind: "hunks",
      hunks: chunks,
    });
  });

  it.each([
    ["update", "--- a/guide.md\n+++ b/guide.md", patchText, hunks],
    [
      "delete",
      "--- a/guide.md\n+++ /dev/null",
      "@@ -1 +0,0 @@\n-old",
      [{ oldStart: 1, oldLines: 1, newStart: 1, newLines: 0, lines: ["-old"] }],
    ],
  ])(
    "keeps positioned hunks for a unified %s",
    (op, headers, body, expected) => {
      const text = `${headers}
${body}`;
      const [change] = getApplyPatchFileChanges({ input: text });
      expect(change).toMatchObject({ op, patchHunks: expected });
      expect(fileEditPayloadFromNormalizedChange(change!)).toEqual({
        mode: "hunks",
        hunks: expected,
      });
      expect(fileDiffSourceFromChange(change!, true)).toEqual({
        kind: "patch",
        patchText: text,
        hunks: expected,
      });
    },
  );

  describe.each([
    {
      format: "native",
      prefix: "*** Begin Patch\n",
      header: "*** Delete File: docs/old.md",
      suffix: "\n*** End Patch",
    },
    {
      format: "unified",
      prefix:
        "diff --git a/docs/old.md b/docs/old.md\ndeleted file mode 100644\n",
      header: "--- a/docs/old.md\n+++ /dev/null",
      suffix: "",
    },
  ])("$format apply_patch deletion", ({ prefix, header, suffix }) => {
    it.each([
      { scenario: "header only", body: "" },
      { scenario: "blank LF lines", body: "\n\n" },
      { scenario: "blank CRLF lines", body: "\n\n", eol: "\r\n" },
      {
        scenario: "blank-separated hunks",
        body: "\n@@ -1 +0,0 @@\n-first\n\n@@ -3 +1,0 @@\n-third",
        preview: true,
      },
      {
        scenario: "malformed hunk",
        body: "\n@@ -1 +0,0 @@\n*invalid hunk line",
        preview: true,
      },
      {
        scenario: "body without a hunk header",
        body: "\n-removed text",
        preview: true,
      },
    ])("handles $scenario", ({ body, eol = "\n", preview }) => {
      const patchText = header + body;
      const [change] = getApplyPatchFileChanges({
        input: (prefix + patchText + suffix).replaceAll("\n", eol),
      });

      expect(change).toMatchObject({ op: "delete", path: "docs/old.md" });
      expect(fileDiffSourceFromChange(change!, true)).toEqual(
        preview ? { kind: "patch", patchText, hunks: null } : null,
      );
    });
  });

  it("retains the per-file patch for a unified addition with an unextracted body", () => {
    const patchText =
      "--- /dev/null\n+++ b/x\n@@ -0,0 +1 @@\n+++ looks like header\n\n";
    const [change] = getApplyPatchFileChanges({
      input: "diff --git a/x b/x\nnew file mode 100644\n" + patchText,
    });

    expect(change).toMatchObject({ op: "add", path: "x" });
    expect(fileEditPayloadFromNormalizedChange(change!)).toEqual({
      mode: "none",
    });
    expect(fileDiffSourceFromChange(change!, true)).toEqual({
      kind: "patch",
      patchText,
      hunks: null,
    });
  });

  it("keeps a header-only unified addition unparsed", () => {
    const patchText = "--- /dev/null\n+++ b/x\n";
    const [change] = getApplyPatchFileChanges({ input: patchText });

    expect(change).toMatchObject({ op: "add", path: "x" });
    expect(fileEditPayloadFromNormalizedChange(change!)).toEqual({
      mode: "none",
    });
    expect(fileDiffSourceFromChange(change!, true)).toEqual({
      kind: "patch",
      patchText,
      hunks: null,
    });
  });

  it("uses the hunks supplied by a Bash edit-diff", () => {
    const [change] = getBashEditDiffFileChanges({
      files: [{ filePath: "docs/guide.md", hunks }],
      moreFiles: 0,
    });

    expect(fileDiffSourceFromChange(change!, false)).toEqual({
      kind: "hunks",
      hunks,
    });
  });

  it("normalizes the Bash hunk for appending to an empty file", () => {
    const [change] = getBashEditDiffFileChanges({
      files: [
        {
          filePath: "example.txt",
          hunks: [
            {
              oldStart: 0,
              oldLines: 0,
              newStart: 1,
              newLines: 1,
              lines: ["+x"],
            },
          ],
        },
      ],
      moreFiles: 0,
    });
    expect(change?.patchHunks).toEqual([
      { oldStart: 1, oldLines: 0, newStart: 1, newLines: 1, lines: ["+x"] },
    ]);
  });

  it("normalizes the empty side of a Bash deletion", () => {
    const deletedHunks = [
      { oldStart: 1, oldLines: 1, newStart: 0, newLines: 0, lines: ["-# Old"] },
    ];
    const [change] = getBashEditDiffFileChanges({
      files: [{ filePath: "docs/old.md", deleted: true, hunks: deletedHunks }],
      moreFiles: 0,
    });
    expect(fileDiffSourceFromChange(change!, false)).toEqual({
      kind: "hunks",
      hunks: [
        {
          oldStart: 1,
          oldLines: 1,
          newStart: 1,
          newLines: 0,
          lines: ["-# Old"],
        },
      ],
    });
  });

  it("falls back to patch text when there are no parsed hunks", () => {
    expect(
      fileDiffSourceFromChange(
        {
          path: "docs/guide.md",
          op: "update",
          label: "Patch",
          patchText,
          raw: {},
        },
        false,
      ),
    ).toEqual({ kind: "patch", patchText, hunks: null });
  });

  it("uses full content for a Codex update without a patch", () => {
    const diff = "# Replacement";
    const {
      changes: [change],
    } = parseCodexFileChanges({
      changes: [{ path: "docs/guide.md", kind: { type: "update" }, diff }],
    });

    expect(fileDiffSourceFromChange(change!, false)).toEqual({
      kind: "content",
      content: diff,
    });
  });
});
