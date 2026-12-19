import { applyPatch, structuredPatch } from "diff";
import { composeHunks } from "./composeHunks";
import { describe, expect, it } from "vitest";
import {
  applyHunksExact,
  headerStart,
  hunkFromHeaderCoordinates,
  hunkHeaderStarts,
  parseApplyPatchSections,
  parsePatchHunksFromText,
  parseUnifiedHunks,
  toUnifiedPatch,
  type PatchHunk,
} from "./patches";

describe("hunk coordinates", () => {
  it.each([
    {
      oldStart: 0,
      oldLines: 0,
      newStart: 1,
      newLines: 1,
      lines: ["+x"],
      internal: [1, 1],
    },
    {
      oldStart: 1,
      oldLines: 0,
      newStart: 2,
      newLines: 1,
      lines: ["+x"],
      internal: [2, 2],
    },
    {
      oldStart: 2,
      oldLines: 1,
      newStart: 1,
      newLines: 0,
      lines: ["-x"],
      internal: [2, 2],
    },
    {
      oldStart: 2,
      oldLines: 1,
      newStart: 3,
      newLines: 1,
      lines: ["-x", "+y"],
      internal: [2, 3],
    },
  ])(
    "round-trips -$oldStart,$oldLines +$newStart,$newLines",
    ({ internal, ...header }) => {
      const hunk = hunkFromHeaderCoordinates(header);
      expect(hunk).toEqual({
        ...header,
        oldStart: internal[0],
        newStart: internal[1],
      });
      expect(headerStart(hunk.oldStart, hunk.oldLines)).toBe(header.oldStart);
      expect(headerStart(hunk.newStart, hunk.newLines)).toBe(header.newStart);
    },
  );

  it("uses jsdiff coordinates for a numbered insertion header", () => {
    expect(parseUnifiedHunks("@@ -1,0 +2 @@\n+middle\n")).toEqual([
      {
        oldStart: 2,
        oldLines: 0,
        newStart: 2,
        newLines: 1,
        lines: ["+middle"],
      },
    ]);
  });

  it("retains the unified insertion header when serializing", () => {
    const patchText = "*** Update File: example.txt\n@@ -1,0 +2 @@\n+middle\n";
    expect(toUnifiedPatch(patchText)).toBe(
      "--- a/example.txt\n+++ b/example.txt\n@@ -1,0 +2,1 @@\n+middle\n",
    );
  });
  it("preserves the legacy placement of an unnumbered insertion", () => {
    const patchText = "*** Update File: example.txt\n@@\n+added";
    const [hunk] = parsePatchHunksFromText(patchText)!;
    expect(hunk?.oldStart).toBe(1);
    expect(hunkHeaderStarts(hunk!).oldStart).toBe(1);
    const unified = toUnifiedPatch(patchText)!;
    expect(unified).toContain("@@ -1,0 +1,1 @@");
    expect(applyPatch("first\nlast\n", unified)).toBe("first\nadded\nlast\n");
  });
  it("composes an unnumbered insertion and replacement at their legacy positions", () => {
    const insertion = parsePatchHunksFromText("@@\n+tail")!;
    const replacement = parsePatchHunksFromText("@@\n-base\n+changed")!;
    expect(
      composeHunks(insertion, replacement).map((hunk) => hunk.lines),
    ).toEqual([["+changed"]]);
  });
});

describe("patches", () => {
  it("parses multi-file apply_patch sections with add/update/delete ops", () => {
    const patchText = [
      "*** Begin Patch",
      "*** Add File: docs/new.md",
      "+# New doc",
      "+",
      "+Body",
      "*** Update File: docs/existing.md",
      "@@ -1,2 +1,2 @@",
      "-old line",
      "+new line",
      " keep",
      "*** Delete File: docs/removed.md",
      "*** End Patch",
      "",
    ].join("\n");

    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(3);
    expect(sections[0]).toMatchObject({
      path: "docs/new.md",
      op: "add",
      addedContent: "# New doc\n\nBody\n",
    });
    expect(sections[1]).toMatchObject({
      path: "docs/existing.md",
      op: "update",
    });
    expect(sections[2]).toMatchObject({
      path: "docs/removed.md",
      op: "delete",
    });
  });

  it("keeps per-file patch text for markdown updates", () => {
    const patchText = [
      "*** Begin Patch",
      "*** Update File: docs/one.md",
      "@@ -1 +1 @@",
      "-old one",
      "+new one",
      "*** Update File: docs/two.md",
      "@@ -1 +1 @@",
      "-old two",
      "+new two",
      "*** End Patch",
      "",
    ].join("\n");

    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(2);
    expect(sections[0]?.patchText).toContain("docs/one.md");
    expect(sections[0]?.patchText).not.toContain("docs/two.md");
    expect(sections[1]?.patchText).toContain("docs/two.md");
    expect(parsePatchHunksFromText(sections[0]!.patchText)).not.toBeNull();
    expect(parsePatchHunksFromText(sections[1]!.patchText)).not.toBeNull();
  });

  it("preserves literal a/ prefixes in Begin Patch file paths", () => {
    const patchText = [
      "*** Begin Patch",
      "*** Update File: a/docs/readme.md",
      "@@ -1 +1 @@",
      "-old",
      "+new",
      "*** End Patch",
      "",
    ].join("\n");

    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(1);
    expect(sections[0]?.path).toBe("a/docs/readme.md");
  });

  it("converts single update apply_patch section to unified diff", () => {
    const patchText = [
      "*** Update File: src/app.ts",
      "@@ -1,1 +1,1 @@",
      "-const a = 1;",
      "+const a = 2;",
      "",
    ].join("\n");
    const unified = toUnifiedPatch(patchText);
    expect(unified).toContain("--- a/src/app.ts");
    expect(unified).toContain("+++ b/src/app.ts");
    expect(unified).toContain("@@ -1,1 +1,1 @@");
  });

  it("strips timestamp suffixes from unified diff file headers", () => {
    const patchText = [
      "--- a/docs/readme.md\t2026-04-26 00:00:00 +0000",
      "+++ b/docs/readme.md\t2026-04-26 00:00:00 +0000",
      "@@ -1 +1 @@",
      "-old",
      "+new",
      "",
    ].join("\n");

    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(1);
    expect(sections[0]).toMatchObject({
      path: "docs/readme.md",
      op: "update",
    });
  });

  it("strips space-separated timestamps from unified diff file headers", () => {
    const patchText = [
      "--- a/docs/readme.md 2026-04-26 00:00:00 +0000",
      "+++ b/docs/readme.md 2026-04-26 00:00:00 +0000",
      "@@ -1 +1 @@",
      "-old",
      "+new",
      "",
    ].join("\n");

    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(1);
    expect(sections[0]).toMatchObject({
      path: "docs/readme.md",
      op: "update",
    });
  });

  it("keeps date-like filename suffixes in unified diff headers", () => {
    const patchText = [
      "--- a/reports/build 2026-04-26",
      "+++ b/reports/build 2026-04-26",
      "@@ -1 +1 @@",
      "-old",
      "+new",
      "",
    ].join("\n");

    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(1);
    expect(sections[0]).toMatchObject({
      path: "reports/build 2026-04-26",
      op: "update",
    });
  });

  it("does not split section on removed lines that start with three dashes", () => {
    const patchText = [
      "--- a/docs/readme.md",
      "+++ b/docs/readme.md",
      "@@ -1,2 +1,2 @@",
      "---- heading",
      "+### heading",
      " context",
      "",
    ].join("\n");

    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(1);
    expect(sections[0]?.path).toBe("docs/readme.md");
    const hunks = parsePatchHunksFromText(sections[0]!.patchText);
    expect(hunks).not.toBeNull();
    expect(hunks?.[0]?.lines).toContain("---- heading");
    expect(hunks?.[0]?.lines).toContain("+### heading");
  });

  it("parses non-git multi-file unified diff headers as separate sections", () => {
    const patchText = [
      "--- docs/one.md",
      "+++ docs/one.md",
      "@@ -1 +1 @@",
      "-old one",
      "+new one",
      "--- docs/two.md",
      "+++ docs/two.md",
      "@@ -1 +1 @@",
      "-old two",
      "+new two",
      "",
    ].join("\n");

    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(2);
    expect(sections[0]).toMatchObject({ path: "docs/one.md", op: "update" });
    expect(sections[1]).toMatchObject({ path: "docs/two.md", op: "update" });
  });

  it("parses old/new-labeled non-git multi-file unified diffs as separate sections", () => {
    const patchText = [
      "--- old/docs/one.md",
      "+++ new/docs/one.md",
      "@@ -1 +1 @@",
      "-old one",
      "+new one",
      "--- old/docs/two.md",
      "+++ new/docs/two.md",
      "@@ -1 +1 @@",
      "-old two",
      "+new two",
      "",
    ].join("\n");

    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(2);
    expect(sections[0]).toMatchObject({
      path: "new/docs/one.md",
      op: "update",
    });
    expect(sections[1]).toMatchObject({
      path: "new/docs/two.md",
      op: "update",
    });
  });

  it("keeps removed line content that serializes as exactly '--- '", () => {
    const patchText = [
      "--- a/docs/readme.md",
      "+++ b/docs/readme.md",
      "@@ -1,2 +1,2 @@",
      "-title",
      "--- ",
      "+title",
      "+content",
      "",
    ].join("\n");

    const hunks = parsePatchHunksFromText(patchText);
    expect(hunks).not.toBeNull();
    expect(hunks?.[0]?.lines).toContain("--- ");
    expect(hunks?.[0]?.lines).toContain("+content");
  });

  it("does not split unified section on header-like hunk payload lines", () => {
    const patchText = [
      "--- a/docs/readme.md",
      "+++ b/docs/readme.md",
      "@@ -1 +1 @@",
      "--- a",
      "+++ b",
      "",
    ].join("\n");

    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(1);
    expect(sections[0]?.path).toBe("docs/readme.md");
    const hunks = parsePatchHunksFromText(sections[0]!.patchText);
    expect(hunks).not.toBeNull();
    expect(hunks?.[0]?.lines).toContain("--- a");
    expect(hunks?.[0]?.lines).toContain("+++ b");
  });

  it("rejects matched hunks with unexpected trailing payload", () => {
    const patchText = [
      "--- a/docs/readme.md",
      "+++ b/docs/readme.md",
      "@@ -1,1 +1,1 @@",
      "-old",
      "+new",
      "*unexpected trailing payload",
      "",
    ].join("\n");

    expect(parsePatchHunksFromText(patchText)).toBeNull();
    expect(parseUnifiedHunks(patchText)).toBeNull();
  });

  it("rejects matched hunks with header-like trailing payload", () => {
    const patchText = [
      "--- a/docs/readme.md",
      "+++ b/docs/readme.md",
      "@@ -1,1 +1,1 @@",
      "-old",
      "+new",
      "--- sneaky trailing payload",
      "",
    ].join("\n");

    expect(parsePatchHunksFromText(patchText)).toBeNull();
    expect(parseUnifiedHunks(patchText)).toBeNull();
  });

  it("does not treat fake trailing header pairs as a new section", () => {
    const patchText = [
      "--- a/docs/readme.md",
      "+++ b/docs/readme.md",
      "@@ -1,1 +1,1 @@",
      "-old",
      "+new",
      "--- fake trailing payload",
      "+++ fake trailing payload",
      "",
    ].join("\n");

    expect(parsePatchHunksFromText(patchText)).toBeNull();
    expect(parseUnifiedHunks(patchText)).toBeNull();
    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(1);
    expect(sections[0]).toMatchObject({
      path: "docs/readme.md",
      op: "update",
    });
  });

  it("does not treat non-timestamp tab headers as new unified sections", () => {
    const patchText = [
      "--- a/docs/readme.md",
      "+++ b/docs/readme.md",
      "@@ -1,1 +1,1 @@",
      "-old",
      "+new",
      "--- fake\tpayload",
      "+++ fake\tpayload",
      "",
    ].join("\n");

    expect(parsePatchHunksFromText(patchText)).toBeNull();
    expect(parseUnifiedHunks(patchText)).toBeNull();
    const sections = parseApplyPatchSections(patchText);
    expect(sections).toHaveLength(1);
    expect(sections[0]).toMatchObject({
      path: "docs/readme.md",
      op: "update",
    });
    expect(sections[0]?.patchText).not.toContain("--- fake\tpayload");
  });
});

const noNewline = "\\ No newline at end of file";

it("reconstructs a unified add with a CRLF-framed EOF marker and keeps the content CR", () => {
  const [section] = parseApplyPatchSections(
    [
      "--- /dev/null",
      "+++ b/guide.md",
      "@@ -0,0 +1 @@",
      "+new",
      noNewline,
      "",
    ].join("\r\n"),
  );
  expect(section?.addedContent).toBe("new\r");
});

it("strips both CR terminators from a native add row", () => {
  const [section] = parseApplyPatchSections(
    "*** Begin Patch\n*** Add File: guide.md\n+new\r\r\n*** End Patch",
  );
  expect(section?.addedContent).toBe("new\n");
});

describe("parseUnifiedHunks", () => {
  it("keeps EOF markers and header-like rows inside a counted hunk", () => {
    expect(
      parseUnifiedHunks(
        ["@@ -1 +1 @@", "-old", noNewline, "+++ x", noNewline].join("\n"),
      ),
    ).toEqual([
      {
        oldStart: 1,
        oldLines: 1,
        newStart: 1,
        newLines: 1,
        lines: ["-old", noNewline, "+++ x", noNewline],
      },
    ]);
  });

  it("rejects an unpositioned header", () => {
    expect(parseUnifiedHunks("@@\n-old\n+new")).toBeNull();
  });
});

describe("apply_patch added content", () => {
  it("uses LF for each line of a native add", () => {
    const patch =
      "*** Begin Patch\r\n*** Add File: x\r\n+a\r\n+b\r\n*** End Patch";
    expect(parseApplyPatchSections(patch)[0]?.addedContent).toBe("a\nb\n");
  });

  it.each([
    ["+++ looks like header", "++ looks like header\n"],
    ["+last\n" + noNewline, "last"],
  ])("extracts a unified add with payload %j", (payload, content) => {
    const patch = "--- /dev/null\n+++ b/x\n@@ -0,0 +1 @@\n" + payload;
    expect(parseApplyPatchSections(patch)[0]?.addedContent).toBe(content);
  });
});

describe("applyHunksExact", () => {
  function hunksBetween(before: string, after: string) {
    return structuredPatch("", "", before, after, undefined, undefined, {
      context: 3,
    }).hunks;
  }

  it("replays every ordered pair of documents generated by jsdiff", () => {
    const lines = Array.from({ length: 12 }, (_, i) => `line ${i + 1}`);
    const variants = [lines];
    for (const index of [0, 6, 11]) {
      const changed = [...lines];
      changed.splice(index, 1, "changed");
      const inserted = [...lines];
      inserted.splice(index === 11 ? lines.length : index, 0, "inserted");
      const deleted = [...lines];
      deleted.splice(index, 1);
      variants.push(changed, inserted, deleted);
    }
    const documents = [
      "",
      "x",
      "x\n",
      "a\nb\n",
      "a\nb",
      "a\r\nb\r\n",
      ...variants.flatMap((rows) => [rows.join("\n"), rows.join("\n") + "\n"]),
    ];
    for (const before of documents) {
      for (const after of documents) {
        expect(
          applyHunksExact(before, hunksBetween(before, after)),
          `replay ${JSON.stringify(before)} to ${JSON.stringify(after)}`,
        ).toBe(after);
      }
    }
  });

  it("replaces an unterminated line when both EOF markers are present", () => {
    expect(applyHunksExact("old", hunksBetween("old", "new"))).toBe("new");
  });

  function replacement(overrides: Partial<PatchHunk> = {}): PatchHunk {
    return {
      oldStart: 1,
      oldLines: 1,
      newStart: 1,
      newLines: 1,
      lines: ["-old", "+new"],
      ...overrides,
    };
  }

  it.each([
    ["missing old-side EOF marker", "old", [replacement()]],
    [
      "a marker before the final old row",
      "old\ntail",
      [
        replacement({
          oldLines: 2,
          newLines: 2,
          lines: ["-old", noNewline, "+new", " tail", noNewline],
        }),
      ],
    ],
    [
      "an old-side marker on an LF-terminated document",
      "old\n",
      [replacement({ lines: ["-old", noNewline, "+new"] })],
    ],
    [
      "an insertion after an unterminated line",
      "old",
      [replacement({ oldStart: 2, oldLines: 0, newStart: 2, lines: ["+new"] })],
    ],
    [
      "a hunk past the end",
      "old\n",
      [replacement({ oldStart: 3, newStart: 3 })],
    ],
    ["overlapping hunks", "old\n", [replacement(), replacement()]],
    [
      "out-of-order hunks",
      "old\nold\n",
      [replacement({ oldStart: 2, newStart: 2 }), replacement()],
    ],
    ["a context mismatch", "old\n", [replacement({ lines: [" wrong"] })]],
    ["a row count mismatch", "old\n", [replacement({ newLines: 2 })]],
    [
      "a new start inconsistent with the running delta",
      "old\nold\n",
      [
        replacement({ oldLines: 0, lines: ["+inserted"] }),
        replacement({ oldStart: 2, newStart: 2 }),
      ],
    ],
  ] as const)("rejects %s", (_label, before, hunks) => {
    expect(applyHunksExact(before, [...hunks])).toBeNull();
  });
});
