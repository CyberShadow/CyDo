import { describe, expect, it } from "vitest";
import { hunksToOps } from "../lib/composeHunks";
import { reduceMessage } from "../sessionReducer";
import { fixtureEventStream } from "../testing/isolatedEventFixtures";
import { makeTaskState, type TaskState } from "../types";
import {
  applyPatchChanges,
  fileEditPayloadFromNormalizedChange,
} from "../lib/fileChanges";
import {
  applyHunksExact,
  isPositionedList,
  type PatchHunk,
} from "../lib/patches";
import type { Block, FileEdit, TrackedFile } from "../types";
import bashEditDiff from "../testFixtures/claude-bash-edit-diff.json";
import {
  cumulativeDiffThrough,
  editDiffSource,
  resolveFileContent,
} from "./FileViewer";

const path = "/workspace/example.md";
const bashPath = "/workspace/example.txt";

function reduceBashEdits(edits: PatchHunk[][], base?: string) {
  const stamp = fixtureEventStream("claude");
  let state: TaskState = { ...makeTaskState(1), configuredDriver: "claude" };
  if (base !== undefined) {
    state = reduceMessage(
      state,
      ...stamp({
        type: "item/started",
        item_type: "tool_use",
        item_id: "write",
        name: "Write",
        input: { file_path: bashPath, content: base },
      }),
    );
    state = reduceMessage(
      state,
      ...stamp({
        type: "item/result",
        item_id: "write",
        content: [],
        is_error: false,
      }),
    );
  }
  for (const [index, hunks] of edits.entries()) {
    const item_id = `bash-${index}`;
    state = reduceMessage(
      state,
      ...stamp({
        type: "item/started",
        item_type: "tool_use",
        item_id,
        name: "Bash",
        input: {
          command:
            index === 0
              ? "sed -i '1a middle' example.txt"
              : "sed -i '4s/old/new/' example.txt",
        },
      }),
    );
    state = reduceMessage(
      state,
      ...stamp({
        type: "item/result",
        item_id,
        content: [],
        is_error: false,
        tool_result: {
          bashEditDiff: {
            files: [{ filePath: bashPath, hunks }],
            moreFiles: 0,
          },
        },
      }),
    );
  }
  const file = state.trackedFiles.get(bashPath)!;
  return {
    file,
    resolved: resolveFileContent(file, state.blocks, state.itemIdMap)!,
  };
}

const insertion = {
  oldStart: 2,
  oldLines: 0,
  newStart: 2,
  newLines: 1,
  lines: ["+inserted"],
};

const bashInsertion = { ...insertion, oldStart: 1, lines: ["+middle"] };

function edit(toolUseId: string, fields: Partial<FileEdit>): FileEdit {
  return {
    toolUseId,
    messageId: "message",
    filePath: path,
    type: "edit",
    op: "update",
    status: "applied",
    source: "codex-fileChange",
    ...fields,
  };
}

function add(content: string): FileEdit {
  return edit("add", {
    type: "write",
    op: "add",
    payload: { mode: "full_content", content },
  });
}

function bash(toolUseId: string, hunks: PatchHunk[]): FileEdit {
  return edit(toolUseId, {
    source: "claude-bashEditDiff",
    payload: { mode: "hunks", hunks },
  });
}

function block(itemId: string, input: object, toolResult: object): Block {
  return {
    itemId,
    type: "tool_use",
    text: "",
    completed: true,
    creationOrder: 0,
    input,
    result: { toolUseId: itemId, content: "", toolResult },
  };
}

function resolve(edits: FileEdit[], blocks: Block[] = []) {
  const file: TrackedFile = { path, edits };
  const result = resolveFileContent(
    file,
    new Map(blocks.map((b) => [b.itemId, b])),
    new Map(),
  )!;
  return {
    ...result,
    through: (index: number) =>
      cumulativeDiffThrough(file, result.resolved, index),
  };
}

function replacement(before: string, after: string): PatchHunk[] {
  return [
    {
      oldStart: 1,
      oldLines: 1,
      newStart: 1,
      newLines: 1,
      lines: [`-${before}`, `+${after}`],
    },
  ];
}

const pathOnlyDelete = edit("delete", {
  op: "delete",
  source: "codex-apply_patch-history",
  payload: fileEditPayloadFromNormalizedChange(
    applyPatchChanges(
      `*** Begin Patch\n*** Delete File: ${path}\n*** End Patch`,
    )[0]!,
  ),
});

it("includes a Claude Write creation with an empty structured patch in Cumulative", () => {
  const content = "new file contents\n";
  const result = resolve(
    [
      edit("write", {
        op: "write",
        type: "write",
        source: "claude-tool",
        payload: { mode: "full_content", content },
      }),
    ],
    [
      block(
        "write",
        { content },
        { type: "create", originalFile: null, structuredPatch: [] },
      ),
    ],
  );
  const cumulative = result.through(0);
  expect(cumulative).toMatchObject({
    kind: "diff",
    source: { kind: "texts", oldText: "", newText: content },
  });
  if (cumulative.kind !== "diff" || cumulative.source.kind !== "texts")
    throw new Error("expected complete cumulative diff");
  expect(applyHunksExact("", cumulative.source.hunks)).toBe(content);
});

describe("Bash structured hunk resolution", () => {
  it("replays a Bash insertion after line one through the reducer", () => {
    const { resolved } = reduceBashEdits([[bashInsertion]], "first\nlast\n");
    expect(resolved.resolved.get(1)?.after).toBe("first\nmiddle\nlast\n");
  });

  it("keeps a Bash insertion after line one in Cumulative with a later edit", () => {
    const laterEdit = {
      oldStart: 4,
      oldLines: 1,
      newStart: 4,
      newLines: 1,
      lines: ["-old", "+new"],
    };
    const { file, resolved } = reduceBashEdits([[bashInsertion], [laterEdit]]);
    const result = cumulativeDiffThrough(file, resolved.resolved, 1);
    if (
      result.kind !== "diff" ||
      result.source.kind !== "hunks" ||
      !isPositionedList(result.source.hunks)
    )
      throw new Error("expected positioned cumulative hunks");
    const cumulative = result.source.hunks;
    expect(cumulative[0]?.oldStart).toBe(2);
    expect(hunksToOps(cumulative)).toEqual([
      { type: "gap", count: 1 },
      { type: "ins", content: "middle" },
      { type: "gap", count: 1 },
      { type: "del", content: "old" },
      { type: "ins", content: "new" },
    ]);
  });

  it("retains the primary fixture sparse hunks without claiming complete documents", () => {
    const hunks = bashEditDiff.files[0]!.hunks;
    const result = resolve([bash("bash", hunks)]);
    expect(result.resolved.get(0)).toEqual({
      before: null,
      after: null,
      hunks,
      deleted: false,
    });
    expect(result.through(0)).toEqual({
      kind: "diff",
      source: { kind: "hunks", hunks },
    });
  });

  it("resolves Write, Edit, and Bash hunks completely and composes them through the original content", () => {
    const result = resolve(
      [
        edit("write", {
          type: "write",
          op: "write",
          source: "claude-tool",
          payload: { mode: "full_content", content: "one\ntwo\n" },
        }),
        edit("edit", { op: "edit", source: "claude-tool" }),
        bash("bash", [
          { ...replacement("TWO", "three")[0]!, oldStart: 2, newStart: 2 },
        ]),
      ],
      [
        block("write", {}, { type: "create" }),
        block("edit", { old_string: "two", new_string: "TWO" }, {}),
      ],
    );
    expect(result.resolved.get(2)).toMatchObject({
      before: "one\nTWO\n",
      after: "one\nthree\n",
    });
    const cumulative = result.through(2);
    expect(cumulative).toMatchObject({
      kind: "diff",
      source: { kind: "texts", oldText: "", newText: "one\nthree\n" },
    });
    if (cumulative.kind !== "diff" || cumulative.source.kind !== "texts")
      throw new Error("expected complete cumulative diff");
    expect(applyHunksExact("", cumulative.source.hunks)).toBe("one\nthree\n");
  });

  it("preserves EOF markers when applying Bash hunks", () => {
    const hunks = replacement("old", "new");
    hunks[0]!.lines = [
      "-old",
      "\\ No newline at end of file",
      "+new",
      "\\ No newline at end of file",
    ];
    expect(
      resolve([add("old"), bash("bash", hunks)]).resolved.get(1)?.after,
    ).toBe("new");
  });

  it("replays internal insertion coordinates without mutating tracked hunks", () => {
    const hunks = [{ ...insertion, lines: [...insertion.lines] }];
    const result = resolve([add("first\nsecond\n"), bash("bash", hunks)]);
    expect(result.resolved.get(1)?.after).toBe("first\ninserted\nsecond\n");
    expect(hunks).toEqual([insertion]);
  });

  it("applies creation and deletion coordinates", () => {
    const creation = [
      { oldStart: 1, oldLines: 0, newStart: 1, newLines: 1, lines: ["+new"] },
    ];
    const removal = [
      { oldStart: 2, oldLines: 1, newStart: 2, newLines: 0, lines: ["-last"] },
    ];
    expect(
      resolve([
        edit("create-bash", {
          op: "add",
          source: "claude-bashEditDiff",
          payload: { mode: "hunks", hunks: creation },
        }),
      ]).resolved.get(0)?.after,
    ).toBe("new\n");
    expect(
      resolve([add("first\nlast\n"), bash("bash", removal)]).resolved.get(1)
        ?.after,
    ).toBe("first\n");
  });
});

it("keeps a first Claude Edit's hunks without an original", () => {
  const hunks = replacement("old", "new");
  const result = resolve(
    [edit("edit", { op: "edit", source: "claude-tool" })],
    [
      block(
        "edit",
        { old_string: "old", new_string: "new" },
        { structuredPatch: hunks },
      ),
    ],
  );
  const resolved = result.resolved.get(0)!;
  expect(resolved).toEqual({
    before: null,
    after: null,
    hunks,
    deleted: false,
  });
  expect(editDiffSource(resolved)).toEqual({ kind: "hunks", hunks });
  expect(result.through(0)).toEqual({
    kind: "diff",
    source: { kind: "hunks", hunks },
  });
});

it("keeps positioned hunks after failed replay and clears the applied chain", () => {
  const hunks = replacement("first", "changed");
  const result = resolve([
    add("unrelated\n"),
    bash("failed", hunks),
    bash("next", replacement("changed", "next")),
  ]);
  expect(result.resolved.get(1)).toMatchObject({
    before: null,
    after: null,
    hunks,
  });
  expect(result.resolved.get(2)).toMatchObject({ before: null, after: null });
});

it.each(["", "\n"])(
  "includes external changes before a Claude Write with an authoritative original and newline %j",
  (ending) => {
    const original = "# External edit" + ending;
    const content = "# Result" + ending;
    const hunks = replacement("# External edit", "# Result");
    const result = resolve(
      [
        add("# Original edit" + ending),
        edit("write", {
          op: "write",
          type: "write",
          source: "claude-tool",
          payload: { mode: "full_content", content },
        }),
      ],
      [
        block(
          "write",
          {},
          {
            type: "update",
            originalFile: original,
            structuredPatch: hunks,
          },
        ),
      ],
    );
    const resolved = result.resolved.get(1)!;
    expect(resolved.before).toBe(original);
    expect(editDiffSource(resolved)).toEqual({
      kind: "texts",
      oldText: original,
      newText: content,
      hunks,
    });
    const cumulative = result.through(1);
    expect(cumulative).toMatchObject({
      kind: "diff",
      source: { kind: "texts", oldText: "", newText: content },
    });
    if (cumulative.kind !== "diff" || cumulative.source.kind !== "texts")
      throw new Error("expected complete cumulative diff");
    expect(applyHunksExact("", cumulative.source.hunks)).toBe(content);
  },
);

it("keeps sparse tracked edits positioned after composing an earlier external change", () => {
  const lines = Array.from({ length: 60 }, (_, index) => `line ${index + 1}`);
  const document = () => lines.join("\n") + "\n";
  const bashEdit = bash("bash", [
    {
      oldStart: 20,
      oldLines: 1,
      newStart: 20,
      newLines: 1,
      lines: ["-line 20", "+Bash change"],
    },
  ]);
  lines[19] = "Bash change";
  const original30 = document();
  lines[29] = "Write at 30";
  const write30 = edit("write30", {
    op: "write",
    type: "write",
    source: "claude-tool",
    payload: { mode: "full_content", content: document() },
  });
  lines[0] = "External change";
  const original40 = document();
  lines[39] = "Write at 40";
  const write40 = edit("write40", {
    op: "write",
    type: "write",
    source: "claude-tool",
    payload: { mode: "full_content", content: document() },
  });

  const result = resolve(
    [bashEdit, write30, write40],
    [
      block("write30", {}, { type: "update", originalFile: original30 }),
      block("write40", {}, { type: "update", originalFile: original40 }),
    ],
  ).through(2);
  if (result.kind !== "diff" || result.source.kind !== "hunks")
    throw new Error("expected sparse cumulative hunks");
  expect(
    result.source.hunks.map(
      (hunk) =>
        hunk.oldStart + hunk.lines.findIndex((line) => line.startsWith("-")),
    ),
  ).toEqual([1, 20, 30, 40]);
});

it("uses the empty original of a proven Claude creation over the tracked base", () => {
  const result = resolve(
    [
      add("earlier"),
      edit("write", {
        op: "write",
        type: "write",
        source: "claude-tool",
        payload: { mode: "full_content", content: "created" },
      }),
    ],
    [block("write", {}, { type: "create", originalFile: "stale" })],
  );
  expect(result.resolved.get(1)).toMatchObject({
    before: "",
    after: "created",
  });
});

it("does not replay Claude-style input on Codex none or retain stale applied contents", () => {
  const hunks = replacement("old", "new");
  const result = resolve(
    [
      add("old"),
      edit("codex", { payload: { mode: "none" } }),
      edit("claude", { op: "edit", source: "claude-tool", status: "pending" }),
    ],
    [
      block("codex", { old_string: "old", new_string: "wrong" }, {}),
      block(
        "claude",
        { old_string: "old", new_string: "new" },
        { structuredPatch: hunks },
      ),
    ],
  );
  expect(result.currentIndex).toBe(1);
  expect(result.resolved.has(1)).toBe(false);
  expect(result.resolved.get(2)?.before).toBeNull();
  expect(editDiffSource(result.resolved.get(2)!)).toEqual({
    kind: "hunks",
    hunks,
  });
  expect(result.through(2)).toEqual({
    kind: "unavailable",
    editIndex: 1,
    reason: "no-line-diff",
  });
});

describe("Claude Edit with structured hunks and no original", () => {
  it.each([
    {
      name: "matching",
      prior: "old\n",
      oldString: "old",
      before: "old\n",
      after: "new\n",
    },
    {
      name: "offset-only matching",
      prior: "heading\nold\n",
      oldString: "old",
      before: null,
      after: null,
    },
    {
      name: "contradictory",
      prior: "stale\n",
      oldString: "stale",
      before: null,
      after: null,
    },
  ])(
    "resolves $name hunks against the tracked prior",
    ({ prior, oldString, before, after }) => {
      const hunks = replacement("old", "new");
      const result = resolve(
        [add(prior), edit("edit", { op: "edit", source: "claude-tool" })],
        [
          block(
            "edit",
            { old_string: oldString, new_string: "new" },
            { structuredPatch: hunks },
          ),
        ],
      );
      const resolved = result.resolved.get(1)!;
      expect(resolved).toEqual({ before, after, hunks, deleted: false });
      if (before === null) {
        expect(editDiffSource(resolved)).toEqual({ kind: "hunks", hunks });
      }
    },
  );
});

it.each([
  { name: "matching", prior: "old\n", before: "old\n" },
  { name: "contradictory", prior: "stale\n", before: null },
])("keeps Claude Write content with $name hunks", ({ prior, before }) => {
  const hunks = replacement("old", "new");
  const content = "new\n";
  const result = resolve(
    [
      add(prior),
      edit("write", {
        type: "write",
        op: "write",
        source: "claude-tool",
        payload: { mode: "full_content", content },
      }),
    ],
    [block("write", { content }, { type: "update", structuredPatch: hunks })],
  );
  expect(result.resolved.get(1)).toEqual({
    before,
    after: content,
    hunks,
    deleted: false,
  });
});

describe.each(["Bash", "unified apply_patch"] as const)("%s delete", (kind) => {
  it.each([
    { name: "matching", prior: "old\n", before: "old\n" },
    { name: "contradictory", prior: "stale\n", before: null },
    { name: "offset-only matching", prior: "extra\nold\n", before: null },
  ])("keeps the deletion with $name hunks", ({ prior, before }) => {
    const hunks = [
      { oldStart: 1, oldLines: 1, newStart: 1, newLines: 0, lines: ["-old"] },
    ];
    const deletion =
      kind === "Bash"
        ? { ...bash("delete", hunks), op: "delete" as const }
        : edit("delete", {
            op: "delete",
            source: "codex-apply_patch-history",
            payload: fileEditPayloadFromNormalizedChange(
              applyPatchChanges(
                `--- a${path}\n+++ /dev/null\n@@ -1 +0,0 @@\n-old\n`,
              )[0]!,
            ),
          });
    const result = resolve([add(prior), deletion]);
    expect(result.resolved.get(1)).toEqual({
      before,
      after: "",
      hunks,
      deleted: true,
    });
  });
});

it("keeps the before-document of a path-only delete unknown", () => {
  const result = resolve([pathOnlyDelete]);
  const deleted = result.resolved.get(0)!;
  expect(result.currentIndex).toBe(0);
  expect(deleted).toEqual({
    before: null,
    after: "",
    hunks: null,
    deleted: true,
  });
  expect(editDiffSource(deleted)).toBeNull();
  expect(result.through(0)).toEqual({
    kind: "unavailable",
    editIndex: 0,
    reason: "no-line-diff",
  });
});

it("computes a path-only deletion from the known result of the preceding edit", () => {
  const result = resolve([
    add("original\n"),
    bash("edit", replacement("original", "edited")),
    pathOnlyDelete,
  ]);
  const deleted = result.resolved.get(2)!;
  expect(deleted.before).toBe("edited\n");
  expect(editDiffSource(deleted)).toMatchObject({
    kind: "texts",
    oldText: "edited\n",
    newText: "",
  });
  expect(deleted.hunks?.[0]?.lines).toEqual(["-edited"]);
  expect(result.through(1)).toMatchObject({
    kind: "diff",
    source: { kind: "texts", oldText: "", newText: "edited\n" },
  });
  expect(result.through(2)).toEqual({ kind: "empty" });
});

it("does not skip an unknown deletion when the file is re-created", () => {
  const result = resolve([pathOnlyDelete, add("new")]);
  expect(result.currentIndex).toBe(1);
  const added = result.resolved.get(1)!;
  expect(added.deleted).toBe(false);
  expect(editDiffSource(added)).toMatchObject({
    kind: "texts",
    oldText: "",
    newText: "new",
  });
  expect(result.through(1)).toEqual({
    kind: "unavailable",
    editIndex: 0,
    reason: "no-line-diff",
  });
});

it("prefers authoritative Codex delete text over the tracked base", () => {
  const result = resolve([
    add("A\n"),
    edit("delete", {
      op: "delete",
      payload: { mode: "full_content", content: "B\n" },
    }),
  ]);
  expect(result.resolved.get(1)).toMatchObject({
    before: "B\n",
    after: "",
    deleted: true,
  });
  expect(result.through(1)).toEqual({ kind: "empty" });
});

it("skips cancelled edits and resolves pending edits without advancing the applied chain", () => {
  const result = resolve([
    add("applied\n"),
    edit("cancelled", {
      status: "cancelled",
      payload: { mode: "full_content", content: "cancelled\n" },
    }),
    edit("pending", {
      status: "pending",
      payload: { mode: "full_content", content: "pending\n" },
    }),
    bash("next", replacement("applied", "next")),
  ]);
  expect(result.resolved.has(1)).toBe(false);
  expect(result.resolved.get(2)).toMatchObject({
    before: "applied\n",
    after: "pending\n",
  });
  expect(result.resolved.get(3)).toMatchObject({
    before: "applied\n",
    after: "next\n",
  });
  expect(result.through(1)).toMatchObject({
    kind: "diff",
    source: { kind: "texts", oldText: "", newText: "applied\n" },
  });
  expect(result.through(2)).toMatchObject({
    kind: "diff",
    source: { kind: "texts", oldText: "", newText: "pending\n" },
  });
  expect(result.currentIndex).toBe(3);
});

it("replays a Codex apply_patch section at its explicit anchor", () => {
  const section = applyPatchChanges(
    "*** Begin Patch\n*** Update File: /workspace/example.md\n@@ Second section\n-repeated\n+updated\n*** End Patch",
  )[0]!;
  const result = resolve([
    add("First section\nrepeated\nSecond section\nrepeated\n"),
    edit("anchored", {
      source: "codex-apply_patch-history",
      payload: fileEditPayloadFromNormalizedChange(section),
    }),
  ]);
  const { before, after, hunks } = result.resolved.get(1)!;
  expect(after).toBe("First section\nrepeated\nSecond section\nupdated\n");
  if (before === null || hunks === null || !isPositionedList(hunks))
    throw new Error("expected a known base and positioned hunks");
  expect(applyHunksExact(before, hunks)).toBe(after);
  const first = hunks[0]!;
  expect(
    first.oldStart + first.lines.findIndex((line) => line.startsWith("-")),
  ).toBe(4);
});

it("keeps a trailing BOM in a Codex anchor and positions the first change", () => {
  const result = resolve([
    add("heading\uFEFF\nold\nheading\nold\n"),
    nativeEdit("@@ heading\uFEFF\n-old\n+updated"),
  ]);
  const { after, hunks } = result.resolved.get(1)!;
  expect(after).toBe("heading\uFEFF\nupdated\nheading\nold\n");
  if (hunks === null || !isPositionedList(hunks))
    throw new Error("expected positioned hunks");
  const first = hunks[0]!;
  expect(first.oldStart + first.lines.indexOf("-old")).toBe(2);
});

it("keeps native Codex hunks without replaying at a missing exact anchor", () => {
  const section = applyPatchChanges(
    `*** Begin Patch\n*** Update File: ${path}\n@@ Second section\n-repeated\n+updated\n*** End Patch`,
  )[0]!;
  const result = resolve([
    add("First section\nrepeated\n Second section\nrepeated\n"),
    edit("missing-anchor", {
      source: "codex-apply_patch-history",
      payload: fileEditPayloadFromNormalizedChange(section),
    }),
  ]);
  const resolved = result.resolved.get(1)!;
  expect(resolved.after).toBeNull();
  expect(resolved.hunks?.[0]?.lines).toEqual(["-repeated", "+updated"]);
});

it("replays native Codex chunks at the first exact context from the cursor", () => {
  const section = applyPatchChanges(
    `*** Begin Patch
*** Update File: ${path}
@@ Section
 repeated
-old
+first
@@
 repeated
-old
+second
*** End Patch`,
  )[0]!;
  const result = resolve([
    add(
      " Section\nrepeated\nold\nSection\n repeated\nold\nrepeated\nold\nrepeated\nold\nrepeated\nold\n",
    ),
    edit("ordered-chunks", {
      source: "codex-apply_patch-history",
      payload: fileEditPayloadFromNormalizedChange(section),
    }),
  ]);
  expect(result.resolved.get(1)?.after).toBe(
    " Section\nrepeated\nold\nSection\n repeated\nold\nrepeated\nfirst\nrepeated\nsecond\nrepeated\nold\n",
  );
});

it.each([
  { name: "with a trailing LF", marker: "", after: "# New\n" },
  {
    name: "without a trailing LF",
    marker: "\\ No newline at end of file\n",
    after: "# New",
  },
])(
  "resolves a unified creation $name from the known empty document",
  ({ marker, after }) => {
    const change = applyPatchChanges(
      `--- /dev/null\n+++ b${path}\n@@ -0,0 +1 @@\n+# New\n${marker}`,
    )[0]!;
    expect(change.content).toBe(after);
    const result = resolve([
      edit("create", {
        op: "add",
        source: "codex-apply_patch-history",
        payload: fileEditPayloadFromNormalizedChange(change),
      }),
    ]);
    expect(result.resolved.get(0)).toMatchObject({ before: "", after });
  },
);

it("keeps a unified creation's hunks when they do not apply to an empty file", () => {
  const change = applyPatchChanges(
    `--- /dev/null\n+++ b${path}\n@@ -2,0 +3 @@\n+# New\n`,
  )[0]!;
  expect(change.content).toBeUndefined();
  const result = resolve([
    edit("create", {
      op: "add",
      source: "codex-apply_patch-history",
      payload: fileEditPayloadFromNormalizedChange(change),
    }),
  ]);
  const resolved = result.resolved.get(0)!;
  expect(resolved).toMatchObject({ before: "", after: null });
  expect(editDiffSource(resolved)).toEqual({
    kind: "hunks",
    hunks: change.patchHunks,
  });
});

function nativeEdit(body: string): FileEdit {
  const [change] = applyPatchChanges(
    `*** Begin Patch\n*** Update File: ${path}\n${body}\n*** End Patch`,
  );
  return edit("native", {
    source: "codex-apply_patch-history",
    payload: fileEditPayloadFromNormalizedChange(change!),
  });
}

it.each([
  {
    label: "a mismatching EOF chunk",
    base: "x\ny\n",
    body: "@@ y\n-old\n+new\n*** End of File",
    chunk: { context: "y", lines: ["-old", "+new"], endOfFile: true },
  },
  {
    label:
      "a headerless chunk with a blank context row and header-like changes",
    base: null,
    body: "--- a\n+++ b\n\n tail",
    chunk: {
      context: null,
      lines: ["--- a", "+++ b", " ", " tail"],
      endOfFile: false,
    },
  },
  {
    label: "an update that would match only after trimming",
    base: "old  \n",
    body: "@@\n-old\n+new",
    chunk: { context: null, lines: ["-old", "+new"], endOfFile: false },
  },
])("keeps $label as an unpositioned diff", ({ base, body, chunk }) => {
  const edits = [...(base === null ? [] : [add(base)]), nativeEdit(body)];
  const resolved = resolve(edits).resolved.get(edits.length - 1)!;
  expect(resolved).toEqual({
    before: null,
    after: null,
    hunks: [chunk],
    deleted: false,
  });
  expect(editDiffSource(resolved)).toEqual({ kind: "hunks", hunks: [chunk] });
});

it.each([false, true])(
  "resolves an unterminated unified update only with EOF markers (markers=%s)",
  (marked) => {
    const marker = marked ? "\n\\ No newline at end of file" : "";
    const [change] = applyPatchChanges(
      `--- a${path}\n+++ b${path}\n@@ -1 +1 @@\n-old${marker}\n+new${marker}`,
    );
    const result = resolve([
      add("old"),
      edit("update", { payload: fileEditPayloadFromNormalizedChange(change!) }),
      bash("next", replacement("new", "next")),
    ]);
    const revised = result.resolved.get(1)!;
    expect(revised).toMatchObject({
      before: marked ? "old" : null,
      after: marked ? "new" : null,
      hunks: change!.patchHunks,
    });
    if (!marked) {
      expect(editDiffSource(revised)).toEqual({
        kind: "hunks",
        hunks: change!.patchHunks,
      });
      expect(result.resolved.get(2)?.before).toBeNull();
    }
  },
);

it.each([false, true])(
  "composes a create, native update, and Claude Edit only after exact replay (match=%s)",
  (matches) => {
    const result = resolve(
      [
        add("heading\nold\n"),
        nativeEdit(`@@ heading\n-${matches ? "old" : "missing"}\n+new`),
        edit("claude", { op: "edit", source: "claude-tool" }),
      ],
      [
        block(
          "claude",
          { old_string: "new", new_string: "final" },
          {
            structuredPatch: [
              { ...replacement("new", "final")[0]!, oldStart: 2, newStart: 2 },
            ],
          },
        ),
      ],
    );
    if (matches) {
      expect(result.through(2)).toMatchObject({
        kind: "diff",
        source: { kind: "texts", oldText: "", newText: "heading\nfinal\n" },
      });
    } else {
      expect(result.through(2)).toEqual({
        kind: "unavailable",
        editIndex: 1,
        reason: "unpositioned",
      });
    }
  },
);

it("shows supplied content for an update with an unknown original, but cannot compose it", () => {
  const content = "# Replacement";
  const result = resolve([
    edit("update", { payload: { mode: "full_content", content } }),
  ]);
  expect(editDiffSource(result.resolved.get(0)!)).toEqual({
    kind: "content",
    content,
  });
  expect(result.through(0)).toEqual({
    kind: "unavailable",
    editIndex: 0,
    reason: "no-line-diff",
  });
});
