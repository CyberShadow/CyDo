import { describe, expect, it } from "vitest";
import { applyPatch } from "diff";
import { hunksToOps } from "../lib/composeHunks";
import type { PatchHunk } from "../lib/patches";
import { reduceMessage } from "../sessionReducer";
import { fixtureEventStream } from "../testing/isolatedEventFixtures";
import {
  makeTaskState,
  type Block,
  type TaskState,
  type TrackedFile,
} from "../types";
import bashEditDiff from "../testFixtures/claude-bash-edit-diff.json";
import { composeResolvedHunksThrough, resolveFileContent } from "./FileViewer";

const insertion = {
  oldStart: 1,
  oldLines: 0,
  newStart: 2,
  newLines: 1,
  lines: ["+middle"],
};

function resolve(hunks: PatchHunk[], base: string | null) {
  const file: TrackedFile = {
    path: "/workspace/example.txt",
    edits: [
      {
        toolUseId: "bash",
        messageId: "message",
        filePath: "/workspace/example.txt",
        type: "edit",
        op: "update",
        status: "applied",
        source: "claude-bashEditDiff",
        payload: { mode: "hunks", hunks },
      },
    ],
  };
  const blocks = new Map<string, Block>([
    [
      "bash",
      {
        itemId: "bash",
        type: "tool_use",
        text: "",
        completed: true,
        creationOrder: 0,
        result: {
          toolUseId: "bash",
          content: "",
          toolResult: base == null ? {} : { originalFile: base },
        },
      },
    ],
  ]);
  return resolveFileContent(file, blocks, new Map());
}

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

it("includes a Claude Write creation with an empty structured patch in Cumulative", () => {
  const path = "/workspace/created.txt";
  const content = "new file contents\n";
  const file: TrackedFile = {
    path,
    edits: [
      {
        toolUseId: "write",
        messageId: "message",
        filePath: path,
        type: "write",
        op: "write",
        status: "applied",
        source: "claude-tool",
        payload: { mode: "full_content", content },
      },
    ],
  };
  const blocks = new Map<string, Block>([
    [
      "write",
      {
        itemId: "write",
        type: "tool_use",
        text: "",
        completed: true,
        creationOrder: 0,
        input: { file_path: path, content },
        result: {
          toolUseId: "write",
          content: "",
          toolResult: { originalFile: null, structuredPatch: [] },
        },
      },
    ],
  ]);

  const resolved = resolveFileContent(file, blocks, new Map())!;
  const cumulative = composeResolvedHunksThrough(file, resolved.resolved, 0)!;
  expect(
    applyPatch("", {
      oldFileName: "",
      newFileName: path,
      oldHeader: undefined,
      newHeader: undefined,
      hunks: cumulative,
    }),
  ).toBe(content);
});

describe("Bash structured hunk resolution", () => {
  it("renders exact primary fixture sparse old and new fragments without changing raw hunks", () => {
    const hunks = bashEditDiff.files[0]!.hunks;
    const resolved = resolve(hunks, null);

    expect(resolved?.currentSource?.fragments).toEqual(
      expect.arrayContaining([
        {
          startLine: 15,
          lines: [
            "",
            "import ae.sys.data;",
            "import ae.sys.datamm;",
            "import ae.utils.json;",
            "",
            "import btrfs.c.ioctl : btrfs_ioctl_fs_info_args;",
            "",
          ],
        },
        {
          startLine: 91,
          lines: [
            "// JSON format",
            "// ============================================================================",
            "",
            "/// Serialized",
            "struct SerializedState",
            "{",
            "\tbool expert;",
            "\t@JSONOptional bool physical;",
            "\tstring fsPath;",
            '\t@JSONOptional string fsid;  /// UUID formatted as "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"',
            "\tulong totalSize;",
            "\tBrowserPath* root;",
            "}",
            "",
          ],
        },
      ]),
    );
    expect(resolved?.resolved.get(0)?.sourceBefore.fragments).toEqual(
      expect.arrayContaining([
        {
          startLine: 15,
          lines: [
            "",
            "import ae.sys.data;",
            "import ae.sys.datamm;",
            "import ae.utils.serialization.json;",
            "",
            "import btrfs.c.ioctl : btrfs_ioctl_fs_info_args;",
            "",
          ],
        },
        {
          startLine: 91,
          lines: [
            "// JSON format",
            "// ============================================================================",
            "",
            "/// Serialized import state",
            "struct ImportedSerializedState",
            "{",
            "\tbool expert;",
            "\t@JSONOptional bool physical;",
            "\tstring fsPath;",
            '\t@JSONOptional string fsid;  /// UUID formatted as "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"',
            "\tulong totalSize;",
            "\tBrowserPath.SerializedForm root;",
            "}",
            "",
            "/// Serialized export state",
            "struct ExportedSerializedState",
            "{",
            "\tbool expert;",
            "\t@JSONOptional bool physical;",
            "\tstring fsPath;",
            '\t@JSONOptional string fsid;  /// UUID formatted as "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"',
            "\tulong totalSize;",
            "\tBrowserPath* root;",
            "}",
            "",
          ],
        },
      ]),
    );
    expect(resolved?.resolved.get(0)?.patchHunks).toEqual(hunks);
  });

  it("resolves Write, Edit, and Bash hunks completely and composes them through the original content", () => {
    const file: TrackedFile = {
      path: "/workspace/ordered.txt",
      edits: [
        {
          toolUseId: "write",
          messageId: "message",
          filePath: "/workspace/ordered.txt",
          type: "write",
          op: "add",
          status: "applied",
          source: "claude-tool",
          payload: { mode: "full_content", content: "one\ntwo\n" },
        },
        {
          toolUseId: "edit",
          messageId: "message",
          filePath: "/workspace/ordered.txt",
          type: "edit",
          op: "update",
          status: "applied",
          source: "claude-tool",
        },
        {
          toolUseId: "bash",
          messageId: "message",
          filePath: "/workspace/ordered.txt",
          type: "edit",
          op: "update",
          status: "applied",
          source: "claude-bashEditDiff",
          payload: {
            mode: "hunks",
            hunks: [
              {
                oldStart: 1,
                oldLines: 2,
                newStart: 1,
                newLines: 2,
                lines: [" one", "-TWO", "+three", " "],
              },
            ],
          },
        },
      ],
    };
    const blocks = new Map<string, Block>([
      [
        "write",
        {
          itemId: "write",
          type: "tool_use",
          text: "",
          completed: true,
          creationOrder: 0,
          input: { content: "one\ntwo\n" },
        },
      ],
      [
        "edit",
        {
          itemId: "edit",
          type: "tool_use",
          text: "",
          completed: true,
          creationOrder: 1,
          input: { old_string: "two", new_string: "TWO" },
        },
      ],
      [
        "bash",
        {
          itemId: "bash",
          type: "tool_use",
          text: "",
          completed: true,
          creationOrder: 2,
        },
      ],
    ]);
    const resolved = resolveFileContent(file, blocks, new Map());

    expect(
      resolved?.resolved.get(2)?.sourceBefore.fragments[0]?.lines.join("\n"),
    ).toBe("one\nTWO\n");
    expect(resolved?.currentSource?.fragments[0]?.lines.join("\n")).toBe(
      "one\nthree\n",
    );
    const cumulative = composeResolvedHunksThrough(
      file,
      resolved!.resolved,
      2,
    )!;
    expect(
      applyPatch("", {
        oldFileName: "",
        newFileName: "",
        oldHeader: undefined,
        newHeader: undefined,
        hunks: cumulative,
      }),
    ).toBe("one\nthree\n");
  });

  it("preserves EOF markers when applying Bash hunks", () => {
    const resolved = resolve(
      [
        {
          oldStart: 1,
          oldLines: 1,
          newStart: 1,
          newLines: 1,
          lines: [
            "-old",
            "\\ No newline at end of file",
            "+new",
            "\\ No newline at end of file",
          ],
        },
      ],
      "old",
    );

    expect(resolved?.currentSource?.fragments[0]?.lines.join("\n")).toBe("new");
  });
  it("replays a Bash insertion after line one through the reducer", () => {
    const { resolved } = reduceBashEdits([[insertion]], "first\nlast\n");
    expect(resolved.currentSource?.fragments[0]?.lines.join("\n")).toBe(
      "first\nmiddle\nlast\n",
    );
  });

  it("keeps a Bash insertion after line one in Cumulative with a later edit", () => {
    const laterEdit = {
      oldStart: 4,
      oldLines: 1,
      newStart: 4,
      newLines: 1,
      lines: ["-old", "+new"],
    };
    const { file, resolved } = reduceBashEdits([[insertion], [laterEdit]]);
    const cumulative = composeResolvedHunksThrough(file, resolved.resolved, 1)!;
    expect(cumulative[0]?.oldStart).toBe(2);
    expect(hunksToOps(cumulative)).toEqual([
      { type: "gap", count: 1 },
      { type: "ins", content: "middle" },
      { type: "gap", count: 1 },
      { type: "del", content: "old" },
      { type: "ins", content: "new" },
    ]);
  });

  it.each([
    {
      name: "creation",
      hunk: {
        oldStart: 1,
        oldLines: 0,
        newStart: 1,
        newLines: 1,
        lines: ["+new"],
      },
      before: "",
      after: "new\n",
    },
    {
      name: "deletion",
      hunk: {
        oldStart: 2,
        oldLines: 1,
        newStart: 2,
        newLines: 0,
        lines: ["-last"],
      },
      before: "first\nlast\n",
      after: "first\n",
    },
  ])("replays jsdiff coordinates for $name", ({ hunk, before, after }) => {
    expect(
      resolve([hunk], before)?.currentSource?.fragments[0]?.lines.join("\n"),
    ).toBe(after);
  });

  it("retains an unresolved result when a complete base cannot apply", () => {
    expect(
      resolve(
        [
          {
            oldStart: 1,
            oldLines: 1,
            newStart: 1,
            newLines: 1,
            lines: ["-first", "+changed"],
          },
        ],
        "unrelated\n",
      ),
    ).toBeNull();
  });
});

it("keeps an applied Claude edit and its recorded hunks when reconstructed text is stale", () => {
  const path = "/workspace/guide.md";
  const tracked: TrackedFile = {
    path,
    edits: [
      {
        toolUseId: "write",
        messageId: "one",
        filePath: path,
        type: "write",
        op: "write",
        status: "applied",
        source: "claude-tool",
        payload: { mode: "full_content", content: "previous snapshot\n" },
      },
      {
        toolUseId: "edit",
        messageId: "two",
        filePath: path,
        type: "edit",
        op: "update",
        status: "applied",
        source: "claude-tool",
      },
    ],
  };
  const structuredPatch = [
    {
      oldStart: 1,
      oldLines: 1,
      newStart: 1,
      newLines: 1,
      lines: ["-replaced outside CyDo", "+edited by Claude"],
    },
  ];
  const blocks = new Map<string, Block>([
    [
      "edit",
      {
        itemId: "edit",
        type: "tool_use",
        text: "",
        completed: true,
        creationOrder: 1,
        input: {
          file_path: path,
          old_string: "replaced outside CyDo",
          new_string: "edited by Claude",
        },
        result: {
          toolUseId: "edit",
          content: "",
          toolResult: {
            originalFile: "replaced outside CyDo\n",
            structuredPatch,
          },
        },
      },
    ],
  ]);
  const resolved = resolveFileContent(tracked, blocks, new Map())!;
  const edit = resolved.resolved.get(1);
  const snapshot = {
    complete: true,
    fragments: [{ startLine: 1, lines: ["previous snapshot", ""] }],
  };
  expect(edit?.sourceBefore).toEqual(snapshot);
  expect(edit?.sourceAfter).toEqual(snapshot);
  expect(edit?.patchHunks).toEqual(structuredPatch);
});
