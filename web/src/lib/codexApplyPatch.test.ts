import { expect, it } from "vitest";
import { applyNativeChunks, parseNativeUpdateChunks } from "./codexApplyPatch";

const header = "*** Update File: file.txt";

// Codex streaming_parser.rs: test_streaming_patch_parser_large_patch_split_by_character.
it("keeps the native context anchor", () => {
  expect(parseNativeUpdateChunks(header + "\n@@ fn foo\n-old\n+new")).toEqual([
    { context: "fn foo", lines: ["-old", "+new"], endOfFile: false },
  ]);
});

it("accepts a bare header followed by Unicode next-line whitespace", () => {
  expect(
    parseNativeUpdateChunks(header + "\n@@\u0085\n-old\n+updated"),
  ).toEqual([{ context: null, lines: ["-old", "+updated"], endOfFile: false }]);
});

it("accepts a headerless first chunk with header-like content", () => {
  expect(parseNativeUpdateChunks(header + "\n--- x\n+++ y")).toEqual([
    { context: null, lines: ["--- x", "+++ y"], endOfFile: false },
  ]);
});

// Codex streaming_parser.rs: test_streaming_patch_parser_preserves_bare_empty_update_lines.
it("preserves empty update rows as context", () => {
  expect(parseNativeUpdateChunks(header + "\n@@\n before\n\n after")).toEqual([
    { context: null, lines: [" before", " ", " after"], endOfFile: false },
  ]);
});

// Extends Codex streaming_parser.rs: test_streaming_patch_parser_ignores_empty_lines_after_end_of_file.
it("retains the EOF flag and skips blank rows before the next chunk", () => {
  expect(
    parseNativeUpdateChunks(
      header + "\n@@\n+tail\n*** End of File\n\n@@ next\n+new",
    ),
  ).toEqual([
    { context: null, lines: ["+tail"], endOfFile: true },
    { context: "next", lines: ["+new"], endOfFile: false },
  ]);
});

// Codex streaming_parser.rs: test_streaming_patch_parser_matches_line_ending_behavior.
it("strips CRLF row terminators", () => {
  expect(parseNativeUpdateChunks(header + "\r\n@@\r\n-old\r\n+new")).toEqual([
    { context: null, lines: ["-old", "+new"], endOfFile: false },
  ]);
});

it("strips both CR terminators consumed by Codex's full patch parser", () => {
  expect(parseNativeUpdateChunks(header + "\n@@\n-old\n+new\r\r")).toEqual([
    { context: null, lines: ["-old", "+new"], endOfFile: false },
  ]);
});

it("skips the move directive before an update", () => {
  expect(
    parseNativeUpdateChunks(header + "\n*** Move to: new.txt\n@@\n-old\n+new"),
  ).toEqual([{ context: null, lines: ["-old", "+new"], endOfFile: false }]);
});

it.each([
  // Codex streaming_parser.rs: test_streaming_patch_parser_returns_errors.
  ["no chunks", ""],
  ["an empty chunk", "\n@@"],
  ["consecutive headers", "\n@@\n@@\n+new"],
  ["an invalid row", "\n@@\n-old\nbad"],
  ["file content after EOF", "\n@@\n+tail\n*** End of File\n+new"],
])("rejects %s", (_label, body) => {
  expect(parseNativeUpdateChunks(header + body)).toBeNull();
});

// SourceFile semantics from the pinned Codex file_update.rs and text_file.rs.
it.each([
  [
    "appends pure additions despite an earlier anchor",
    "heading\nlast\n",
    "@@ heading\n+tail",
    "heading\nlast\ntail\n",
  ],
  [
    "matches EOF only at the final position",
    "old\nkeep\nold\n",
    "@@\n-old\n+new\n*** End of File",
    "old\nkeep\nnew\n",
  ],
  [
    "rejects an EOF match away from the final position",
    "old\nkeep\n",
    "@@\n-old\n+new\n*** End of File",
    null,
  ],
  [
    "retries an exact seek without a trailing empty context row",
    "old\n",
    "@@\n-old\n+new\n",
    "new\n",
  ],
  ["rejects a trimEnd-only match", "old \n", "@@\n-old\n+new", null],
  [
    "terminates an LF document with an unterminated final row",
    "old\nlast",
    "@@\n-old\n+new",
    "new\nlast\n",
  ],
  [
    "replays a double-CR patch row without carrying CR into the document",
    "old\n",
    "@@\n-old\n+new\r\r",
    "new\n",
  ],
  ["preserves CRLF", "old\r\nlast\r\n", "@@\n-old\n+new", "new\r\nlast\r\n"],
  ["preserves CR", "old\rlast\r", "@@\n-old\n+new", "new\rlast\r"],
  [
    "preserves mixed context endings and inserts with the first ending",
    "first\r\ncontext\rchanged\nlast",
    "@@\n context\n-changed\n+new\n+extra\n last",
    "first\r\ncontext\rnew\r\nextra\r\nlast\r\n",
  ],
  ["uses LF when no ending exists", "old", "@@\n-old\n+new", "new\n"],
  [
    "returns the empty document when all lines are deleted",
    "old\r\nlast",
    "@@\n-old\n-last",
    "",
  ],
])("%s", (_label, before, body, after) => {
  const chunks = parseNativeUpdateChunks(header + "\n" + body);
  expect(chunks).not.toBeNull();
  expect(applyNativeChunks(before, chunks!)).toBe(after);
});
