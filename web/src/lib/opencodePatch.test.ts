import { describe, expect, it } from "vitest";
import type { NormalizedFileChange } from "./fileChanges";
import { parseOpencodePatch } from "./opencodePatch";

// Parse cases from OpenCode's packages/core/test/patch.test.ts at
// https://github.com/anomalyco/opencode/blob/d98c6c183c72d0f9aa66108721b2a27c04936df2/packages/core/test/patch.test.ts
const begin = "*** Begin Patch";
const end = "*** End Patch";
const wrap = (body: string) => [begin, body, end].join("\n");
const add = "*** Add File: add.txt\n+added";
const update = "*** Update File: file.txt";
const replacement = "@@\n-old\n+new";
const move = "*** Update File: old.txt\n*** Move to: new.txt";
const eof = "*** End of File";

function section(
  op: NormalizedFileChange["op"],
  label: string,
  path: string,
  patchText: string,
): NormalizedFileChange {
  return { op, label, path, patchText, patchHasBody: true, raw: patchText };
}

describe("parseOpencodePatch", () => {
  it("parses add, update, and delete sections in order", () => {
    const change = "*** Update File: update.txt\n@@ section\n-old\n+new";
    const remove = "*** Delete File: delete.txt";
    expect(parseOpencodePatch(wrap([add, change, remove].join("\n")))).toEqual([
      section("add", "Add", "add.txt", add),
      section("update", "Patch", "update.txt", change),
      section("delete", "Delete", "delete.txt", remove),
    ]);
  });

  it("parses an empty patch", () => {
    expect(parseOpencodePatch([begin, end].join("\n"))).toEqual([]);
  });

  it.each([
    ["a trailing empty line", "\n+# Title\n+"],
    ["a single empty line", "\n+"],
    ["no lines", ""],
  ])("preserves an add section with %s", (_, body) => {
    const text = "*** Add File: a.md" + body;
    expect(parseOpencodePatch(wrap(text))).toEqual([
      section("add", "Add", "a.md", text),
    ]);
  });

  it.each([
    ["an environment preamble", wrap("*** Environment ID: remote\n" + add)],
    ["whitespace after the end marker", wrap(add) + "\n \t\n"],
    ["a cat heredoc", `cat <<'EOF'\n${wrap(add)}\nEOF`],
    ["an unquoted heredoc without cat", `<<EOF\n${wrap(add)}\nEOF`],
    ["a single-quoted heredoc without cat", `<<'EOF'\n${wrap(add)}\nEOF`],
    ["a double-quoted heredoc without cat", `<<"EOF"\n${wrap(add)}\nEOF`],
  ])("parses an add section with %s", (_, input) => {
    expect(parseOpencodePatch(input)).toEqual([
      section("add", "Add", "add.txt", add),
    ]);
  });

  it.each([
    ["a file move", `${move}\n${replacement}`],
    [
      "an EOF marker before the move header",
      `*** Update File: old.txt\n${eof}\n*** Move to: new.txt\n${replacement}`,
    ],
  ])("parses %s at the destination path", (_, text) => {
    expect(parseOpencodePatch(wrap(text))).toEqual([
      section("update", "Move", "new.txt", text),
    ]);
  });

  const oneToTwo = `${update}\n@@\n-one\n+two`;
  const crlfUpdate = `${update}\n${replacement}`;
  it.each([
    [
      "a whitespace-padded section header",
      wrap(`  ${update}\n${replacement}`),
      `  ${update}\n${replacement}`,
    ],
    ["outer marker whitespace", ` ${wrap(oneToTwo)} `, oneToTwo],
    ["inner marker whitespace", `${begin} \n${oneToTwo}\n ${end}`, oneToTwo],
    [
      "CRLF delimiters",
      (wrap(crlfUpdate) + "\n").replaceAll("\n", "\r\n"),
      crlfUpdate,
    ],
    [
      "an extra carriage return in a CRLF patch line",
      (wrap(crlfUpdate) + "\n")
        .replace("-old", "-old\r")
        .replaceAll("\n", "\r\n"),
      `${update}\n@@\n-old\r\n+new`,
    ],
  ])("normalizes an update with %s", (_, input, text) => {
    expect(parseOpencodePatch(input)).toEqual([
      section("update", "Patch", "file.txt", text),
    ]);
  });

  it.each([
    ["an end-of-file marker", `@@\n+quux\n${eof}\n`],
    ["an EOF marker before an explicit chunk", `${eof}\n${replacement}`],
    ["an EOF marker before an implicit chunk", `${eof}\n-old\n+new`],
    ["an implicit first chunk", " import foo\n+bar"],
    [
      "an indented update marker between chunks",
      `@@\n-old a\n+new a\n *** Update File: b.txt\n@@\n-old b\n+new b`,
    ],
    [
      "indented move and EOF markers as context",
      "@@\n before\n *** Move to: moved.txt\n *** End of File",
    ],
    ["an indented context heading", "@@   section\n-old\n+new"],
    ["a bare empty context line", "@@\n context before\n\n context after"],
  ])("preserves an update with %s", (_, body) => {
    const text = `${update}\n${body}`;
    expect(parseOpencodePatch(wrap(text))).toEqual([
      section("update", "Patch", "file.txt", text),
    ]);
  });

  it.each([
    ["missing boundaries", "This is not a valid patch"],
    ["missing end marker", `${begin}\n${add}`],
    ["text before the begin marker", `extra\n${wrap(add)}`],
    ["text after the end marker", `${wrap(add)}\nextra`],
    ["mismatched heredoc quotes", `<<"EOF'\n${wrap(add)}\nEOF`],
    ["missing end marker in a heredoc", `<<EOF\n${begin}\n${add}\nEOF`],
    ["an invalid add line", wrap("*** Add File: file.txt\nbad")],
    ["body text after a delete", wrap("*** Delete File: file.txt\nbad")],
    [
      "an unknown section after a delete",
      wrap("*** Delete File: file.txt\n*** Frobnicate File: next.txt"),
    ],
    ["an empty update", wrap(update)],
    [
      "an empty move before a delete",
      wrap(`${move}\n*** Delete File: other.txt`),
    ],
    ["an update containing only EOF", wrap(`${update}\n${eof}`)],
    ["an empty chunk at the end", wrap(`${update}\n@@`)],
    ["an empty chunk before EOF", wrap(`${update}\n@@\n${eof}`)],
    [
      "an empty chunk before another chunk",
      wrap(`${update}\n@@\n${replacement}`),
    ],
    [
      "an empty chunk before another update",
      wrap(`${update}\n@@\n*** Update File: other.txt\n${replacement}`),
    ],
    ["an invalid first chunk line", wrap(`${update}\n@@\nbad`)],
    ["an invalid line after a chunk line", wrap(`${update}\n@@\n-old\nbad`)],
    ["a malformed chunk header", wrap(`${update}\n@@foo`)],
    [
      "an unknown section after a chunk line",
      wrap(`${update}\n@@\n-old\n*** Frobnicate File: foo`),
    ],
    ["an unknown section header", wrap("*** Frobnicate File: foo")],
    ["a pathless add header without a space", wrap("*** Add File:")],
    ["a pathless add header", wrap("*** Add File: ")],
    ["a pathless delete header", wrap("*** Delete File: ")],
    ["a pathless update header", wrap("*** Update File: ")],
    [
      "an empty move destination",
      wrap(`*** Update File: old.txt\n*** Move to: \n${replacement}`),
    ],
  ])("rejects %s", (_, input) => {
    expect(parseOpencodePatch(input)).toEqual([]);
  });
});
